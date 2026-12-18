/**
 * 换源页。
 *
 * ## 它解决什么问题
 *
 * 书源会挂、会缺章、会把正文排版搞乱。读者不想因此换一本书重读——
 * 想要的只是「同一本书，换一个能看/看得更舒服的源，进度别丢」。
 *
 * ## 流程
 *
 * ```
 * 书名 → 并发搜其余全部启用源（复用 MultiSearch，边搜边出）
 *      → 只留「同名/包含书名」的候选
 *      → 点一个 → 确认 → 抓新源详情+目录 → 事务替换 → 按章节名重定位进度
 *      → router.back()，阅读页/详情页收到信号后重读本地库
 * ```
 *
 * 关键取舍：
 * - **不自动换源**。哪个源更好（目录全、正文干净）机器判断不了，让用户选。
 * - 候选**只按书名过滤**，不按作者硬卡——很多源作者字段是空的。
 * - 进度按**章节名**映射（精确 → 去空格 → 互相包含），失败才退回原章号。
 *
 * ## 2026-11 性能改造（「换源一顿一顿、点切换像卡死」）
 *
 * 1. 旧实现每完成一个源就把全部命中重新过滤 + 排序一遍（平方级），
 *    这里改成**增量去重追加**，只在搜索结束时排一次序。
 * 2. 候选列表从 `ForEach` 改 `LazyForEach`。
 * 3. 换源搜索**关掉同步兜底**（`FALLBACK_NEVER`）：兜底一次最长 15 秒且独占
 *    唯一的引擎队列，而「点候选 → 抓详情 + 目录」正排在它后面，
 *    这就是「点了切换要等几十秒」的直接原因。
 * 4. 列表刷新按 80ms 攒批，滚动不会被结果流挤掉。
 */

import { router } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Db } from 'appcore';
import { BookSource, SearchItem, ShelfBook } from 'appcore';
import { BookService, SwitchResult } from 'appcore';
import {
  MultiSearch, MultiProgress, RunOptions, SearchBatch, FALLBACK_NEVER
} from 'appcore';
import { JsEngine } from 'appcore';
import { AppTheme } from 'appcore';
import { NoticeBar, NOTICE_INFO, NOTICE_OK, NOTICE_ERR, NOTICE_WARN } from 'appcore';
import { TopBar, TOP_NAV } from 'appcore';
import { CONTENT_MAX_W } from 'appcore';
import {
  darkSignal, insetBottomSignal, insetTopSignal, NavSignals, SignalListener, UiSnapshot
} from 'appcore';
import { EmptyState, SkeletonList } from 'appcore';
import { ArrayDataSource } from 'appcore';

const DOMAIN: number = 0x0F0F;
const TAG: string = 'ChangeSource';

/** 并发抓取路数，与搜索页一致 */
const CONCURRENCY: number = 8;

/** 结果攒批窗口（ms） */
const FLUSH_MS: number = 80;

interface ChangeSourceParams {
  bookId: number;
}

/** 一个候选：某本书在某个源里的搜索结果 */
class Candidate {
  name: string = '';
  author: string = '';
  sourceName: string = '';
  sourceUrl: string = '';
  bookUrl: string = '';
  lastChapter: string = '';
  /** 书名完全一致（否则是包含关系） */
  exact: boolean = false;
  /** 原始命中，切换时直接用它，不用再线性找一遍 */
  item: SearchItem = new SearchItem();
}

@Entry
@Component
struct ChangeSourcePage {
  @State ui: UiSnapshot = new UiSnapshot();
  @State bookId: number = 0;
  @State bookName: string = '';
  @State author: string = '';
  /** 当前源名，展示用 */
  @State currentSourceName: string = '';
  @State candidateCount: number = 0;
  @State searching: boolean = false;
  @State switching: boolean = false;
  @State searched: boolean = false;
  @State notice: string = '';
  @State noticeType: string = NOTICE_INFO;
  @State errMsg: string = '';
  @State progressText: string = '';
  @State progressPct: number = 0;

