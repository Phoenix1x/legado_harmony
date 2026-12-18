/**
 * 阅读会话与导航：打开书、装章、翻页、跨章接力、预取与缓存。
 *
 * ## 为什么独立成文件
 *
 * 这一块是阅读页的「会话逻辑」：抓正文、换章、翻页、记进度、备槽位。
 * 它和 UI 无关，却要读写页面状态，所以做法和 `ReaderSpeaker` 一样：
 * **普通类 + 回调钩子**（`NavHooks`），页面只留 `@State` 和接线。
 *
 * ## 三条不能破的约束
 *
 * 1. **换章 = 换一整套窗口内容**。两个槽位按新章号重新定：
 *    能立刻复用的（旧章的首/末页）当场填上，另一个先留空（窗口里显示提示页），
 *    同时作废还在跑的邻章准备任务。
 * 2. **换章后要挡掉一次 `onChange`**。Swiper 会拿**旧位置**算出的索引回调一次，
 *    把刚设好的落点覆盖掉——表现是「滑到下一章却停在末页」。
 * 3. **跨章换的是一整批新页面**：先把翻页动画关掉，否则 Swiper 在全新 children 上
 *    从旧页码滑到新页码会渲染中间帧（那几帧就是肉眼看到的「闪」）。
 */

import { hilog } from '@kit.PerformanceAnalysisKit';
import { common } from '@kit.AbilityKit';
import { BookSource, Chapter, ShelfBook, Progress } from '../data/Models';
import { BookService } from '../service/BookService';
import { ContentCache } from '../service/ContentCache';
import { Db } from '../data/Db';
import { JsEngine } from '../engine/JsEngine';
import { ReaderTheme } from '../common/ReaderTheme';
import { ReaderPrefs, PrefsSnapshot } from '../common/ReaderPrefs';
import { NavSignals } from '../common/Signals';
import { ChapterIndex } from '../common/ChapterIndex';
import { Prefetcher } from './Prefetch';
import { ReaderTypographer } from './ReaderTypographer';
import { ReaderWindow } from './ReaderWindow';
import { ReaderTrace } from './ReaderTrace';
import { NavHooks } from './NavHooks';
import { ReaderFetch } from './ReaderFetch';
import { NeighborLoader } from './NeighborLoader';
import { HINT_FIRST_PAGE, HINT_LAST_PAGE, DOMAIN, TAG } from './ReaderConst';

/**
 * 导航层需要页面的哪些能力（回调契约）→ `reader/NavHooks.ets`。
 *
 * 单独成文件的原因：钩子被导航器与抓取器共用，放在这里会形成循环依赖。
 */
export class ReaderNavigator {
  /** 预取器。抓取与「什么时候让路」的策略都在它那儿 */
  private prefetcher: Prefetcher = new Prefetcher();
  /** 邻章准备的任务令牌：换章/重排后旧任务作废 */
  private neighborToken: number = 0;
  /**
   * 正在占用引擎的任务数（备邻章）。
   *
   * 引擎是**单 Worker 串行队列**（`JsEngine.sendSeq`），预取和邻章准备抢同一条队。
   * 预取逐章串行抓，所以邻章准备最多排在**一个**在途预取后面；
   * 但如果预取继续往下抓，邻章准备要排在**一串**后面。
   * 这个计数就是让预取知道「有人在插队」，先停下别抓了。
   */
  private busyCount: number = 0;
  /**
   * 当前停在窗口槽位上的方向：0 = 正文页，1 = 尾槽（下一章首页），-1 = 头槽（上一章末页）。
   *
   * `onChange` 里只做标记，真正换章等 `onAnimationEnd`——动画期间换数据必闪。
   */
  private stubPending: number = 0;
  /**
   * 停在占位槽上等着切章：0 = 无，±1 = 方向。
   *
   * 邻章正文还没备好时，用户滑到的是提示页；内容到了自动补切。
   */
  private waitingSlot: number = 0;

