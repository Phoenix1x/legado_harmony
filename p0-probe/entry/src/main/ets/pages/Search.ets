/**
 * 搜索页 —— 找书的入口。
 *
 * ## 多书源并发搜索（这一步的核心）
 *
 * 引擎（JSVM）只能单 Worker，所以「跑规则」永远串行；但**网络可以并发**。
 * 一次搜索被拆成两段（见 `service/MultiSearch.ets`）：
 *
 * ```
 * ① ArkTS 异步 http 并发抓各源搜索页（默认 8 路）
 * ② HTML 交给 Worker 只做解析（10~50ms/源）
 * ```
 *
 * 所以这一页不再是「选一个源搜一次」，而是：
 * - 范围三档：本源 / 前 30 源 / 全部启用源
 * - 边搜边出结果；同名同作者的书合并成一行，标「N 个源」
 * - 运行中按钮变「停止」，随时可停
 *
 * ## 2026-11 性能改造（「搜一下要等很久、还越搜越卡」的根因）
 *
 * 1. **旧实现每完成一个源就把全部命中拷一遍、页面全量重建合并表。**
 *    n 个源 × 已有 m 条 = 平方级。458 源时后半程几乎不动。
 *    → 现在每源只交回**本源新增的几条**（`SearchBatch`），页面增量并入
 *      （`service/SearchMerge.ets`），单次成本 O(本源条数)。
 * 2. **每个结果变化都同步刷 UI。** 458 次合并 × 每次几十行新增 = 几千次渲染。
 *    → 合并结果先攒着，每 80ms 刷一批；滚动/输入不再被挤掉。
 * 3. **`List + ForEach` 全量建节点。** 上千条结果一次全建。
 *    → `LazyForEach`，只建视口内的。
 * 4. **首次搜索才起引擎**（读 rules.js + 起 Worker，0.6~1.5 秒）。
 *    → 书架首屏后预热（`JsEngine.warmup`），进搜索页再兜底一次。
 * 5. **无上限的同步兜底**：每个失败源最长 15 秒且独占引擎队列，
 *    几十个源就是十几分钟。
 *    → `maxFallback = 8`，超出的源标记为「空」，不再拖死队列。
 *
 * ## 为什么保留「书源选择器」
 *
 * 它现在有两个作用：决定「本源」是哪一本，以及给结果里的书名显示来源标签。
 * 不再是「只能搜它」。
 */

import { router } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Db } from 'appcore';
import { BookSource, SearchItem, SourceBrief } from 'appcore';
import { BookService } from 'appcore';
import {
  MultiSearch, MultiProgress, RunOptions, SearchBatch, FALLBACK_RULE_ONLY
} from 'appcore';
import { SearchMerger, MergedBook, MergeChange, CHANGE_ADD } from 'appcore';
import { JsEngine } from 'appcore';
import { AppTheme } from 'appcore';
import { NoticeBar, NOTICE_INFO, NOTICE_OK, NOTICE_WARN } from 'appcore';
import { TopBar, TOP_CENTER } from 'appcore';
import { CONTENT_MAX_W } from 'appcore';
import {
  darkSignal, insetBottomSignal, insetTopSignal, SignalListener, UiSnapshot
} from 'appcore';
import { AppButton, BTN_FILLED } from 'appcore';
import { EmptyState, SkeletonList } from 'appcore';
import { ArrayDataSource } from 'appcore';

const DOMAIN: number = 0x0F0F;

/** 演示用的默认搜索范围：前 30 个启用源 */
const SCOPE_CURRENT: number = 0;
const SCOPE_TOP30: number = 1;
const SCOPE_ALL: number = 2;

/** 并发抓取路数。8 路在模拟器上稳定，再高收益递减且容易触发站点限流 */
const CONCURRENCY: number = 8;

/**
 * 同步兜底上限。
 *
 * 一次同步搜索最长 15 秒且独占唯一的引擎队列。搜索页保留少量兜底
 * （有些源必须靠 `java.ajax` 才能出结果），超过这个数就不再做——
 * 宁可少几条结果，也不能让整个搜索卡在最后几个坏源上。
 */
const MAX_FALLBACK: number = 8;