  private currentSourceId: number = 0;
  /** 除当前源外的全部启用源 */
  private pool: BookSource[] = [];
  private candidates: Candidate[] = [];
  private data: ArrayDataSource<Candidate> = new ArrayDataSource<Candidate>();
  private seen: Map<string, number> = new Map<string, number>();
  private pendingNew: Candidate[] = [];
  private flushTimer: number = -1;

  private onDark: SignalListener<boolean> = (v: boolean): void => { this.ui.dark = v; };
  private onInTop: SignalListener<number> = (v: number): void => { this.ui.insetTop = v; };
  private onInBot: SignalListener<number> = (v: number): void => { this.ui.insetBottom = v; };

  aboutToAppear(): void {
    darkSignal.bind(this.onDark);
    insetTopSignal.bind(this.onInTop);
    insetBottomSignal.bind(this.onInBot);
    const p = router.getParams() as ChangeSourceParams;
    if (p !== undefined && p !== null) {
      this.bookId = p.bookId;
    }
    this.load();
  }

  aboutToDisappear(): void {
    darkSignal.unbind(this.onDark);
    insetTopSignal.unbind(this.onInTop);
    insetBottomSignal.unbind(this.onInBot);
    if (this.flushTimer >= 0) {
      clearTimeout(this.flushTimer);
      this.flushTimer = -1;
    }
    // 同搜索页：离开就别让这一轮继续跑，否则它会占住引擎队列
    if (this.searching) {
      MultiSearch.cancel();
    }
  }