  private h: NavHooks = new NavHooks();
  private typo: ReaderTypographer = new ReaderTypographer();
  /**
   * 目录的可读视图。
   *
   * 页面上的 `chapters` 只是 `ci.readable`——卷名/空标题条目被剔掉，
   * 所以窗口、页脚、朗读、预取里所有 `curIndex ± 1` 都天然跳过它们，
   * 不需要在十几个跨章点各判一次。
   *
   * `progress`/路由参数/目录跳章仍用 DB 行号，只在本类里换算。
   */
  private ci: ChapterIndex = ChapterIndex.build([]);
  /**
   * 本次会话里正文拿不到的章节（DB 行号）。
   *
   * 只留在内存：不写库、不跨进程。目的是同一会话里不反复对同一章发请求、
   * 反复闪「打不开」。错误页的「重试」会删掉对应记录再抓一次。
   */
  private brokenDb: Set<number> = new Set<number>();
  /** 最近一次 loadChapter 的目标可读下标。失败页「跳到下一章」从它 +1 开始 */
  private failedReadIdx: number = -1;
  /**
   * 邻章准备（头/尾槽内容 + 抓不到时按方向记失败）。
   *
   * 拆出去是因为它只跟「抓邻章、分页取首末页」有关，不参与导航决策；
   * 里面还要处理「用户正滑到槽位时抓不到」→ 错误页的出口。
   */
  private loader: NeighborLoader = new NeighborLoader();
  /**
   * 抓取动作（重抓本章 / 预取 / 手动缓存）。
   *
   * 拆出去是因为那是**网络动作**，不是导航逻辑；两边共用同一个 `prefetcher`，
   * 所以「重抓/缓存」才能先把后台预取停掉。
   */
  private fetcher: ReaderFetch = new ReaderFetch();

  /** 绑定页面能力与排版器 */
  setup(h: NavHooks, typo: ReaderTypographer): void {
    this.h = h;
    this.typo = typo;
    this.loader.setup(h, typo,
      (): number => this.neighborToken,
      (): number => this.waitingSlot,
      (): Promise<void> => this.maybeSwitchWaiting(),
      (idx: number, msg: string): void => { this.showBrokenChapter(idx, msg); });
    this.prefetcher.setup(
      (src: BookSource, url: string): Promise<void> => {
        return BookService.fetchContent(src, url, this.h.bookId(), false).then((): void => {});
      },
      // 页面在 loading（抓正文遮罩）**或**邻章正在准备 → 预取让路
      (): boolean => this.h.loading() || this.busyCount > 0,
      (msg: string): void => {
        hilog.info(DOMAIN, TAG, '%{public}s', msg);
      }
    );
    // 抓取器与导航器共用预取器；重抓本章后要把邻居重新备一遍
    this.fetcher.setup(h, typo, this.prefetcher, (): void => {
      this.prepareNeighbors();
    });
  }

  // ============================ Swiper 回调 ============================

  /**
   * `Swiper.onAnimationStart`：翻页动画**开始**。
   *
   * 比 `onChange`（动画结束才回调）早一整个动画时长。
   * 跨章时用它把页脚的章名提前换成目标章——
   * 否则从「开始滑」到「换章完成」这段时间里，页脚一直写着上一章。
   *
   * @param targetIndex Swiper 的目标绝对下标
   */
  onSwiperAnimationStart(targetIndex: number): void {
    ReaderTrace.mark('onAnimationStart target=' + targetIndex
      + ' → 页脚提前换章（onChange 还没来）');
    this.h.setFootTarget(targetIndex);
  }

  /**
   * `Swiper.onChange`：用户翻到了窗口的第 i 格。
   *
   * ## 为什么用「离当前页一页之内」来判回声
   *
   * 换章/换页是**程序性**改动，ArkUI 改完 children 后会回调一次 `onChange`，
   * 报的是**旧下标**（实测：换章后报了 3 次，下标各不相同）。
   *
   * 旧实现用「换章后 400ms 内一律忽略」来挡，副作用是**把用户这 400ms 内的
   * 真实滑动也一起吞掉**（`AGENTS.md §5` 记了这条，实测「快速连滑会卡住/弹回」）。
   * 换成「计数制」也不可靠——「忽略几次」是猜的。
   *
   * 这里的判据是：**用户滑动必然是 ±1 页**。
   * - 落点 `k` 离当前 `pageIndex` 超过 1 → 一定是程序性回声，丢弃；
   * - 落点 `k` 恰好等于当前 `pageIndex` → 写回同一个值，无害，放行。
   *
   * 于是**不需要猜回声报什么值**，也**不会误伤用户的真实滑动**。
   * 实测（2026-10-22，见 `docs/verification-plan.md` V2.30）：手动滑动路径上
   * 一次翻页只回调一次 `onChange` 且是终值，**没有中间态**。
   */
  onSwiperChange(i: number): void {
    const pages: string[] = this.h.pages();
    // 落点确定：页脚跟着这一格走（正常页 → 当前章的某页；槽位 → 邻章）
    this.h.setFootTarget(i);
    const k: number = i - ReaderWindow.base();   // 章内页号（-1 = 头槽，pages.length = 尾槽）
    const cur: number = this.h.pageIndex();
    const autoPage: boolean = this.h.speakerHasAutoPage();
    ReaderTrace.mark('onChange i=' + i + ' k=' + k + ' pageIndex=' + cur
      + ' pages=' + pages.length
      + ' head=' + (this.h.headSlot().length > 0 ? '有' : '无')
      + ' tail=' + (this.h.tailSlot().length > 0 ? '有' : '无')
      + ' autoPage=' + (autoPage ? 'Y' : 'N'));
    // 越界：不可能是合法落点
    if (k < -1 || k > pages.length) {
      ReaderTrace.mark('  → 越界，丢弃');
      return;
    }
    // 离当前页超过一页：程序性回声，丢弃
    if (Math.abs(k - cur) > 1) {
      ReaderTrace.mark('  → 离当前页太远，判为回声，丢弃');
      return;
    }
    if (k < 0) {
      this.stubPending = -1;          // 落在头槽（上一章末页）
      this.waitingSlot = 0;
      ReaderTrace.mark('  → 落在头槽 stub=-1');
      return;
    }
    if (k >= pages.length) {
      this.stubPending = 1;           // 落在尾槽（下一章首页）
      this.waitingSlot = 0;
      ReaderTrace.mark('  → 落在尾槽 stub=1');
      return;
    }
    this.stubPending = 0;
    this.waitingSlot = 0;
    // 朗读时页码由朗读循环驱动，这里不能被 onChange 覆盖
    if (autoPage) {
      if (this.h.speakerConsumeAutoPage(k)) {
        this.saveOffset();            // 目标是这页，动画到站，收工
      }
      return;
    }
    if (k !== cur) {
      this.h.setPageIndex(k);
      this.saveOffset();
    }
  }

