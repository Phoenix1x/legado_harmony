/**
 * 目录页。
 *
 * ## 为什么必须用 LazyForEach
 *
 * 真实书源的目录是 601 章，复杂书源能到上万章。
 * `ForEach` 会**一次性把所有子节点建出来**——601 行还撑得住，
 * 上万行直接卡死首屏。`LazyForEach` 只建视口内可见的节点。
 * 配合每 100 条一次的增量加载，首屏成本恒定。
 *
 * ## 为什么跳章用 NavSignals 而不是 router.back(params)
 *
 * 阅读页已经在路由栈里，目录页点章后是 `router.back()` 回去。
 * `back(params)` 的参数能否被 `getParams()` 稳定读到没有确定依据；
 * `NavSignals` 是进程内的确定行为（同步的一次性投递）。
 * 用「bookId + 时间戳」双校验，防止上一次的旧请求被误消费。
 */

import { router } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Db } from 'appcore';
import { BookSource, Chapter, Progress, ShelfBook } from 'appcore';
import { BookService } from 'appcore';
import { ContentCache } from 'appcore';
import { JsEngine } from 'appcore';
import { AppTheme } from 'appcore';
import { ChapterIndex } from 'appcore';
import { NoticeBar, NOTICE_INFO, NOTICE_OK } from 'appcore';
import { TopBar, TOP_NAV } from 'appcore';
import { CONTENT_MAX_W } from 'appcore';
import {
  darkSignal, insetBottomSignal, insetTopSignal, NavSignals, SignalListener, UiSnapshot
} from 'appcore';
import { AppButton, BTN_OUTLINE } from 'appcore';
import { EmptyState, SkeletonList } from 'appcore';

const DOMAIN: number = 0x0F0F;
const TAG: string = 'Toc';

/** 每次灌进列表的章节数 */
const PAGE_SIZE: number = 100;
/** 固定行高。固定高度才能让 initialIndex 精确落位 */
const ROW_H: number = 56;

interface TocParams {
  bookId: number;
  sourceId: number;
  chapterIndex: number;
  from: string;
}

/**
 * LazyForEach 的数据源。
 *
 * 只暴露「总数 + 第 i 条」，ArkUI 按需取。
 * 追加时用 `onDataAdd` 通知而不是整表 reload——reload 会把滚动位置打回顶部。
 */
class ChapterDataSource implements IDataSource {
  private items: Chapter[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): Chapter {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) {
      this.listeners.push(listener);
    }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const i: number = this.listeners.indexOf(listener);
    if (i >= 0) {
      this.listeners.splice(i, 1);
    }
  }

  /** 整体替换（首次加载 / 搜索过滤 / 刷新目录） */
  reset(list: Chapter[]): void {
    this.items = list.slice();
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDataReloaded();
    }
  }

  /** 追加 */
  append(list: Chapter[]): void {
    if (list.length === 0) {
      return;
    }
    const from: number = this.items.length;
    for (let i = 0; i < list.length; i++) {
      this.items.push(list[i]);
    }
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDataAdd(from);
    }
  }
}

@Entry
@Component
struct Toc {
  @State ui: UiSnapshot = new UiSnapshot();
  @State bookName: string = '';
  @State total: number = 0;
  @State loading: boolean = true;
  @State errMsg: string = '';
  @State notice: string = '';
  @State noticeType: string = NOTICE_INFO;
  /** 搜索关键词（纯本地过滤，不联网） */
  @State keyword: string = '';
  /** 已缓存正文的章节 URL 清单。用来标「离线可读」的章 */
  @State cachedUrls: string[] = [];
  /** 当前目录里已缓存的章数（顶栏显示） */
  @State cachedCount: number = 0;
  /** 当前章号，用于高亮 */
  @State currentIdx: number = 0;
  /** 首次构建的落位章号 */
  @State initialIndex: number = 0;

  private bookId: number = 0;
  private sourceId: number = 0;
  /** 未被过滤的完整目录 */
  private fullList: Chapter[] = [];
  /** 当前展示（过滤后）的目录 */
  private view: Chapter[] = [];
  /** 已灌进数据源的条数 */
  private shown: number = 0;
  private source: BookSource | undefined = undefined;
  private readTo: number = 0;
  private data: ChapterDataSource = new ChapterDataSource();
  /**
   * 目录的可读视图：卷名/空标题条目不进可读序列。
   *
   * 目录页仍然显示全部条目（用户需要看到分卷结构），但卷名行要标出来、
   * 不可点；阅读页那边用同一个类剔掉卷名，保证两边判定完全一致。
   */
  private ci: ChapterIndex = ChapterIndex.build([]);