/** 结果刷新的合并窗口（ms）。太小 → 每个源都重排；太大 → 不像「边搜边出」 */
const FLUSH_MS: number = 80;

@Entry
@Component
struct SearchPage {
  @State ui: UiSnapshot = new UiSnapshot();
  @State keyword: string = '';
  /** 合并后的行数（渲染走 LazyForEach 的数据源，这里只给标题/空态用） */
  @State rowCount: number = 0;
  @State searching: boolean = false;
  @State adding: boolean = false;
  @State errMsg: string = '';
  @State notice: string = '';
  @State noticeType: string = NOTICE_INFO;
  @State progressText: string = '';
  /** 进度百分比（0~100），用于顶部进度条 */
  @State progressPct: number = 0;
  /**
   * 启用书源的**轻量视图**。
   *
   * 进页面只读这一份（几 KB）。全量规则（每源 2~8 KB，458 源就是 1~3 MB）
   * 等用户真的点搜索时再读——那是「进搜索页先白一下」的主因。
   */
  @State briefs: SourceBrief[] = [];
  @State sourceIdx: number = 0;
  /** 搜索范围：0=本源 1=前30源 2=全部 */
  @State scope: number = SCOPE_TOP30;
  /**
   * 可搜索的启用源（选择器 + 范围都读它）。
   *
   * ⚠️ 必须是 `@State`：它是**异步加载**的，普通成员赋值不会触发重建，
   * 表现就是「明明有 300 个书源，搜索页右上角写『无书源』」。
   */
  @State allSearchable: SourceBrief[] = [];
  /** 当前范围内的源数（@State：范围标签读它，必须是可观察的） */
  @State scopeCount: number = 0;
  /** 是否已经搜过一次（区分「初始态」和「搜完没结果」） */
  @State searched: boolean = false;

  /** 全量命中由 `MultiSearch.run` 结束时返回，行对象里已带首条 item，无需再存一份 */
  private merger: SearchMerger = new SearchMerger();
  private data: ArrayDataSource<MergedBook> = new ArrayDataSource<MergedBook>();
  /** 待刷新的新增行（攒到 FLUSH_MS 一次推给 UI） */
  private pendingNew: MergedBook[] = [];
  /** 待通知的更新行下标 */
  private pendingUpdate: number[] = [];
  private flushTimer: number = -1;
  /** 搜索范围缓存（只含「启用 + 有搜索规则」的源） */
  private scopeCache: SourceBrief[] = [];
  /** 本轮真正加载的全量书源，点结果时按 url 反查 */
  private loadedSources: BookSource[] = [];

  private onDark: SignalListener<boolean> = (v: boolean): void => { this.ui.dark = v; };
  private onInTop: SignalListener<number> = (v: number): void => { this.ui.insetTop = v; };
  private onInBot: SignalListener<number> = (v: number): void => { this.ui.insetBottom = v; };

  aboutToAppear(): void {
    darkSignal.bind(this.onDark);
    insetTopSignal.bind(this.onInTop);
    insetBottomSignal.bind(this.onInBot);
    this.prepare();
  }

  aboutToDisappear(): void {
    darkSignal.unbind(this.onDark);
    insetTopSignal.unbind(this.onInTop);
    insetBottomSignal.unbind(this.onInBot);
    this.cancelPending();
    // 离开页面就别让这一轮搜索继续跑：它会一直占着唯一的引擎队列，
    // 用户切到书源页体检 / 换源页重搜时会被它拖慢（页面已经看不到了，
    // 结果也没人要）。下一轮 run 会自己重置取消标志。
    if (this.searching) {
      MultiSearch.cancel();
    }
  }