  /**
   * `Swiper.onAnimationEnd`：动画停了，才可以换章。
   *
   * 动画期间换数据必闪，所以切章只在这一步做。
   */
  onSwiperAnimationEnd(): void {
    ReaderTrace.mark('onAnimationEnd stub=' + this.stubPending);
    if (this.stubPending === 0) {
      return;
    }
    const dir: number = this.stubPending;
    this.stubPending = 0;
    this.enterChapterByStub(dir);
  }

  // ============================ 打开 ============================

  /**
   * 打开这本书。
   *
   * 顺序不能乱：
   * 1. **先恢复偏好，再算分页**——否则会用默认字号分一次再重排；
   * 2. **先读目录，再恢复进度**——进度里的章号要对着目录校验；
   * 3. **引擎最后启动**——它一启动就会占用唯一的 JSVM Worker。
   */
  async boot(): Promise<void> {
    this.h.setLoading(true);
    this.h.setErrMsg('');
    try {
      const ctx: common.UIAbilityContext = this.h.ctx();

      this.h.setLoadingText('打开数据库…');
      await Db.get().init(ctx);
      await ContentCache.init(ctx);
      this.h.closeSheet();

      const snap: PrefsSnapshot = await ReaderPrefs.load();
      this.h.applyPrefs(snap);
      this.typo.layoutBody();

      this.h.setLoadingText('载入书源…');
      const src: BookSource | undefined = await BookService.getSource(this.h.sourceId());
      if (src === undefined) {
        throw new Error('书源不存在 (id=' + this.h.sourceId() + ')');
      }
      this.h.setSource(src);

      this.h.setLoadingText('读目录…');
      const all: Chapter[] = await BookService.loadChapters(this.h.bookId());
      if (all.length === 0) {
        throw new Error('目录为空');
      }
      // 页面只拿可读序列：卷名/空标题从这里开始就不存在了
      this.ci = ChapterIndex.build(all);
      this.brokenDb.clear();
      this.failedReadIdx = -1;
      this.h.setChapters(this.ci.readable);

      // 恢复进度：章 + 章内字符偏移。
      //
      // 优先级：路由参数（目录点章/继续阅读）> 阅读进度。
      // `pendingDbIndex` 只在 > 0 时生效，保持原来「0 = 未指定」的语义
      // （详情页的 readIndex 本身就是从进度来的，两者一致）。
      const prog: Progress = await BookService.loadProgress(this.h.bookId());
      const pending: number = this.h.pendingDbIndex();
      const wantDb: number = pending > 0
        ? pending
        : (prog.updatedAt > 0 ? prog.chapterIndex : 0);
      let start: number = this.ci.readableOf(wantDb);
      if (start < 0) {
        // 进度恰好落在卷名/空标题上：落到后面第一个能读的章（历史数据兜底）
        start = this.ci.firstReadableAtOrAfter(wantDb);
      }
      if (start < 0) {
        start = Math.max(0, this.ci.readable.length - 1);
      }
      this.h.setCurIndex(start);
      if (prog.updatedAt > 0 && prog.chapterIndex === wantDb && prog.charOffset > 0) {
        this.h.setPageHint(prog.charOffset);
      }

      this.h.setLoadingText('启动引擎…');
      await JsEngine.get().init(ctx);

      await this.loadChapter(this.h.curIndex(), false, this.h.pageHint());
      this.h.setPageHint(0);
      this.consumeTocPick();
    } catch (e) {
      this.h.setErrMsg('打开失败: ' + (e as Error).message);
      this.h.setLoading(false);
    }
  }