  /** 沉浸式：状态栏 / 手势条高度（vp） */

  private onDark: SignalListener<boolean> = (v: boolean): void => { this.ui.dark = v; };
  private onInTop: SignalListener<number> = (v: number): void => { this.ui.insetTop = v; };
  private onInBot: SignalListener<number> = (v: number): void => { this.ui.insetBottom = v; };

  aboutToAppear(): void {
    darkSignal.bind(this.onDark);
    insetTopSignal.bind(this.onInTop);
    insetBottomSignal.bind(this.onInBot);
    const p = router.getParams() as TocParams;
    if (p !== undefined && p !== null) {
      this.bookId = p.bookId;
      this.sourceId = p.sourceId;
      this.currentIdx = (p.chapterIndex === undefined || p.chapterIndex === null) ? 0 : p.chapterIndex;
    }
    this.boot();
  }

  aboutToDisappear(): void {
    darkSignal.unbind(this.onDark);
    insetTopSignal.unbind(this.onInTop);
    insetBottomSignal.unbind(this.onInBot);
  }

  async boot(): Promise<void> {
    this.loading = true;
    this.errMsg = '';
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      await Db.get().init(ctx);
      const book: ShelfBook | undefined = await BookService.getBook(this.bookId);
      if (book !== undefined) {
        this.bookName = book.name;
      }
      const prog: Progress = await BookService.loadProgress(this.bookId);
      this.readTo = prog.updatedAt > 0 ? prog.chapterIndex : -1;
      this.fullList = await BookService.loadChapters(this.bookId);
      // 卷名/空标题条目由 `ChapterIndex` 统一判定（阅读页用同一份逻辑跳过它们）
      this.ci = ChapterIndex.build(this.fullList);
      this.view = this.fullList;
      this.total = this.view.length;
      // 已缓存的章节：按 URL 比对（换源后 URL 全换，旧源的缓存自然不算数）
      this.cachedUrls = await ContentCache.cachedUrls();
      this.cachedCount = this.countCached();
      if (this.fullList.length === 0) {
        this.errMsg = '这本书还没有目录。点右上角「刷新」从书源拉一次。';
        this.loading = false;
        return;
      }
      // 进页落在当前章之前几行，避免用户一进来就要自己滚很久
      this.initialIndex = Math.max(0, Math.min(this.currentIdx - 3, this.fullList.length - 1));
      this.resetView();      this.loading = false;
    } catch (e) {
      this.errMsg = '读目录失败: ' + (e as Error).message;
      this.loading = false;
    }
  }

  /**
   * 把 view 的前 N 条灌进数据源。
   *
   * `List.initialIndex` 只能指向**已经灌进数据源**的行，而且它把目标行放到
   * 视口顶部还需要**后面也有行**。所以这里灌到 `initialIndex + 一屏`：
   * 只灌到 `initialIndex+1` 时，列表会把目标行顶到最底部（实测读第 300 章
   * 进目录，看到的是 288~297 章，当前章根本不在屏上）。
   */
  private resetView(): void {
    this.shown = 0;
    const want: number = Math.max(PAGE_SIZE, this.initialIndex + PAGE_SIZE);
    const to: number = Math.min(this.view.length, want);
    const batch: Chapter[] = [];
    for (let i = 0; i < to; i++) {
      batch.push(this.view[i]);
    }
    this.data.reset(batch);
    this.shown = to;
  }

  /** 滚动到底再追加一批 */
  private loadMore(): void {
    const from: number = this.shown;
    if (from >= this.view.length) {
      return;
    }
    const to: number = Math.min(this.view.length, from + PAGE_SIZE);
    const batch: Chapter[] = [];
    for (let i = from; i < to; i++) {
      batch.push(this.view[i]);
    }
    this.data.append(batch);
    this.shown = to;
  }

  /**
   * 本地过滤。
   *
   * 不防抖：601 条的 `indexOf` 过滤只要几十微秒，
   * 加防抖反而让输入有明显延迟感。上万章时再考虑优化。
   */
  private applyFilter(kw: string): void {
    this.keyword = kw;
    const q: string = kw.trim();
    if (q.length === 0) {
      this.view = this.fullList;
      this.total = this.view.length;
      this.resetView();
      return;
    }
    const hit: Chapter[] = [];
    for (let i = 0; i < this.fullList.length; i++) {
      const c: Chapter = this.fullList[i];
      // 支持按章名搜，也支持直接输章号（"128" → 第 128 章）
      if (c.name.indexOf(q) >= 0 || String(c.index + 1) === q) {
        hit.push(c);
      }
    }
    this.view = hit;
    this.total = hit.length;
    this.resetView();
  }

  /** 刷新目录（联网，走事务，失败保留原目录） */
  async refresh(): Promise<void> {
    if (this.loading) {
      return;
    }
    this.loading = true;
    this.notice = '';
    this.errMsg = '';
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      await JsEngine.get().init(ctx);
      if (this.source === undefined) {
        this.source = await BookService.getSource(this.sourceId);
      }
      if (this.source === undefined) {
        throw new Error('书源不存在，无法刷新目录');
      }
      const n: number = await BookService.refreshToc(this.source, this.bookId);
      this.fullList = await BookService.loadChapters(this.bookId);
      // 卷名/空标题条目由 `ChapterIndex` 统一判定（阅读页用同一份逻辑跳过它们）
      this.ci = ChapterIndex.build(this.fullList);
      this.view = this.fullList;
      this.total = this.view.length;
      this.resetView();
      this.notice = '目录已刷新：' + n + ' 章';
      this.noticeType = NOTICE_OK;
      hilog.info(DOMAIN, TAG, '目录刷新完成 %{public}d 章', n);
    } catch (e) {
      this.errMsg = '刷新失败: ' + (e as Error).message;
    }
    this.loading = false;
  }

  /** 点章：投递一次跳章请求，让阅读页消费，然后返回 */
  private pick(idx: number): void {
    // 卷名没有正文，点了也只会让阅读页去请求一个空 URL。这里直接拦住并提示，
    // 不让用户以为「点不动 = 卡死了」。
    if (this.isVolumeRow(idx)) {
      this.notice = '「卷名」没有正文，读的时候会自动跳过';
      this.noticeType = NOTICE_INFO;
      return;
    }
    NavSignals.postPick(this.bookId, idx);
    router.back();
  }

  /** 该目录行是不是卷名/空标题（没有正文） */
  private isVolumeRow(idx: number): boolean {
    return this.ci.readableOf(idx) < 0;
  }

  private isRead(idx: number): boolean {
    return this.readTo >= 0 && idx < this.readTo;
  }

  /** 这一章的正文是不是已经在缓存里（离线可读） */
  private isCached(url: string): boolean {
    return url.length > 0 && this.cachedUrls.indexOf(url) >= 0;
  }

  /**
   * 当前目录里有多少章已缓存。
   *
   * 按 URL 比对，所以换过源的书只算**当前源**缓存过的那些。
   */
  private countCached(): number {
    let n: number = 0;
    for (let i = 0; i < this.fullList.length; i++) {
      if (this.isCached(this.fullList[i].url)) {
        n++;
      }
    }
    return n;
  }

  @Builder
  topTrailing() {
    AppButton({
      label: '刷新',
      variant: BTN_OUTLINE,
      h: 30,
      fs: 13,
      w: 62,
      active: !this.loading,
      onTap: (): void => { this.refresh(); }
    })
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
        title: this.bookName.length > 0 ? this.bookName : '目录',
        subtitle: this.loading ? '读取中…'
          : (this.cachedCount > 0
            ? (this.total + ' 章 · 已缓存 ' + this.cachedCount + ' 章')
            : (this.total + ' 章'))
      }) {
        this.topTrailing()
      }

      // ---- 搜索框 ----
      TextInput({ placeholder: '搜索章节名或章号', text: this.keyword })
        .height(36)
        .fontSize(14)
        .fontColor(AppTheme.TEXT)
        .placeholderColor(AppTheme.FAINT)
        .backgroundColor(AppTheme.BG)
        .borderRadius(10)
        .padding({ left: 12, right: 12 })
        .margin({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, top: 10, bottom: 8 })
        .onChange((v: string) => { this.applyFilter(v); })

      if (this.notice.length > 0) {
        NoticeBar({
          text: this.notice,
          type: this.noticeType,
          onDismiss: (): void => { this.notice = ''; }
        })
        .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, bottom: 6 })
      }
      if (this.errMsg.length > 0) {
        Text(this.errMsg)
          .fontSize(12)
          .fontColor(AppTheme.DANGER)
          .width('100%')
          .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, bottom: 6 })
      }

      // ---- 列表 ----
      if (this.loading && this.shown === 0) {
        SkeletonList({ count: 8, withCover: false })
          .layoutWeight(1)
      } else if (this.total === 0) {
        EmptyState({
          title: this.keyword.length > 0 ? '没有匹配的章节' : '目录是空的',
          desc: this.keyword.length > 0
            ? '换个关键词试试，也可以直接输入章号'
            : '点右上角「刷新」，从书源重新拉一次目录',
          actionLabel: this.keyword.length > 0 ? '' : '刷新目录',
          onAction: (): void => { this.refresh(); }
        })
          .layoutWeight(1)
      } else {
        List({ space: 0, initialIndex: this.initialIndex }) {
          LazyForEach(this.data, (c: Chapter, i: number) => {
            ListItem() {
              Row() {
                // 当前章左侧强调竖条（卷名永远不可能是当前章）
                Row()
                  .width(3)
                  .height(18)
                  .borderRadius(2)
                  .backgroundColor(c.index === this.currentIdx && !this.isVolumeRow(c.index)
                    ? AppTheme.ACCENT : '#00000000')
                  .margin({ right: 10 })

                Text(c.name.length > 0 ? c.name : '（卷名）')
                  .fontSize(15)
                  .fontColor(this.isVolumeRow(c.index) ? AppTheme.FAINT
                    : (c.index === this.currentIdx ? AppTheme.ACCENT
                      : (this.isRead(c.index) ? AppTheme.SUB : AppTheme.TEXT)))
                  .fontWeight(c.index === this.currentIdx && !this.isVolumeRow(c.index)
                    ? FontWeight.Medium : FontWeight.Normal)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)

                // 卷名没有正文：标出来、点击走提示；不再是可点的普通章节。
                // 「在读/已读/目录序号」三种右侧信息里，目录序号已移除——
                // 它和正文标题里的章号不是一套数字，留着只会让人反复对不上。
                if (this.isVolumeRow(c.index)) {
                  Text('卷名')
                    .fontSize(11)
                    .fontColor(AppTheme.FAINT)
                    .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                    .borderRadius(4)
                    .backgroundColor(AppTheme.BG)
                } else if (c.index === this.currentIdx) {
                  Text('在读')
                    .fontSize(11)
                    .fontColor(AppTheme.ACCENT)
                    .backgroundColor(AppTheme.ACCENT_SOFT)
                    .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                    .borderRadius(4)
                } else if (this.isRead(c.index)) {
                  Text('已读')
                    .fontSize(11)
                    .fontColor(AppTheme.FAINT)
                }

                // 「缓存」标记：这一章的正文已经在本地，离线也能读。
                // 放在最右，在读/已读/卷名在它左边——信息不打架。
                if (this.isCached(c.url)) {
                  Text('缓存')
                    .fontSize(11)
                    .fontColor(AppTheme.SUB)
                    .backgroundColor(AppTheme.BG)
                    .padding({ left: 5, right: 5, top: 2, bottom: 2 })
                    .borderRadius(4)
                    .margin({ left: 6 })
                }
              }
              .width('100%')
              .height(ROW_H)
              .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE })
              .backgroundColor(AppTheme.CARD)
            }
            .onClick(() => { this.pick(c.index); })
          }, (c: Chapter) => 'ch' + c.index + (this.ci.readableOf(c.index) < 0 ? 'v' : 'c'))
        }
        .layoutWeight(1)
        .width('100%')
        // 阔折叠/平板：目录限宽居中
        .constraintSize({ maxWidth: CONTENT_MAX_W })
        .divider({ strokeWidth: 1, color: AppTheme.LINE, startMargin: AppTheme.PAD_PAGE + 13 })
        .onReachEnd(() => {
          if (this.shown < this.view.length) {
            this.loadMore();
          }
        })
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
  }}