  async prepare(): Promise<void> {
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      await Db.get().init(ctx);
      // 只读轻量列：进页面不能为了「显示几个源」把几 MB 规则搬上来
      const all: SourceBrief[] = await BookService.listSourcesBrief();
      const list: SourceBrief[] = [];
      for (let i = 0; i < all.length; i++) {
        if (all[i].enabled) {
          list.push(all[i]);
        }
      }
      this.briefs = list;
      this.refreshScope();
      if (list.length === 0) {
        this.errMsg = '没有可用书源。回书架点「书源」添加一个（可粘贴 JSON / 订阅链接 / 本地文件）。';
      } else if (this.scopeCache.length === 0) {
        this.errMsg = '启用的书源都没有搜索规则：换一批书源，或在书源页按发现页入口浏览。';
      } else {
        // 预热通常已在书架页做完；这里幂等兜底，用户直接从别处进来也不吃亏
        JsEngine.get().warmup(ctx);
      }
    } catch (e) {
      this.errMsg = '准备失败: ' + (e as Error).message;
    }
  }

  private currentBrief(): SourceBrief | undefined {
    if (this.sourceIdx < 0 || this.sourceIdx >= this.allSearchable.length) {
      return undefined;
    }
    return this.allSearchable[this.sourceIdx];
  }

  /** 启用且有搜索规则的源（书源选择器用）。缓存，不在 build 里现算 */
  private scopeAll(): SourceBrief[] {
    return this.allSearchable;
  }

  /**
   * 按范围重算并缓存要搜的源（scope / briefs 变化时调）。
   *
   * 只保留 `searchable` 的源：没有搜索规则的书源抓出来必然是 0 条，
   * 白占并发位、还把进度条拖长。458 个源里这类并不少见。
   */
  private refreshScope(): void {
    const all: SourceBrief[] = [];
    for (let i = 0; i < this.briefs.length; i++) {
      if (this.briefs[i].searchable) {
        all.push(this.briefs[i]);
      }
    }
    this.allSearchable = all;
    const picked: SourceBrief[] = [];
    if (this.scope === SCOPE_CURRENT) {
      const s: SourceBrief | undefined = this.currentBrief();
      if (s !== undefined) {
        picked.push(s);
      }
    } else {
      const ordered: SourceBrief[] = all;
      const cap: number = this.scope === SCOPE_TOP30
        ? Math.min(30, ordered.length)
        : ordered.length;
      for (let i = 0; i < cap; i++) {
        picked.push(ordered[i]);
      }
    }
    this.scopeCache = picked;
    this.scopeCount = picked.length;
  }

  private scopeLabel(): string {
    if (this.scope === SCOPE_CURRENT) {
      const s: SourceBrief | undefined = this.currentBrief();
      return s === undefined ? '本源' : s.name;
    }
    return (this.scope === SCOPE_TOP30 ? '前 30 源' : '全部源')
      + '（' + this.scopeCount + '）';
  }

  async doSearch(): Promise<void> {
    // 正在「加入书架并跳转」：此时再起一轮搜索只会把引擎队列搅乱
    if (this.adding) {
      return;
    }
    // 运行中再点 = 停止（已抓到的结果会保留）
    if (this.searching) {
      MultiSearch.cancel();
      this.notice = '正在停止：当前源跑完就停…';
      this.noticeType = NOTICE_INFO;
      return;
    }
    const k: string = this.keyword.trim();
    if (k.length === 0) {
      this.notice = '请输入关键词';
      this.noticeType = NOTICE_WARN;
      return;
    }
    if (this.scopeCache.length === 0) {
      // 与书架空态同一套引导（I2）：书源 → 添加 → 粘贴 / 订阅 / 本地文件
      this.notice = '还没有可搜索的书源：书架 → 书源 → 添加（粘贴 JSON / 订阅链接 / 本地文件）';
      this.noticeType = NOTICE_WARN;
      return;
    }
    this.searching = true;
    this.searched = true;
    this.errMsg = '';
    this.notice = '';
    // 上一轮可能还挂着一个 80ms 的攒批定时器；不清掉它会在新搜索开始后
    // 触发一次空的 flush（无害，但会打乱 rowCount 的时序）
    this.cancelPending();
    this.merger.clear();
    this.data.reset([]);
    this.pendingNew = [];
    this.pendingUpdate = [];
    this.rowCount = 0;
    this.progressPct = 0;
    this.progressText = '启动引擎…';
    const t: number = Date.now();
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      await JsEngine.get().init(ctx);
      // 现在才读全量规则（搜索必须用它们构造 URL / 解析），并按范围筛
      this.progressText = '读取书源规则…';
      const all: BookSource[] = await BookService.listSources();
      const byId: Map<number, BookSource> = new Map<number, BookSource>();
      for (let i = 0; i < all.length; i++) {
        byId.set(all[i].id, all[i]);
      }
      const list: BookSource[] = [];
      for (let i = 0; i < this.scopeCache.length; i++) {
        const s: BookSource | undefined = byId.get(this.scopeCache[i].id);
        if (s !== undefined) {
          list.push(s);
        }
      }
      if (list.length === 0) {
        this.notice = '选中的书源已不存在，回书源页刷新一下';
        this.noticeType = NOTICE_WARN;
        this.searching = false;
        return;
      }
      this.loadedSources = list;
      const opts = new RunOptions();
      opts.concurrency = CONCURRENCY;
      // 只对「规则自己发请求」的源兜底：抓取失败的源再同步试一次基本还是失败，
      // 而每次兜底独占唯一的引擎队列（最长 15 秒）。300 个失效源里只要有 8 个
      // 走兜底，搜索尾部就会凭空多出十几秒（实测过）。
      opts.fallbackPolicy = FALLBACK_RULE_ONLY;
      opts.maxFallback = MAX_FALLBACK;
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
      const hits = await MultiSearch.run(list, k, opts);
      this.flushNow();
      this.notice = '用时 ' + (Date.now() - t) + 'ms · 命中 ' + hits.length
        + ' 条 · ' + this.rowCount + ' 本（' + list.length + ' 个源）';
      this.noticeType = NOTICE_OK;
      this.progressText = '';
      this.progressPct = 100;
    } catch (e) {
      this.errMsg = '搜索失败: ' + (e as Error).message;
      hilog.error(DOMAIN, 'Search', '多源搜索失败: %{public}s', (e as Error).message);
    }
    this.searching = false;
  }

  /** 一个源完成：并入合并表，攒着等 flush */
  private onBatch(b: SearchBatch): void {
    const changes: MergeChange[] = this.merger.add(b.items);
    for (let i = 0; i < changes.length; i++) {
      const c: MergeChange = changes[i];
      if (c.kind === CHANGE_ADD) {
        const row: MergedBook | undefined = this.merger.rows()[c.index];
        if (row !== undefined) {
          this.pendingNew.push(row);
        }
      } else {
        this.pendingUpdate.push(c.index);
      }
    }
    this.scheduleFlush();
  }

  /**
   * 攒批刷新。
   *
   * 为什么不是每个源都刷：458 个源就是 458 次「合并表变动 → 列表通知」，
   * 每次还要顺带重排一次进度条。80ms 一窗后总次数降到几十次，
   * 而且用户看到的仍然是「持续在出结果」。
   */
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
    if (this.pendingNew.length > 0) {
      // 新增行下标在合并表里是连续的（merger 只往后追加），
      // 直接 append 到数据源即可，滚动位置不动。
      this.data.append(this.pendingNew);
      this.pendingNew = [];
    }
    for (let i = 0; i < this.pendingUpdate.length; i++) {
      this.data.notifyAt(this.pendingUpdate[i]);
    }
    this.pendingUpdate = [];
    this.rowCount = this.merger.size();
  }

  private cancelPending(): void {
    if (this.flushTimer >= 0) {
      clearTimeout(this.flushTimer);
      this.flushTimer = -1;
    }
  }

  /** 点结果：先入库拿到 bookId，再进详情页。用命中项的源，不是当前选中源 */
  async addAndOpen(row: MergedBook): Promise<void> {
    if (this.adding) {
      return;
    }
    const src: BookSource | undefined = this.findSource(row.sourceUrl);
    const item: SearchItem | undefined = row.item;
    if (src === undefined || item === undefined) {
      this.errMsg = '这个结果对应的书源已不存在，换一个结果试试';
      return;
    }
    this.adding = true;
    this.notice = '加入书架并抓目录（可能要几秒）…';
    this.noticeType = NOTICE_INFO;
    try {
      const bookId: number = await BookService.addToShelf(src, item);
      this.notice = '已入库，正在打开…';
      this.noticeType = NOTICE_OK;
      router.pushUrl({
        url: 'pages/BookDetail',
        params: { bookId: bookId, sourceId: src.id }
      });
    } catch (e) {
      this.errMsg = '加入书架失败: ' + (e as Error).message;
    }
    this.adding = false;
  }

  private findSource(url: string): BookSource | undefined {
    for (let i = 0; i < this.loadedSources.length; i++) {
      if (this.loadedSources[i].url === url) {
        return this.loadedSources[i];
      }
    }
    return undefined;
  }

  /** 书源选择菜单 */
  @Builder
  sourceMenu() {
    Column() {
      ForEach(this.allSearchable, (s: SourceBrief, i: number) => {
        Row() {
          Text(s.name)
            .fontSize(14)
            .fontColor(i === this.sourceIdx ? AppTheme.ACCENT : AppTheme.TEXT)
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (i === this.sourceIdx) {
            Text('✓').fontSize(14).fontColor(AppTheme.ACCENT)
          }
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .onClick(() => {
          this.sourceIdx = i;
          this.merger.clear();
          this.data.reset([]);
          this.rowCount = 0;
          this.searched = false;
          this.refreshScope();
        })
      }, (s: SourceBrief) => 'src' + s.id)
    }
    .width(220)
    .padding({ top: 4, bottom: 4 })
    .backgroundColor(AppTheme.CARD)
    .borderRadius(12)
  }

  /** 范围三档。读的是 this.scope，不是值传参（AGENTS §5 的 @Builder 坑） */
  @Builder
  scopePill(label: string, value: number) {
    Text(label)
      .fontSize(12)
      .fontColor(this.scope === value ? '#FFFFFF' : AppTheme.TEXT)
      .height(28)
      .layoutWeight(1)
      .textAlign(TextAlign.Center)
      .backgroundColor(this.scope === value ? AppTheme.BTN_BG : AppTheme.CARD)
      .borderRadius(14)
      .border({ width: this.scope === value ? 0 : 1, color: AppTheme.LINE })
      .onClick(() => {
        this.scope = value;
        this.refreshScope();
      })
  }

  @Builder
  topTrailing() {
    // 书源选择器（决定「本源」是哪个，并给结果标来源）
    Row() {
      Text(this.allSearchable.length > 0
        ? this.allSearchable[Math.min(this.sourceIdx, this.allSearchable.length - 1)].name
        : '无书源')
        .fontSize(12)
        .fontColor(AppTheme.ACCENT)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .constraintSize({ maxWidth: 92 })
      Text('▾')
        .fontSize(11)
        .fontColor(AppTheme.ACCENT)
        .margin({ left: 3 })
    }
    .height(44)
    .padding({ left: 8, right: 8 })
    .stateStyles({
      pressed: {
        .opacity(0.55)
      }
    })
    .bindMenu(this.sourceMenu())
  }

  /** 一条结果 */
  @Builder
  resultRow(it: MergedBook) {
    Column({ space: 6 }) {
      Row() {
        Text(it.name)
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor(AppTheme.TEXT)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        if (it.count > 1) {
          Text(it.count + ' 个源')
            .fontSize(11)
            .fontColor(AppTheme.ACCENT)
            .backgroundColor(AppTheme.ACCENT_SOFT)
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .borderRadius(4)
            .margin({ left: 6 })
        }
        Text(it.author.length > 0 ? it.author : '佚名')
          .fontSize(12)
          .fontColor(AppTheme.SUB)
          .margin({ left: 8 })
      }
      .width('100%')

      Row() {
        Text(SearchPage.firstKind(it.kind))
          .fontSize(11)
          .fontColor(AppTheme.ACCENT)
          .backgroundColor(AppTheme.ACCENT_SOFT)
          .padding({ left: 7, right: 7, top: 2, bottom: 2 })
          .borderRadius(5)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: 130 })

        Text(it.sourceName)
          .fontSize(11)
          .fontColor(AppTheme.FAINT)
          .margin({ left: 8 })
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: 90 })

        Blank()

        if (it.lastChapter.length > 0) {
          Text('最新 ' + it.lastChapter)
            .fontSize(11)
            .fontColor(AppTheme.FAINT)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .constraintSize({ maxWidth: 150 })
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
        variant: TOP_CENTER,
        title: '搜索',
        bg: AppTheme.BG
      }) {
        this.topTrailing()
      }

      // ---- 搜索框 ----
      Row({ space: 8 }) {
        TextInput({ placeholder: '书名或作者', text: this.keyword })
          .layoutWeight(1)
          .height(42)
          .fontSize(15)
          .fontColor(AppTheme.TEXT)
          .placeholderColor(AppTheme.FAINT)
          .backgroundColor(AppTheme.CARD)
          .borderRadius(10)
          .padding({ left: 14, right: 14 })
          .onChange((v: string) => { this.keyword = v; })
          .onSubmit(() => { this.doSearch(); })

        AppButton({
          label: this.searching ? '停止' : '搜索',
          variant: BTN_FILLED,
          h: 42,
          fs: 14,
          w: 68,
          active: !this.adding,
          onTap: (): void => { this.doSearch(); }
        })
      }
      .width('100%')
      .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, top: 4, bottom: 8 })

      // ---- 搜索范围 ----
      Row({ space: 8 }) {
        this.scopePill('本源', SCOPE_CURRENT)
        this.scopePill('前 30 源', SCOPE_TOP30)
        this.scopePill('全部', SCOPE_ALL)
      }
      .width('100%')
      .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, bottom: 8 })

      if (this.notice.length > 0) {
        NoticeBar({
          text: this.notice,
          type: this.noticeType,
          onDismiss: (): void => { this.notice = ''; }
        })
        .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, bottom: 4 })
      }
      // 运行中：进度条 + 进度文字（几百个源时这是唯一能安抚等待的信息）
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
        .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, bottom: 6 })
      }
      if (this.errMsg.length > 0) {
        Text(this.errMsg)
          .fontSize(12)
          .fontColor(AppTheme.DANGER)
          .width('100%')
          .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, bottom: 6 })
      }

      // ---- 结果 ----
      if (this.rowCount === 0) {
        Column() {
          if (this.searching) {
            // 边搜边出之前先给骨架，避免只有一行 13px 文字、看着像卡住（V9）
            Column({ space: 12 }) {
              Text(this.progressText.length > 0 ? this.progressText : '正在搜索…')
                .fontSize(13)
                .fontColor(AppTheme.SUB)
              Text('范围：' + this.scopeLabel())
                .fontSize(11)
                .fontColor(AppTheme.FAINT)
              SkeletonList({ count: 4, withCover: true })
                .layoutWeight(1)
            }
            .layoutWeight(1)
            .width('100%')
          } else if (this.searched) {
            EmptyState({
              title: '没有搜到',
              desc: '换个关键词，或把范围从「本源」改成「前 30 源 / 全部」再试',
              actionLabel: '重试',
              onAction: (): void => { this.doSearch(); }
            })
          } else {
            EmptyState({
              title: '找一本书',
              desc: '输入书名或作者，会同时在多个书源里搜；同一本书命中多个源会合并成一行。',
              actionLabel: '试试搜「反派」',
              onAction: (): void => {
                this.keyword = '反派';
                this.doSearch();
              }
            })
          }
        }
        .layoutWeight(1)
        .width('100%')
        .justifyContent(FlexAlign.Center)
      } else {
        List({ space: 8 }) {
          LazyForEach(this.data, (it: MergedBook) => {
            ListItem() {
              this.resultRow(it)
            }
            .onClick(() => { this.addAndOpen(it); })
          }, (it: MergedBook) => it.key)
        }
        .layoutWeight(1)
        .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, bottom: 12 })
        .width('100%')
        // 阔折叠/平板：内容限宽居中，避免列表被拉成一条 800vp 的长条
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

  /** 分类串通常长这样：「玄幻·魔法 连载」，取第一段就够 */
  private static firstKind(kind: string): string {
    if (kind.length === 0) {
      return '未分类';
    }
    const cut: number = kind.search(/[·,，\s]/);
    const head: string = cut > 0 ? kind.substring(0, cut) : kind;
    return head.length > 0 ? head : '未分类';
  }
}