  /**
   * 从换源页回来：书还是这本，但 source_id / 目录 / 进度都换了。
   *
   * 只重读一次本地库，不重跑 `boot()`——排版参数、主题、引擎都还在，
   * 重跑反而会把用户调好的设置重置一遍。
   */
  async consumeSwitchSignal(): Promise<void> {
    if (!NavSignals.takeSwitch(this.h.bookId())) {
      return;
    }
    try {
      const book: ShelfBook | undefined = await BookService.getBook(this.h.bookId());
      if (book === undefined || book.sourceId === this.h.sourceId()) {
        return;
      }
      const src: BookSource | undefined = await BookService.getSource(book.sourceId);
      if (src === undefined) {
        return;
      }
      this.h.setSourceId(book.sourceId);
      this.h.setSource(src);
      // 换源后目录整份换了：可读视图重建、会话内的失败记录与续跳点作废
      this.ci = ChapterIndex.build(await BookService.loadChapters(this.h.bookId()));
      this.brokenDb.clear();
      this.failedReadIdx = -1;
      this.h.setChapters(this.ci.readable);
      const prog: Progress = await BookService.loadProgress(this.h.bookId());
      let start: number = this.ci.readableOf(prog.chapterIndex);
      if (start < 0) {
        start = this.ci.firstReadableAtOrAfter(prog.chapterIndex);
      }
      this.h.setCurIndex(start < 0 ? 0 : start);
      if (this.h.curIndex() < 0 || this.h.curIndex() >= this.h.chapters().length) {
        this.h.setCurIndex(0);
      }
      // 换源之后目录整个换了，旧槽位装的是**另一本书**的邻章 → 必须清掉。
      // （curIndex 可能不变，`loadChapter` 会走「同章重刷 → 槽位保持原样」那条，所以这里先清。）
      //
      // 预取的「已抓过」集合也要清：那些 URL 是**旧源**抓的，
      // 新源下同样的 URL 是另一份内容，预取会以为已经抓过而跳过 → 邻章/预取都不到位。
      this.prefetcher.invalidate();
      this.h.setHeadSlot('');
      this.h.setTailSlot('');
      this.h.setNextTitle('');
      this.h.setNotice('');
      this.h.setPageHint(0);
      await this.loadChapter(this.h.curIndex(), false, 0);
      hilog.info(DOMAIN, TAG, '换源后重载: %{public}s 第 %{public}d 章',
        src.name, this.currentDbIndex() + 1);
    } catch (e) {
      this.h.setErrMsg('换源后重载失败: ' + (e as Error).message);
    }
  }

  /** 目录页选了章节 → 跳过去 */
  consumeTocPick(): void {
    const chapters: Chapter[] = this.h.chapters();
    if (chapters.length === 0) {
      return;
    }
    // 目录页传过来的是**目录行号**（DB idx），先换算成可读下标
    const dbIdx: number = NavSignals.takePick(this.h.bookId());
    if (dbIdx < 0) {
      return;
    }
    const chap: number = this.ci.readableOf(dbIdx);
    if (chap < 0) {
      // 卷名没有正文。目录页已经拦住点击，这里是防御（旧请求/异常路径）
      this.h.setNotice('该章是卷名，没有正文');
      return;
    }
    if (chap >= chapters.length || chap === this.h.curIndex()) {
      return;
    }
    hilog.info(DOMAIN, TAG, '目录跳章 → 可读下标 %{public}d（DB 行号 %{public}d）', chap, dbIdx);
    this.loadChapter(chap);
  }

  // ============================ 装章 ============================