  private async load(): Promise<void> {
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      await Db.get().init(ctx);
      const book: ShelfBook | undefined = await BookService.getBook(this.bookId);
      if (book === undefined) {
        this.errMsg = '书不存在';
        return;
      }
      this.bookName = book.name;
      this.author = book.author;
      this.currentSourceId = book.sourceId;
      const cur: BookSource | undefined = await BookService.getSource(book.sourceId);
      this.currentSourceName = cur === undefined ? '（书源已删）' : cur.name;
      const all: BookSource[] = await BookService.listSources();
      this.pool = [];
      for (let i = 0; i < all.length; i++) {
        if (all[i].id !== this.currentSourceId) {
          this.pool.push(all[i]);
        }
      }
      if (this.pool.length === 0) {
        this.errMsg = '没有其他启用的书源可用';
        return;
      }
      this.doSearch();
    } catch (e) {
      this.errMsg = '准备失败: ' + (e as Error).message;
    }
  }

  /** 去掉空白和常见标点后的书名校验用串 */
  private norm(s: string): string {
    return s.replace(/[\s《》()（）【】\[\]·.、,，:：!！?？"'“”]/g, '').toLowerCase();
  }

  /**
   * 书名命中：只认同名，或「书名 + 短后缀」（如「（完本）」）。
   *
   * 不能让**父级书名**混进来：找「斗破苍穹之斗帝之后」时，
   * 「斗破苍穹」只是同世界观的正传，换过去就是另一本书了。
   * 所以要求候选不短于书名（允许 2 字误差，应对「：」这类差异）。
   */
  private hitName(name: string): boolean {
    const a: string = this.norm(name);
    const b: string = this.norm(this.bookName);
    if (a.length === 0 || b.length === 0) {
      return false;
    }
    if (a === b) {
      return true;
    }
    if (a.length < b.length - 2) {
      return false;
    }
    return a.indexOf(b) >= 0 || b.indexOf(a) >= 0;
  }

  private isExact(name: string): boolean {
    return this.norm(name) === this.norm(this.bookName);
  }

  private async doSearch(): Promise<void> {
    // 正在切换书源时不能重搜：切换要独占引擎队列，重搜会把它挤掉、
    // 还会把候选列表清空（用户点的那一行可能就没了）
    if (this.switching) {
      return;
    }
    if (this.searching) {
      MultiSearch.cancel();
      this.notice = '正在停止…';
      this.noticeType = NOTICE_INFO;
      return;
    }
    if (this.pool.length === 0) {
      return;
    }
    this.searching = true;
    this.searched = true;
    this.notice = '';
    this.errMsg = '';
    this.candidates = [];
    this.seen = new Map<string, number>();
    this.pendingNew = [];
    this.data.reset([]);
    this.candidateCount = 0;
    this.progressPct = 0;
    this.progressText = '启动引擎…';
    const t: number = Date.now();
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      await JsEngine.get().init(ctx);
      const opts = new RunOptions();
      opts.concurrency = CONCURRENCY;
      // 换源关掉兜底：兜底会独占引擎队列，「点切换」排在它后面就是几十秒
      opts.fallbackPolicy = FALLBACK_NEVER;
      opts.progressIntervalMs = 120;
      opts.onStart = (total: number): void => {
        this.progressText = '准备中 · ' + total + ' 个源';
      };
      opts.onProgress = (p: MultiProgress): void => {
        this.progressText = p.text();
        this.progressPct = p.total === 0 ? 0 : Math.round(p.done * 100 / p.total);
      };
      opts.onBatch = (b: SearchBatch): void => {
        this.onBatch(b);
      };
      await MultiSearch.run(this.pool, this.bookName, opts);
      this.flushNow();
      this.sortCandidates();
      // 用户可能已经在切换了：那时提示条是「切换中…」，不能被搜索的收尾覆盖
      if (!this.switching) {
        this.notice = '用时 ' + (Date.now() - t) + 'ms · 找到 ' + this.candidateCount
          + ' 个候选（共搜 ' + this.pool.length + ' 个源）';
        this.noticeType = NOTICE_OK;
      }
      this.progressText = '';
      this.progressPct = 100;
    } catch (e) {
      this.errMsg = '搜索失败: ' + (e as Error).message;
      hilog.error(DOMAIN, TAG, '换源搜索失败: %{public}s', (e as Error).message);
    }
    this.searching = false;
  }

  /** 一个源的命中并入候选：过滤同名 + 按「源+URL」去重 + 攒批追加 */
  private onBatch(b: SearchBatch): void {
    for (let i = 0; i < b.items.length; i++) {
      const h: SearchItem = b.items[i];
      const nm: string = h.name === undefined ? '' : String(h.name);
      if (!this.hitName(nm)) {
        continue;
      }
      const key: string = String(h.sourceUrl) + '|' + String(h.bookUrl);
      if (this.seen.has(key)) {
        continue;
      }
      const c: Candidate = new Candidate();
      c.name = nm;
      c.author = h.author === undefined ? '' : String(h.author);
      c.sourceName = h.sourceName === undefined ? '' : String(h.sourceName);
      c.sourceUrl = h.sourceUrl === undefined ? '' : String(h.sourceUrl);
      c.bookUrl = h.bookUrl === undefined ? '' : String(h.bookUrl);
      c.lastChapter = h.lastChapter === undefined ? '' : String(h.lastChapter);
      c.exact = this.isExact(nm);
      c.item = h;
      this.seen.set(key, this.candidates.length);
      this.candidates.push(c);
      this.pendingNew.push(c);
    }
    this.scheduleFlush();
  }

  private scheduleFlush(): void {
    if (this.flushTimer >= 0) {
      return;
    }
    this.flushTimer = setTimeout((): void => {
      this.flushTimer = -1;
      this.flushNow();
    }, FLUSH_MS);
  }

  private flushNow(): void {
    if (this.pendingNew.length === 0) {
      return;
    }
    this.data.append(this.pendingNew);
    this.pendingNew = [];
    this.candidateCount = this.candidates.length;
  }

  /** 搜完统一排序：同名优先，其次按源名。搜集中排序会把已显示的行打乱，所以只在最后做 */
  private sortCandidates(): void {
    this.candidates.sort((a: Candidate, b: Candidate): number => {
      if (a.exact !== b.exact) {
        return a.exact ? -1 : 1;
      }
      return a.sourceName.localeCompare(b.sourceName);
    });
    this.data.reset(this.candidates);
    this.candidateCount = this.candidates.length;
  }

  private confirmSwitch(c: Candidate): void {
    if (this.switching) {
      return;
    }
    AlertDialog.show({
      title: '切换书源',
      message: '从「' + this.currentSourceName + '」换到「' + c.sourceName + '」？\n'
        + '会重新抓目录，阅读进度按章节名尽量保留。',
      autoCancel: true,
      primaryButton: {
        value: '取消',
        action: (): void => {}
      },
      secondaryButton: {
        value: '切换',
        fontColor: AppTheme.ACCENT,
        action: (): void => { this.doSwitch(c); }
      }
    });
  }

  private findSource(url: string): BookSource | undefined {
    for (let i = 0; i < this.pool.length; i++) {
      if (this.pool[i].url === url) {
        return this.pool[i];
      }
    }
    return undefined;
  }

  private async doSwitch(c: Candidate): Promise<void> {
    const src: BookSource | undefined = this.findSource(c.sourceUrl);
    if (src === undefined || c.item === undefined) {
      this.notice = '这个候选对应的书源已不可用，换一个试试';
      this.noticeType = NOTICE_WARN;
      return;
    }
    this.switching = true;
    // 先把还在跑的搜索停掉：它的回退分支会占住唯一的引擎队列，
    // 换源请求排在后面会被拖到几十秒（实测切换卡在「切换中」）。
    MultiSearch.cancel();
    this.searching = false;
    this.notice = '切换中：抓详情 + 目录（可能要几秒）…';
    this.noticeType = NOTICE_INFO;
    const t: number = Date.now();
    try {
      const r: SwitchResult = await BookService.switchSource(this.bookId, src, c.item);
      NavSignals.postSwitch(this.bookId);
      this.notice = '已切到「' + src.name + '」· 第 ' + (r.newIndex + 1) + '/' + r.newTotal + ' 章'
        + (r.matched ? '（按章节名匹配）' : '（未找到同名章节，按原章号）')
        + ' · 用时 ' + (Date.now() - t) + 'ms';
      this.noticeType = NOTICE_OK;
      hilog.info(DOMAIN, TAG, '换源成功 → %{public}s', src.name);
      setTimeout((): void => { router.back(); }, 700);
    } catch (e) {
      const msg: string = (e as Error).message;
      this.notice = msg.indexOf('抓取失败') >= 0
        ? '换源失败：新书源抓不到详情/目录（源可能已失效），换一个候选试试'
        : ('换源失败: ' + msg);
      this.noticeType = NOTICE_ERR;
      this.switching = false;
    }
  }

  @Builder
  topTrailing() {
    Text(this.searching ? '停止' : '重搜')
      .fontSize(13)
      .fontColor(this.searching ? AppTheme.DANGER : AppTheme.ACCENT)
      .height(44)
      .padding({ left: 10, right: 10 })
      .textAlign(TextAlign.Center)
      .stateStyles({
        pressed: {
          .opacity(0.55)
        }
      })
      .onClick(() => { this.doSearch(); })
  }

  /** 一个候选 */
  @Builder
  candidateRow(c: Candidate) {
    Column({ space: 6 }) {
      Row() {
        Text(c.name)
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor(AppTheme.TEXT)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        if (c.exact) {
          Text('同名')
            .fontSize(11)
            .fontColor(AppTheme.ACCENT)
            .backgroundColor(AppTheme.ACCENT_SOFT)
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .borderRadius(4)
            .margin({ left: 6 })
        }
        Text(c.author.length > 0 ? c.author : '佚名')
          .fontSize(12)
          .fontColor(AppTheme.SUB)
          .margin({ left: 8 })
      }
      .width('100%')

      Row() {
        Text(c.sourceName)
          .fontSize(12)
          .fontColor(AppTheme.ACCENT)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: 160 })
        Blank()
        if (c.lastChapter.length > 0) {
          Text('最新 ' + c.lastChapter)
            .fontSize(11)
            .fontColor(AppTheme.FAINT)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .constraintSize({ maxWidth: 180 })
        }
      }
      .width('100%')
    }
    .width('100%')
    .padding(14)
    .backgroundColor(AppTheme.CARD)
    .borderRadius(AppTheme.R_CARD)
    .border({ width: 1, color: AppTheme.LINE })
    .alignItems(HorizontalAlign.Start)
  }

  /**
   * 页面主体。抽成 @Builder 是为了深浅色切换时整棵重建（见 build）。
   */
  @Builder
  pageBody() {
    Column() {
      // ---- 顶栏 ----
      TopBar({
        variant: TOP_NAV,
        title: '换源',
        subtitle: this.bookName.length > 0
          ? (this.bookName + ' · 当前 ' + this.currentSourceName)
          : '读取中…'
      }) {
        this.topTrailing()
      }

      if (this.notice.length > 0) {
        NoticeBar({
          text: this.notice,
          type: this.noticeType,
          onDismiss: (): void => { this.notice = ''; }
        })
        .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, top: 10 })
      }
      if (this.errMsg.length > 0) {
        Text(this.errMsg)
          .fontSize(12)
          .fontColor(AppTheme.DANGER)
          .width('100%')
          .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, top: 10 })
      }
      if (this.searching) {
        Column({ space: 5 }) {
          Stack({ alignContent: Alignment.Start }) {
            Row()
              .width('100%')
              .height(3)
              .backgroundColor(AppTheme.LINE)
              .borderRadius(2)
            Row()
              .width(this.progressPct + '%')
              .height(3)
              .backgroundColor(AppTheme.ACCENT)
              .borderRadius(2)
          }
          .width('100%')
          Text(this.progressText.length > 0 ? this.progressText : '正在搜索…')
            .fontSize(12)
            .fontColor(AppTheme.SUB)
            .width('100%')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width('100%')
        .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, top: 8 })
      }

      if (this.candidateCount === 0) {
        Column() {
          if (this.searching) {
            // 与搜索页同一套骨架（V9）
            Column({ space: 12 }) {
              Text(this.progressText.length > 0 ? this.progressText : '正在搜索…')
                .fontSize(13)
                .fontColor(AppTheme.SUB)
              SkeletonList({ count: 4 })
                .layoutWeight(1)
            }
            .layoutWeight(1)
            .width('100%')
          } else if (this.searched) {
            EmptyState({
              title: '没有同名书',
              desc: '其余书源里没搜到这本。可以点右上角「重搜」，或去书源页启用更多源。',
              actionLabel: '重搜',
              onAction: (): void => { this.doSearch(); }
            })
          } else {
            Text('准备中…').fontSize(13).fontColor(AppTheme.SUB)
          }
        }
        .layoutWeight(1)
        .width('100%')
        .justifyContent(FlexAlign.Center)
      } else {
        List({ space: 8 }) {
          LazyForEach(this.data, (c: Candidate) => {
            ListItem() {
              this.candidateRow(c)
            }
            .onClick(() => { this.confirmSwitch(c); })
          }, (c: Candidate) => c.sourceUrl + '|' + c.bookUrl)
        }
        .layoutWeight(1)
        .width('100%')
        .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, top: 8, bottom: 16 })
        // 阔折叠/平板：候选列表限宽居中
        .constraintSize({ maxWidth: CONTENT_MAX_W })
        .scrollBar(BarState.Off)
        .cachedCount(8)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(AppTheme.BG)
    .padding({ top: this.ui.insetTop, bottom: this.ui.insetBottom })
  }

  /**
   * 深浅色切换时整棵重建。
   *
   * 为什么还要 if/else 双分支：ArkUI 是最小更新，只有**读过**
   * appDark 的节点才会更新；颜色藏在 AppTheme 的静态 getter 里，框架看不到依赖。
   * 用 if/else 让条件翻转一次，整棵子树重建，getter 重新求值。
   */
  build() {
    if (this.ui.dark) {
      this.pageBody()
    } else {
      this.pageBody()
    }
  }
}