  /**
   * 读第 idx 章。
   *
   * @param silent 静默加载（听书同步、自动翻章）不闪 loading
   * @param hint   页码提示：0 = 首页，HINT_LAST_PAGE = 末页，HINT_FIRST_PAGE = 首页，正数 = 字符偏移
   */
  async loadChapter(idx: number, silent: boolean = false, hint: number = 0): Promise<void> {
    const src: BookSource | undefined = this.h.source();
    if (src === undefined) {
      return;
    }
    // 换章前先把旧窗口的边界内容留下来。
    //
    // 「用户刚离开的那一页」恰好就是新章在阅读顺序上的相邻页：
    // 往后换章 → 它落在新章的**头槽**；往回换章 → 它落在新章的**尾槽**。
    // 所以这里不用做任何搬运，只要在换章后把旧边界内容放到对应的槽位即可。
    const oldPages: string[] = this.h.pages();
    const oldFirst: string = oldPages.length > 0 ? oldPages[0] : '';
    const oldLast: string = oldPages.length > 0 ? oldPages[oldPages.length - 1] : '';
    const dir: number = idx - this.h.curIndex();
    const chapters: Chapter[] = this.h.chapters();
    const dbIdx: number = this.ci.dbOf(idx);
    // 失败页的「跳到下一章」从这次的目标章 +1 开始（滑动跨章失败时
    // `curIndex` 还停在旧章，不能用它算）
    this.failedReadIdx = idx;
    ReaderTrace.mark('loadChapter 开始 idx=' + idx + ' db=' + dbIdx
      + ' silent=' + silent + ' hint=' + hint
      + ' 当前章=' + this.h.curIndex() + ' pageIndex=' + this.h.pageIndex()
      + ' dir=' + dir);
    if (!silent) {
      this.h.setLoading(true);
      this.h.setLoadingText('抓正文…');
      this.h.setNotice('');
    }
    this.h.setErrMsg('');
    // 本次会话已知这章没有正文：不再发请求，直接给错误页（「重试」会清记录）
    if (dbIdx >= 0 && this.brokenDb.has(dbIdx)) {
      this.h.pauseSpeaking();
      this.h.setErrMsg('本章正文为空（本次会话已记录，可点「重试」重新抓取）');
      if (!silent) {
        this.h.setLoading(false);
      }
      return;
    }
    try {
      // 不用 `BookService.readChapter`：它内部会 `saveProgress(..., 0)`，
      // 把章内偏移清零，本函数末尾还要再写一次真正的偏移——
      // 中间那一瞬间进度是「第 N 章 · 偏移 0」，进程被杀就丢位置。
      // 这里直接取正文，进度只由末尾的 `saveOffset()` 写一次。
      if (idx < 0 || idx >= chapters.length) {
        throw new Error('章节越界: ' + idx + ' / ' + chapters.length);
      }
      const text: string = await BookService.fetchContent(
        src, chapters[idx].url, this.h.bookId(), false);
      if (text.length === 0) {
        throw new Error('正文为空');
      }
      // 之前失败过但这次成功了：把会话内的坏记录删掉
      if (dbIdx >= 0) {
        this.brokenDb.delete(dbIdx);
      }
      this.h.setContent(text);
      this.h.setCurIndex(idx);
      this.typo.titleH = this.typo.titleHeightFor(this.h.titleOf(idx));
      // 换章 = 换一整套窗口内容。两个槽位按新章号重新定：
      // - 往后换：头槽 = 旧章末页（用户刚离开的那页，手上有，立即可用）；
      // - 往回换：尾槽 = 旧章首页（同上）；
      // - 另一个槽位要重新抓邻章，先留空 → 窗口里显示提示页。
      // 同时作废还在跑的邻章准备任务。
      if (dir === 1) {
        // 往后跨**一章**：头槽 = 旧章末页 = 用户刚离开的那页，手上有，立即可用。
        // 尾槽 = 新章的下一章首页，要重新抓。
        this.h.setHeadSlot(oldLast);
        this.h.setTailSlot('');
        this.h.setNextTitle('');
      } else if (dir === -1) {
        // 往回跨**一章**：尾槽 = 旧章首页 = 用户刚离开的那页，立即可用（标题也是旧章的）。
        // 头槽 = 上一章的上一章末页，要重新抓。
        //
        // ⚠ 标题要用 `idx + 1`，**不能用 `this.h.curIndex()`**：
        // 上面 `setCurIndex(idx)` 已经把 curIndex 切成新章了，而尾槽装的是**旧章**首页，
        // 旧章就是新章的下一章。写成 curIndex 会让尾槽显示当前章的名字——
        // 表现为「往回滑一下再滑回来，正文标题还是上一章」，
        // 而底栏按目标下标推算是对的，两处对不上。
        const tailName: string = idx + 1 < chapters.length ? chapters[idx + 1].name : '';
        this.h.setHeadSlot('');
        this.h.setTailSlot(oldFirst);
        this.h.setNextTitle(tailName);
        // 把尾槽标题记进轨迹：它是「正文顶部标题」与底栏章名对不对得上的关键。
        // 尾槽装的是旧章首页，所以这里应该等于**新章的下一章**（= 刚离开的那一章）。
        ReaderTrace.mark('尾槽标题 → ' + tailName + '（旧章首页，应为第 ' + (idx + 2) + ' 章）');
      } else if (dir === 0) {
        // 同章重刷：邻居没变，槽位保持原样。
      } else {
        // 跨**多**章（目录跳章）：旧窗口的边界页跟新章的邻居不是一回事，
        // 复用会装错内容 → 两个槽位都清掉，重新抓。
        this.h.setHeadSlot('');
        this.h.setTailSlot('');
        this.h.setNextTitle('');
      }
      this.neighborToken++;
      const pages: string[] = this.typo.paginate(text);
      this.h.setPages(pages);
      // 换章是强制定位，别让未兑现的翻页标记挡住 onChange
      this.h.clearAutoPage();
      // 先定页码，再把页脚放回「跟随当前页」。
      // 顺序反了会闪一帧：pages 已经换成新章（8 页），而 pageIndex 还是旧章的 6，
      // 页脚会先算出「新章 7/8」，再变成「1/8」。
      if (hint === HINT_LAST_PAGE) {
        this.h.setPageIndex(Math.max(0, pages.length - 1));
      } else if (hint === HINT_FIRST_PAGE || hint <= 0) {
        this.h.setPageIndex(0);
      } else {
        this.h.setPageIndex(this.typo.pageIndexOf(hint));
      }
      // 换章后页脚回到「跟随当前页」：之前的 targetIndex 是旧窗口的下标，没意义了
      this.h.setFootTarget(-1);
      // 强制定位到新章目标页。
      //
      // 用户是滑到槽位上触发换章的（下标 0 或 pages.length 旧值），而新章
      // 目标页的下标 `pageIndex + 1` 可能**恰好等于换章前的值**——
      // 典型是「250（10 页，第 1 页）→ 请假章（1 页）→ 250」这类短章：
      // 换章前后都是 1，`.index()` 不变，ArkUI 不重新定位，
      // Swiper 会停在槽位那一格 → 正文显示上一章末页、页脚却写请假章 1/1。
      this.h.resetSwiper(this.h.pageIndex() + ReaderWindow.base());
      // 换章后 Swiper 会用旧位置回调一次 onChange。
      // 回声由 `onSwiperChange` 的「离当前页一页之内」判据挡掉，不需要时间窗。
      ReaderTrace.mark('loadChapter 数据已换 pages=' + pages.length
        + ' pageIndex=' + this.h.pageIndex()
        + ' 窗口长度=' + (pages.length + 2));
      // 立刻把定位结果回写：进度存的是「章内字符偏移」，
      // 不写的话重进 App 会回到本章第 1 页。
      await this.saveOffset();
      if (silent) {
        this.h.setNotice('');
      }
      // 新章落位后，后台悄悄把相邻章抓进缓存。
      // 不 await：预取是锦上添花，不能拖慢「翻到新章」这件事本身。
      this.scheduleAutoPrefetch();
      // 前后各备一页（头槽/尾槽），下次滑动就能像章内翻页一样滑过去
      this.prepareNeighbors();
    } catch (e) {
      const msg: string = '正文加载失败: ' + (e as Error).message;
      if (dbIdx >= 0) {
        this.brokenDb.add(dbIdx);
      }
      // 朗读循环手里还拿着旧分页，不停会继续往新章上套旧高亮
      this.h.pauseSpeaking();
      // 统一停在错误页（用户口径：不静默跳过）。错误页上有「跳到下一章」，
      // 用户想继续读随时能走，而不是被一句「打不开这一章」卡死。
      this.h.setErrMsg(msg);
      hilog.warn(DOMAIN, TAG, '切章失败 idx=%{public}d db=%{public}d: %{public}s',
        idx, dbIdx, msg);
    }
    if (!silent) {
      this.h.setLoading(false);
    }
  }

  /**
   * 准备前后槽位（后台跑，不阻塞当前页）。
   *
   * 只抓邻章正文（走缓存）+ 分页，取**首/末一页**字符串，不保留整章分页结果。
   * 令牌防止换章/重排后旧任务回写。
   */
  async prepareNeighbors(): Promise<void> {
    // 作废还在跑的旧邻章任务（换章/重排后旧结果不能回写槽位）
    this.neighborToken++;
    this.busyCount++;
    try {
      await this.loader.prepare();
    } finally {
      this.busyCount--;
    }
  }

  /**
   * 把「邻章抓不到」变成错误页。
   *
   * `loadChapter` 的失败路径走的是 `setErrMsg`；这里也一样，
   * 只是失败发生在后台准备阶段、用户滑到槽位时才知道。
   */
  private showBrokenChapter(idx: number, msg: string): void {
    this.waitingSlot = 0;
    this.failedReadIdx = idx;
    const dbIdx: number = this.ci.dbOf(idx);
    if (dbIdx >= 0) {
      this.brokenDb.add(dbIdx);
    }
    this.h.pauseSpeaking();
    this.h.setErrMsg(msg.length > 0 ? msg : '正文加载失败');
    this.h.setLoading(false);
  }

  // ============================ 翻页 ============================

  /** 下一页。到章尾就静默跨章（点一下只翻一页，不该整块正文消失再出现） */
  async nextPage(): Promise<void> {
    if (this.h.pageIndex() < this.h.pages().length - 1) {
      this.h.setPageIndex(this.h.pageIndex() + 1);
      await this.saveOffset();
    } else if (this.h.curIndex() < this.h.chapters().length - 1) {
      await this.loadChapter(this.h.curIndex() + 1, true, HINT_FIRST_PAGE);
    }
  }

  /** 上一页。到章首就静默跳到上一章末页 */
  async prevPage(): Promise<void> {
    if (this.h.pageIndex() > 0) {
      this.h.setPageIndex(this.h.pageIndex() - 1);
      await this.saveOffset();
    } else if (this.h.curIndex() > 0) {
      await this.loadChapter(this.h.curIndex() - 1, true, HINT_LAST_PAGE);
      await this.saveOffset();
    }
  }

  /**
   * 滑到接力页之后真正换章。
   *
   * 此刻屏幕上显示的是「下一章第一页」或「上一章最后一页」（接力页），
   * 换章后窗口重定位到**同一页内容**上，所以即使把动画时长设 0 也看不出来；
   * 用户感知到的，就是刚才那一次正常的滑动翻页。
   *
   * @param dir 1 = 向后翻（落到下一章第一页）；-1 = 往回翻（落到上一章最后一页）
   */
  async enterChapterByStub(dir: number): Promise<void> {
    const idx: number = this.h.curIndex() + dir;
    const chapters: Chapter[] = this.h.chapters();
    if (idx < 0) {
      this.h.setNotice('已经是第一章');
      return;
    }
    if (idx >= chapters.length) {
      this.h.setNotice('已经是最后一章');
      return;
    }
    // 目标槽位还没有真内容（邻章正文没备好）→ 先不换章，等内容到了自动补切。
    // 槽位里此时显示的是提示页（见 reader/ReaderWindow.ets）。
    if (!ReaderNavigator.slotReady(this.h, dir)) {
      // 这个方向的邻章已经抓失败过：内容永远不会到，别让用户对着
      // 「正在加载下一章…」干等，直接给错误页（可跳到下一章/重试）。
      const broken: boolean = this.loader.isBroken(dir);
      if (broken) {
        this.showBrokenChapter(idx, this.loader.msgOf(dir));
        return;
      }
      this.waitingSlot = dir;
      this.h.setNotice('正在加载第 ' + (idx + 1) + ' 章…');
      ReaderTrace.mark('enterChapterByStub dir=' + dir + ' → 槽位还没内容，等着');
      return;
    }
    this.waitingSlot = 0;
    hilog.info(DOMAIN, TAG, '槽位换章 → %{public}d（%{public}s）',
      idx, dir > 0 ? '首屏' : '末页');
    ReaderTrace.mark('enterChapterByStub dir=' + dir + ' → 第 ' + (idx + 1) + ' 章 '
      + (dir > 0 ? '首屏' : '末页'));
    await this.goChapter(idx, dir > 0 ? HINT_FIRST_PAGE : HINT_LAST_PAGE, true);
  }

  /**
   * 目标方向的槽位有没有真内容。
   *
   * dir > 0 看尾槽（下一章首页），dir < 0 看头槽（上一章末页）。
   */
  private static slotReady(h: NavHooks, dir: number): boolean {
    return dir > 0 ? h.tailSlot().length > 0 : h.headSlot().length > 0;
  }

  /**
   * 邻章正文到了，补上之前挂着的切章。
   *
   * 用户滑到占位槽上时不会切章（那会跳到没有内容的地方），
   * 内容备好后自动补上——用户已经在那儿了，不用再滑一次。
   */
  private async maybeSwitchWaiting(): Promise<void> {
    if (this.waitingSlot === 0) {
      return;
    }
    if (!ReaderNavigator.slotReady(this.h, this.waitingSlot)) {
      return;
    }
    const dir: number = this.waitingSlot;
    this.waitingSlot = 0;
    ReaderTrace.mark('槽位内容到了，补切 dir=' + dir);
    await this.enterChapterByStub(dir);
  }

  /** 统一的切章入口：处理朗读暂停 + 越界，再决定静默与否 */
  async goChapter(idx: number, hint: number, silent: boolean): Promise<void> {
    // 朗读中先暂停（当前段作废）：不停的话朗读循环还拿着上一章的分页与段落数组，
    // 会继续往新章节上套旧高亮（和手翻页是同一个坑，见 AGENTS.md §5）。
    // 暂停/空闲态不动——toggle 语义会把「暂停中切章」误变成恢复朗读。
    this.h.pauseSpeaking();
    await this.loadChapter(idx, silent, hint);
  }

  /**
   * 上一章 / 下一章（菜单里的按钮）。
   *
   * 与 `prevPage` 的区别：这是**章节粒度**，跳过去从头开始。
   * 朗读中先停朗读：不停的话朗读循环还拿着上一章的分页与段落数组，
   * 会继续往新章节上套旧高亮（和手翻页是同一个坑，见 AGENTS.md §5）。
   */
  async prevChapter(): Promise<void> {
    if (this.h.loading()) {
      return;
    }
    if (this.h.curIndex() <= 0) {
      this.h.setNotice('已经是第一章');
      return;
    }
    await this.goChapter(this.h.curIndex() - 1, HINT_FIRST_PAGE, false);
  }

  async nextChapter(): Promise<void> {
    if (this.h.loading()) {
      return;
    }
    if (this.h.curIndex() >= this.h.chapters().length - 1) {
      this.h.setNotice('已经是最后一章');
      return;
    }
    await this.goChapter(this.h.curIndex() + 1, HINT_FIRST_PAGE, false);
  }

  /**
   * 记进度。按「章内字符偏移」存，不是「第几页」（每页字数不相等）。
   *
   * 存的是**目录行号**（DB idx），不是阅读页的可读下标——目录页、详情页、
   * 备份恢复都按 DB 行号定位，可读下标只是阅读页内部的序列。
   */
  async saveOffset(): Promise<void> {
    try {
      const off: number = this.typo.offsetOf(this.h.pageIndex());
      const dbIdx: number = this.ci.dbOf(this.h.curIndex());
      await BookService.saveProgress(this.h.bookId(),
        dbIdx >= 0 ? dbIdx : this.h.curIndex(), off);
    } catch (e) {
      // 进度存失败不该影响阅读
    }
  }

  /** 当前章在目录里的行号（打开目录页时传参用） */
  currentDbIndex(): number {
    const dbIdx: number = this.ci.dbOf(this.h.curIndex());
    return dbIdx >= 0 ? dbIdx : this.h.curIndex();
  }

  /**
   * 错误页「跳到下一章」。
   *
   * 从**失败的目标章** +1 开始，而不是从 `curIndex` +1——
   * 滑动跨章失败时 `curIndex` 还停在旧章，用它算会跳回失败的那一章。
   */
  async skipFailedChapter(): Promise<void> {
    const from: number = this.failedReadIdx >= 0 ? this.failedReadIdx : this.h.curIndex();
    const idx: number = from + 1;
    if (idx >= this.h.chapters().length) {
      this.h.setNotice('已经是最后一章');
      return;
    }
    this.h.setErrMsg('');
    await this.loadChapter(idx, false, HINT_FIRST_PAGE);
  }

  /**
   * 错误页「重试」。先清掉本次会话的坏记录，再真正重抓一次。
   */
  async retryChapter(): Promise<void> {
    const idx: number = this.failedReadIdx >= 0 ? this.failedReadIdx : this.h.curIndex();
    const dbIdx: number = this.ci.dbOf(idx);
    if (dbIdx >= 0) {
      this.brokenDb.delete(dbIdx);
    }
    this.h.setErrMsg('');
    await this.loadChapter(idx, false, HINT_FIRST_PAGE);
  }

  // ============================ 抓取 ============================
  // 具体动作在 `reader/ReaderFetch.ets`（重抓本章 / 预取 / 手动缓存），
  // 这里只做转发——那一块是网络动作，和导航不是一回事，拆开各自都短。

  /** 强制重抓本章（跳过缓存） */
  async refreshChapter(): Promise<void> {
    await this.fetcher.refreshChapter();
  }

  /**
   * 后台预取后 N 章（阅读时自动跑）。
   *
   * 策略（延迟 1.2 秒、令牌作废、忙时让路、失败不中断）都在
   * `reader/Prefetch.ets`（纯策略，好单独验证），这里只负责喂页面状态。
   */
  async scheduleAutoPrefetch(): Promise<void> {
    await this.fetcher.scheduleAutoPrefetch();
  }

  /**
   * 把输入框里的章数收敛到 [1, CACHE_MAX]；非法输入回落到默认 5。
   */
  static cacheCount(input: string): number {
    return ReaderFetch.cacheCount(input);
  }

  /**
   * 手动缓存：从下一章开始，抓 n 章正文进缓存。
   *
   * 和自动预取共用 `content_cache`，所以两边交替跑也不会重复抓——
   * `fetchContent` 命中缓存就直接返回。
   */
  async runCache(count: number): Promise<void> {
    await this.fetcher.runCache(count);
  }
}
