/**
 * 阅读页。
 *
 * ## 职责边界
 *
 * 本页 = **状态 + 接线 + 界面**。算法与流程都搬到了 `reader/` 下：
 *
 * | 模块 | 干什么 |
 * |---|---|
 * | `reader/ReaderTypographer.ets` | 测量正文高度、二分分页、按偏移定位 |
 * | `reader/ReaderNavigator.ets` | 装章、翻页、跨章接力、预取与缓存 |
 * | `reader/ReaderSpeaker.ets` | 朗读会话（逐段朗读 + 高亮 + 自动翻页） |
 * | `reader/Paginator.ets` | 分页算法本体（纯函数） |
 * | `reader/ReaderWindow.ets` | 阅读窗口拼装（恒长双槽，纯函数） |
 * | `reader/BodyTap.ets` | 九宫格点击分区（纯函数） |
 * | `reader/TextMeasure.ets` | `measureTextSize` 封装 + px→vp 换算 |
 * | `components/ReaderPageView.ets` | 单页正文 + 朗读高亮 |
 * | `components/ReaderOverlays.ets` | 提示条 / 朗读进度线 / 缓存弹窗 |
 *
 * 页面本身只剩三样：`@State`、把状态接到各模块的钩子、`build()`。
 *
 * ## 为什么状态还留在页面
 *
 * ArkUI 的 `@State` 只能待在 `@Entry` 组件里（`@ObjectLink` 不能本地初始化、
 * `@Link` 在 `@Entry` 里被禁用），渲染状态没法整体搬走。
 * 于是搬走的是**逻辑**：普通类通过回调钩子读写页面状态。
 *
 * ## 两条最容易踩的坑
 *
 * - **分页必须实测**（AGENTS.md §1.7）：估算要打折，打折就是留白。
 *   四个坑（px/vp、含 `\n` 多算、垂直居中、页边界回退）记在
 *   `reader/ReaderTypographer.ets` 头部。
 * - **跨章是普通滑动**：窗口恒为 `[头槽] + 本章页 + [尾槽]`，
 *   头槽=上一章末页、尾槽=下一章首页，滑到槽位、动画结束后再换章。
 *   窗口模型见 `reader/ReaderWindow.ets`，会话流程见 `reader/ReaderNavigator.ets`。
 *   点击翻页（九宫格）是「命令」，不需要动画。
 */

import { router } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BookSource, Chapter, ShelfBook } from 'appcore';
import { BookService } from 'appcore';
import { ReaderTheme } from 'appcore';
import { ThemeSync } from 'appcore';
import {
  darkSignal, insetBottomSignal, insetTopSignal, SignalListener, UiSnapshot
} from 'appcore';
import { ReaderPrefs, PrefsSnapshot } from 'appcore';
import { ChapterNo } from 'appcore';
import { ReaderSheet, SheetActions } from 'appcore';
import { ReaderStatusView } from 'appcore';

// ---- 拆出去的纯逻辑模块（见 reader/ 目录）----
import { ReaderParams, DOMAIN, TAG, AUTO_PREFETCH_N, PAGE_ANIM_MS } from 'appcore';
import { ReaderSpeaker, SpeakerHooks } from 'appcore';
import { ReaderTypographer, TypoHooks, Repaginated } from 'appcore';
import { ReaderNavigator } from 'appcore';
import { NavHooks } from 'appcore';
import { ReaderWindow, WindowPage, WindowInput } from 'appcore';
import { ReaderFoot } from 'appcore';
import { ReaderTrace } from 'appcore';
import { BodyTap, TapZone, TAP_MODE_CLASSIC } from 'appcore';
import { TextMeasure } from 'appcore';
import { ReaderPageView } from 'appcore';
import { ReaderPlaceholder } from 'appcore';
import { ReaderFooter } from 'appcore';
import { ReaderNotice, ReaderTtsLine, ReaderCacheDialog } from 'appcore';

/** 页码提示常量与一次性传参语义在 reader/ReaderConst.ets + common/Signals.ets */

@Entry
@Component
struct Reader {
  @State source: BookSource | undefined = undefined;
  @State chapters: Chapter[] = [];
  @State curIndex: number = 0;
  /**
   * 全书最后一章的实际章号（菜单显示用）。
   *
   * 不在 build 里现算：`ChapterNo.lastNo` 要遍历整份目录（2500 章），
   * 每次渲染都跑一遍纯属浪费。目录只在装章/换源时变，跟着 `setChapters` 算一次。
   */
  @State lastChapterNo: number = -1;
  @State content: string = '';
  @State pages: string[] = [];
  @State pageIndex: number = 0;
  @State loading: boolean = true;
  @State loadingText: string = '准备中…';
  @State errMsg: string = '';
  @State notice: string = '';

  /**
   * Swiper 控制器：跨章接力后**强制**把窗口位置拉回 `pageIndex + 1`。
   *
   * 只靠 `.index(pageIndex + 1)` 不够：换章前后这个值可能相同
   * （比如短章只有 1 页时都是 1），ArkUI 不会重新定位，
   * Swiper 会停在用户滑到的槽位上——正文显示邻章、页脚却是新章。
   */
  private swiperCtl: SwiperController = new SwiperController();

  /** 菜单弹窗开关。这是本页**唯一**的操作面 */
  @State showSheet: boolean = false;
  /** 菜单里展开了哪个面板：0 收起 / 1 朗读 / 2 字体与布局 */
  @State sheetPanel: number = 0;

  // ---- 朗读（边听边看）----
  /** 正在朗读当前页 */
  @State speaking: boolean = false;
  /** 朗读暂停中（循环退出但媒体会话保留，随时续读） */
  @State paused: boolean = false;
  /** 当前朗读到的字符区间 [hlStart, hlEnd)；-1 表示不高亮 */
  @State hlStart: number = -1;
  @State hlEnd: number = -1;
  /**
   * 这对高亮区间**属于哪一页**。
   *
   * 必须记住：翻页动画期间 Swiper 会同时挂新旧两页，
   * 如果只按字符区间判断，旧偏移会被套到新页的文本上，
   * 于是在完全无关的段落上出现高亮（实测一次同时亮了三段）。
   * 现在只有「区间所属页 === 正在渲染的页」才画高亮。
   */
  @State hlPage: number = -1;
  /** 本页朗读进度 0~1，给菜单和底部细线用 */
  @State ttsProgress: number = 0;
  /** 定时停止：0=关，可选 1/15/30/60 分钟 */
  @State timerMin: number = 0;
  @State timerLeft: number = 0;
  /** 语速倍数。放这里而不是排版参数里，因为只影响朗读、不影响分页 */
  @State speed: number = 1.0;
  /** 本页共几段、正在念第几段。菜单显示「第 2/6 段」 */
  @State paraIndex: number = 0;
  @State paraCount: number = 0;

  // ---- 排版偏好。刻意用 4 个独立 @State，不用可变对象（见 ReaderPrefs 注释）----
  /** 字号（vp） */
  @State fontVp: number = 17;
  /** 行距（vp）= 行与行之间的距离。实际行高 = 字号 + 行距 */
  @State lineGap: number = 14;
  /** 页边距（vp，单侧） */
  @State marginVp: number = 20;
  /** 段距（vp）：段落与段落之间的距离，和行距无关 */
  @State paraGap: number = 10;
  @State themeIdx: number = 0;
  /**
   * 全局深浅色标记。系统深色切换时 ThemeSync 会改写 settings 里的主题，
   * 这里跟着同步内存态，否则正在读的这一页不会变色（V1）。
   */
  @State ui: UiSnapshot = new UiSnapshot();
  /**
   * 正文点击分区模式：0=经典九宫格（只有左中回翻）1=左侧回翻（整个左列）。
   * 用户可在「字体与布局」面板里切换，偏好持久化。
   */
  @State tapMode: number = TAP_MODE_CLASSIC;

  /**
   * 窗口的两个槽位。
   *
   * 头槽 = 上一章的**最后一页**，尾槽 = 下一章的**第一页**。
   *
   * 槽位**恒在**（窗口长度恒为「本章页数 + 2」），所以 Swiper 的下标
   * 恒为 `pageIndex + 1`，换章、改字号、邻章到货都不会平移。
   * 槽位没内容时，窗口里放一个提示页（见 `reader/ReaderWindow.ets`）。
   *
   * 槽位内容**只由「当前章是第几章」决定**——「用户刚离开的那一页」
   * 恰好就是新章在阅读顺序上的相邻页，所以不需要任何搬运动作。
   */
  @State headSlot: string = '';
  @State tailSlot: string = '';
  /** 尾槽（下一章首页）的标题 */
  @State nextTitle: string = '';
  /**
   * 底部小字要显示的 Swiper 绝对下标。
   *
   * -1 = 跟随当前页。
   *
   * 跨章滑动时，`curIndex` 要等动画结束、真正换章才变 —— 那一整段时间里
   * 屏幕上已经是下一章的第一页，页脚却还写着上一章的章名。
   * 这里存的是 `onAnimationStart` 给的 targetIndex，动画一开始就换。
   */
  @State footTarget: number = -1;
  /**
   * 当前停在窗口槽位上的方向：0 = 正文页，1 = 尾槽（下一章首页），-1 = 头槽（上一章末页）。
   * `onChange` 里只做标记，真正换章等 `onAnimationEnd`——动画期间换数据会闪。
   */
  private stubPending: number = 0;

  // ---- 缓存章节弹窗（输入要缓存的章数）----
  @State showCacheDlg: boolean = false;
  /** 输入框文本。用 string 存：数字类型在 TextInput 里做「清空重输」会跳回 0 */
  @State cacheInput: string = String(AUTO_PREFETCH_N);

  /** 沉浸式：状态栏 / 手势条高度（vp）。正文背景铺到屏幕边缘，文字避开这两条 */

  /**
   * 全局浅色/深色变化：只同步阅读主题索引。
   *
   * 阅读页的颜色来自 `ReaderTheme.xxx(themeIdx)`，不直接读 `ui.dark`，
   * 所以不需要自己存一份深浅色状态。
   */
  private onDark: SignalListener<boolean> = (_v: boolean): void => {
    this.onAppDarkChanged();
  };
  private onInTop: SignalListener<number> = (v: number): void => { this.ui.insetTop = v; };
  private onInBot: SignalListener<number> = (v: number): void => { this.ui.insetBottom = v; };

  private bookId: number = 0;
  private sourceId: number = 0;
  /** 书名/作者/封面（朗读媒体卡片显示用）。进页时取一次，书不会中途变 */
  private bookName: string = '';
  private bookAuthor: string = '';
  private bookCover: string = '';
  /** 进页时请求的页码提示，语义见 HINT_* 常量；正数表示章内字符偏移 */
  private pageHint: number = 0;
  /**
   * 进页时路由带来的**目录行号**（DB idx），-1 = 没指定。
   *
   * 阅读页内部的 `chapters`/`curIndex` 是「可读序列」的下标（卷名被剔除），
   * 所以不能在这里直接把它赋给 curIndex；由导航器拿到目录后换算一次。
   */
  private startDbIndex: number = -1;

  /** 排版器。测量正文高度 + 二分分页 + 按偏移定位 */
  private typo: ReaderTypographer = new ReaderTypographer();
  /** 导航器。装章、翻页、跨章接力、预取与缓存 */
  private nav: ReaderNavigator = new ReaderNavigator();
  /** 朗读会话。逐段朗读 + 高亮 + 自动翻页 + 语速 + 定时停止 */
  private speaker: ReaderSpeaker = new ReaderSpeaker();

  // ============================ 生命周期 ============================

  aboutToAppear(): void {
    darkSignal.bind(this.onDark);
    insetTopSignal.bind(this.onInTop);
    insetBottomSignal.bind(this.onInBot);
    const p = router.getParams() as ReaderParams;
    if (p !== undefined && p !== null) {
      this.bookId = p.bookId;
      this.sourceId = p.sourceId;
      // 目录行号先存着，等导航器读完目录、建好可读视图再换算成 curIndex
      this.startDbIndex = (p.chapterIndex === undefined || p.chapterIndex === null)
        ? -1 : p.chapterIndex;
    }
    this.bindTypo();
    this.bindNav();
    this.bindSpeaker();
    this.bindSheetActions();
    this.loadBookMeta();
    this.nav.boot();
  }

  /** 取书名/作者/封面给朗读媒体卡片。异步不阻塞装章 */
  private loadBookMeta(): void {
    if (this.bookId <= 0) {
      return;
    }
    BookService.getBook(this.bookId).then((b: ShelfBook | undefined): void => {
      if (b === undefined) {
        return;
      }
      this.bookName = b.name;
      this.bookAuthor = b.author;
      this.bookCover = b.coverUrl;
    });
  }

  /**
   * 把排版参数与测量能力注入排版器。
   *
   * 测量要用 `UIContext.getMeasureUtils()`，只能在组件里做，
   * 所以这里用 lambda 把组件的测量方法包给排版器（ArkTS 用 lambda 实现闭包）。
   */
  private bindTypo(): void {
    const hooks: TypoHooks = new TypoHooks();
    // 派生态一律现算，**不写 getter**：@State 变化时 getter 不会重新求值，
    // 会返回 undefined 进而算出 NaN（AGENTS.md §1.5）。
    hooks.fontSize = (): number => ReaderPrefs.fontSize(this.fontVp);
    hooks.lineHeight = (): number => ReaderPrefs.lineHeight(this.fontVp, this.lineGap);
    hooks.paraGap = (): number => this.paraGap;
    hooks.bodyPadH = (): number => ReaderPrefs.marginVp(this.marginVp);
    hooks.titleFont = (): number => ReaderPrefs.titleFont(this.fontVp);
    hooks.chapterTitle = (): string => this.chapterTitle();
    hooks.insetTop = (): number => this.ui.insetTop;
    hooks.insetBottom = (): number => this.ui.insetBottom;
    hooks.measurePara = (text: string, fontSize: number, lineHeight: number,
      constraintWidth: number): number => {
      return TextMeasure.height(this.getUIContext(), text, fontSize, lineHeight, constraintWidth);
    };
    hooks.measurePlain = (text: string, fontSize: number, constraintWidth: number): number => {
      return TextMeasure.height(this.getUIContext(), text, fontSize, 0, constraintWidth);
    };
    this.typo.setup(hooks);
  }

  /**
   * 底部小字整行：「章名  ·  当前页/本章页数」。
   *
   * 位置按**屏幕上那一页**算（不按已加载的当前章算）——
   * 跨章滑动时当前章还没换，但屏幕上已经是下一章了。
   * 计算本身在 `reader/ReaderFoot.ets`（纯函数），页面只负责接线。
   */
  private footText(): string {
    return ReaderFoot.line(this.footTarget, this.curIndex, this.pageIndex, this.pages.length,
      this.chapters, this.chapterTitle());
  }

  /** 把页面状态接到导航器上（打开、装章、翻页、槽位、预取都在它那儿） */
  private bindNav(): void {
    const hooks: NavHooks = new NavHooks();
    hooks.source = (): BookSource | undefined => this.source;
    hooks.sourceId = (): number => this.sourceId;
    hooks.chapters = (): Chapter[] => this.chapters;
    hooks.curIndex = (): number => this.curIndex;
    hooks.pageIndex = (): number => this.pageIndex;
    hooks.pages = (): string[] => this.pages;
    hooks.bookId = (): number => this.bookId;
    hooks.loading = (): boolean => this.loading;
    hooks.speaking = (): boolean => this.speaking;
    hooks.titleOf = (idx: number): string => this.chapterTitleOf(idx);
    hooks.pageHint = (): number => this.pageHint;
    hooks.pendingDbIndex = (): number => this.startDbIndex;
    hooks.headSlot = (): string => this.headSlot;
    hooks.tailSlot = (): string => this.tailSlot;
    hooks.ctx = (): common.UIAbilityContext => getContext(this) as common.UIAbilityContext;
    hooks.setLoading = (b: boolean): void => { this.loading = b; };
    hooks.setLoadingText = (s: string): void => { this.loadingText = s; };
    hooks.setErrMsg = (s: string): void => { this.errMsg = s; };
    hooks.setNotice = (s: string): void => { this.notice = s; };
    hooks.setContent = (s: string): void => { this.content = s; };
    hooks.setCurIndex = (i: number): void => { this.curIndex = i; };
    hooks.setPageIndex = (i: number): void => { this.pageIndex = i; };
    hooks.setPages = (p: string[]): void => { this.pages = p; };
    hooks.setSource = (s: BookSource | undefined): void => { this.source = s; };
    hooks.setSourceId = (id: number): void => { this.sourceId = id; };
    hooks.setChapters = (c: Chapter[]): void => {
      this.chapters = c;
      // 目录换了才重算末章章号（菜单右上角的「240/600」用它）
      this.lastChapterNo = ChapterNo.lastNo(c);
    };
    hooks.setPageHint = (n: number): void => { this.pageHint = n; };
    hooks.applyPrefs = (snap: PrefsSnapshot): void => {
      this.fontVp = snap.fontSize;
      this.lineGap = snap.lineGap;
      this.marginVp = snap.marginVp;
      this.paraGap = snap.paraGap;
      this.themeIdx = snap.themeIdx;
      this.speed = snap.speed;
      this.tapMode = snap.tapMode;
    };
    hooks.setFootTarget = (t: number): void => {
      this.footTarget = t;
      // 把页脚实际显示的内容记进轨迹：验证「动画一开始章名就换了」看这一行，
      // 不用去猜 @State → 渲染的链路。
      ReaderTrace.mark('页脚 → ' + this.footText());
    };
    hooks.setHeadSlot = (s: string): void => { this.headSlot = s; };
    hooks.setTailSlot = (s: string): void => { this.tailSlot = s; };
    hooks.setNextTitle = (s: string): void => { this.nextTitle = s; };
    hooks.speakerHasAutoPage = (): boolean => this.speaker.hasAutoPage();
    hooks.speakerConsumeAutoPage = (k: number): boolean => this.speaker.consumeAutoPage(k);
    hooks.pauseSpeaking = (): void => { this.speaker.pauseForNav(); };
    hooks.clearAutoPage = (): void => {
      this.speaker.clearAutoPage();
    };
    hooks.closeSheet = (): void => {
      this.showSheet = false;
    };
    // 跨章接力后强制定位：换章前后 `pageIndex + 1` 可能相同，`.index` 不重定位
    hooks.resetSwiper = (i: number): void => {
      this.swiperCtl.changeIndex(i, false);
    };
    this.nav.setup(hooks, this.typo);
  }

  /**
   * 把页面状态接到朗读会话上。
   *
   * 朗读逻辑住在 `reader/ReaderSpeaker.ets`，它不碰 UI，
   * 只通过这些回调读页面状态、写页面状态。
   *
   * ## 为什么朗读逻辑不留在阅读页
   *
   * 「边听边看」这件事要三样东西同时在场：**当前页的字符区间**（逐句高亮）、
   * **翻页**（读完自动下一页）、**分页参数**。它们全是本页的状态，
   * 所以朗读**不能做成独立页面**——那样阅读页就成了背景板，
   * 高亮和自动翻页都看不见，还得两处同步进度。
   *
   * 但**代码**可以独立成类：状态通过 `SpeakerHooks` 回调读写，
   * 页面只留 `@State` 和这层接线。
   */
  private bindSpeaker(): void {
    const hooks: SpeakerHooks = new SpeakerHooks();
    hooks.pages = (): string[] => this.pages;
    hooks.pageIndex = (): number => this.pageIndex;
    hooks.curIndex = (): number => this.curIndex;
    hooks.chapterCount = (): number => this.chapters.length;
    hooks.chapterTitle = (): string => this.chapterTitle();
    hooks.bookName = (): string => this.bookName;
    hooks.bookAuthor = (): string => this.bookAuthor;
    hooks.bookCover = (): string => this.bookCover;
    hooks.speed = (): number => this.speed;
    hooks.timerMin = (): number => this.timerMin;
    hooks.speaking = (): boolean => this.speaking;
    hooks.error = (): string => this.errMsg;
    hooks.ctx = (): common.UIAbilityContext => getContext(this) as common.UIAbilityContext;
    hooks.setPageIndex = (i: number): void => { this.pageIndex = i; };
    hooks.loadChapter = (idx: number, silent: boolean, hint: number): Promise<void> => {
      return this.nav.loadChapter(idx, silent, hint);
    };
    hooks.saveOffset = (): Promise<void> => this.nav.saveOffset();
    hooks.setSpeaking = (b: boolean): void => { this.speaking = b; };
    hooks.setPaused = (b: boolean): void => { this.paused = b; };
    hooks.setHighlight = (start: number, end: number, page: number): void => {
      this.hlStart = start;
      this.hlEnd = end;
      this.hlPage = page;
    };
    hooks.setProgress = (p: number): void => { this.ttsProgress = p; };
    hooks.setPara = (index: number, count: number): void => {
      this.paraIndex = index;
      this.paraCount = count;
    };
    hooks.setSpeed = (v: number): void => { this.speed = v; };
    hooks.setTimer = (min: number, left: number): void => {
      this.timerMin = min;
      this.timerLeft = left;
    };
    hooks.setError = (msg: string): void => { this.errMsg = msg; };
    this.speaker.setup(hooks);
  }

  /**
   * 回前台时只处理一件事：目录页选了章节。
   *
   * 排版参数不再需要同步——字体与布局面板就在本页的菜单里，
   * 改完当场 `applyLayout()` 重排，没有「从别的页面回来」这一步了。
   */
  onPageShow(): void {
    this.nav.consumeSwitchSignal();
    this.nav.consumeTocPick();
  }

  aboutToDisappear(): void {
    // 离开阅读页必须停朗读，否则会在后台一直念
    this.showSheet = false;
    this.speaker.dispose();
    darkSignal.unbind(this.onDark);
    insetTopSignal.unbind(this.onInTop);
    insetBottomSignal.unbind(this.onInBot);
  }

  // ============================ 排版调整（菜单内联）============================

  /**
   * 改完排版参数后立刻重排。
   *
   * 三步不能省：
   * 1. 边距影响**正文宽度**，必须先重算宽度再分页；
   * 2. 字号影响标题高度，`reflow()` 里的 `repaginate()` 会重算；
   * 3. `reflow()` 会按字符锚点把页码落回原处，不会跳页。
   */
  private applyLayout(): void {
    if (this.content.length === 0) {
      return;
    }
    this.typo.layoutWidth();
    this.repaginate();
    this.nav.saveOffset();
    hilog.info(DOMAIN, TAG, '布局已应用 font=%{public}d line=%{public}d margin=%{public}d → %{public}d 页',
      this.fontVp, this.lineGap, this.marginVp, this.pages.length);
  }

  /**
   * 重新分页，并把结果写回页面状态。
   *
   * 头/尾槽也是按旧参数分的页，所以一并重算。
   */
  private repaginate(): void {
    const r: Repaginated = this.typo.reflow(this.content, this.pageIndex);
    this.pages = r.pages;
    this.pageIndex = r.pageIndex;
    this.nav.prepareNeighbors();
  }

  private stepFont(delta: number): void {
    const next: number = ReaderPrefs.fontSize(this.fontVp + delta);
    if (next === this.fontVp) {
      return;
    }
    this.fontVp = next;
    ReaderPrefs.saveFont(next);
    this.applyLayout();
  }

  private stepLine(delta: number): void {
    const next: number = ReaderPrefs.lineGap(this.lineGap + delta);
    if (next === this.lineGap) {
      return;
    }
    this.lineGap = next;
    ReaderPrefs.saveLine(next);
    this.applyLayout();
  }

  private stepMargin(delta: number): void {
    const next: number = ReaderPrefs.marginVp(this.marginVp + delta);
    if (next === this.marginVp) {
      return;
    }
    this.marginVp = next;
    ReaderPrefs.saveMargin(next);
    this.applyLayout();
  }

  /** 段距只影响分页，不改正文宽度；仍走 applyLayout 保证行高/页高口径统一 */
  private stepPara(delta: number): void {
    const next: number = ReaderPrefs.paraGap(this.paraGap + delta);
    if (next === this.paraGap) {
      return;
    }
    this.paraGap = next;
    ReaderPrefs.savePara(next);
    this.applyLayout();
  }

  private setTheme(i: number): void {
    this.themeIdx = i;
    ReaderPrefs.saveTheme(i);
    // 手动切主题也要让全 App 的深浅色跟过去（深空 = 全局深色）。
    // 系统栏图标由 ThemeSync.push → Immersive.setBars 统一驱动，这里不再单独设。
    ThemeSync.applyTheme(i);
  }

  /**
   * 夜间快捷：深空 ↔ 上次浅色主题。
   *
   * 用户复核 P1-8：以前切夜间要「菜单 → 字体与布局 → 主题 → 深空」，
   * 现在菜单一级一步到位。lastLight 由 ThemeSync 内存态同步给出，
   * 不回读 DB（避免「深空要点两遍」那类时序问题）。
   */
  private toggleNight(): void {
    this.setTheme(this.themeIdx === 2 ? ThemeSync.lastLight() : 2);
  }

  /**
   * 系统深浅色变化 → ThemeSync 已把结果写进内存态，这里同步过来。
   *
   * 不要回读 settings：saveTheme 是异步落库，切主题瞬间读 DB 可能是旧值，
   * 会把刚选的主题冲掉 —— 表现为「深空要点两遍才生效」。
   */
  private onAppDarkChanged(): void {
    const idx: number = ThemeSync.currentTheme();
    if (idx !== this.themeIdx) {
      this.themeIdx = idx;
    }
  }

  /** 两个入口按钮：再点一次收起 */
  private togglePanel(p: number): void {
    this.sheetPanel = this.sheetPanel === p ? 0 : p;
  }

  /** 切换正文点击分区模式（经典九宫格 ↔ 左侧回翻），并持久化 */
  private setTapMode(mode: number): void {
    this.tapMode = mode;
    ReaderPrefs.saveTapMode(mode);
  }

  // ---- Swiper 窗口：头槽 + 本章各页 + 尾槽 ----
  // 窗口拼装算法在 reader/ReaderWindow.ets（纯函数），这里只转发。

  /**
   * 窗口数组，给 ForEach 用。
   *
   * 长度恒为「本章页数 + 2」，两个槽位恒在 → Swiper 下标恒为 `pageIndex + 1`。
   */
  private winPages(): WindowPage[] {
    const inp: WindowInput = new WindowInput();
    inp.curIndex = this.curIndex;
    inp.chapterCount = this.chapters.length;
    inp.pages = this.pages;
    inp.prevText = this.headSlot;
    inp.nextText = this.tailSlot;
    inp.nextTitle = this.nextTitle;
    inp.curTitle = this.chapterTitle();
    return ReaderWindow.build(inp);
  }

  // ============================ 加载 ============================

  /**
   * 点正文：**九宫格**分区。
   *
   * 判定规则在 `reader/BodyTap.ets`（纯函数），这里只负责执行动作。
   */
  private handleBodyTap(e: ClickEvent): void {
    const zone: TapZone = BodyTap.zone(e.x, e.y, this.typo.viewW(), this.typo.viewH(), this.tapMode);
    if (zone === TapZone.PREV) {
      this.nav.prevPage();
    } else if (zone === TapZone.MENU) {
      this.showSheet = true;
    } else {
      this.nav.nextPage();
    }
  }

  // ============================ 菜单动作 ============================

  /**
   * 关弹窗后再做事。
   *
   * `bindSheet` 默认 `SheetMode.OVERLAY`，是**窗口级**浮层，盖在所有页面之上。
   * 如果页面先切走、弹窗还在收，会看到「新页面上浮着一个旧弹窗」闪一下。
   */
  private closeSheetThen(action: () => void): void {
    this.showSheet = false;
    setTimeout(action, 260);
  }

  private openToc(): void {
    this.closeSheetThen((): void => {
      router.pushUrl({
        url: 'pages/Toc',
        params: {
          bookId: this.bookId,
          sourceId: this.sourceId,
          // 目录页按**目录行号**定位（阅读页内部是可读序列下标，必须换算）
          chapterIndex: this.nav.currentDbIndex(),
          from: 'reader'
        }
      });
    });
  }

  private openDetail(): void {
    this.closeSheetThen((): void => {
      router.pushUrl({
        url: 'pages/BookDetail',
        params: { bookId: this.bookId, sourceId: this.sourceId }
      });
    });
  }

  /** 换源页 */
  private openChangeSource(): void {
    // 弹窗是窗口级浮层，必须先收再跳（AGENTS §5）
    this.closeSheetThen((): void => {
      router.pushUrl({
        url: 'pages/ChangeSource',
        params: { bookId: this.bookId }
      });
    });
  }

  // ============================ UI ============================

  /**
   * 菜单动作。集中在一处绑定，免得 @Builder 里堆 17 段 lambda。
   *
   * 回调由这里用 lambda 绑定（捕获组件的 `this`），所以它们读到的
   * 永远是页面的最新状态。
   */
  private sheetActions: SheetActions = new SheetActions();

  private bindSheetActions(): void {
    const a: SheetActions = this.sheetActions;
    a.onBack = (): void => { this.showSheet = false; router.back(); };
    a.onPanel = (p: number): void => { this.togglePanel(p); };
    a.onPrevChapter = (): void => { this.nav.prevChapter(); };
    a.onNextChapter = (): void => { this.nav.nextChapter(); };
    // 朗读不关弹窗：用户大概率想看着进度和「暂停/停止」，关掉反而要多点一次
    a.onSpeakToggle = (): void => { this.speaker.toggle(); };
    a.onSpeakStop = (): void => { this.speaker.stopAll(); };
    a.onSpeed = (delta: number): void => { this.speaker.applySpeed(delta); };
    a.onTimer = (): void => { this.speaker.cycleTimer(); };
    a.onFont = (delta: number): void => { this.stepFont(delta); };
    a.onLine = (delta: number): void => { this.stepLine(delta); };
    a.onMargin = (delta: number): void => { this.stepMargin(delta); };
    a.onPara = (delta: number): void => { this.stepPara(delta); };
    a.onTheme = (i: number): void => { this.setTheme(i); };
    a.onToggleNight = (): void => { this.toggleNight(); };
    a.onTapMode = (m: number): void => { this.setTapMode(m); };
    a.onOpenToc = (): void => { this.openToc(); };
    a.onOpenDetail = (): void => { this.openDetail(); };
    a.onRefreshChapter = (): void => { this.nav.refreshChapter(); };
    a.onCacheChapter = (): void => { this.openCacheDialog(); };
    a.onChangeSource = (): void => { this.openChangeSource(); };
  }

  @Builder
  sheetContent() {
    ReaderSheet({
      themeIdx: this.themeIdx,
      chapterTitle: this.chapterTitle(),
      chapterIndex: this.curIndex,
      chapterCount: this.chapters.length,
      lastChapterNo: this.lastChapterNo,
      pageIndex: this.pageIndex,
      pageCount: this.pages.length,
      panel: this.sheetPanel,
      speaking: this.speaking,
      paused: this.paused,
      ttsProgress: this.ttsProgress,
      paraIndex: this.paraIndex,
      paraCount: this.paraCount,
      speed: this.speed,
      timerMin: this.timerMin,
      timerLeft: this.timerLeft,
      fontVp: this.fontVp,
      lineGap: this.lineGap,
      marginVp: this.marginVp,
      paraGap: this.paraGap,
      tapMode: this.tapMode,
      actions: this.sheetActions
    })
  }

  /** 菜单点「缓存章节」：先收弹窗，再弹数量输入框 */
  private openCacheDialog(): void {
    if (this.source === undefined || this.chapters.length === 0) {
      return;
    }
    this.closeSheetThen((): void => {
      this.cacheInput = String(AUTO_PREFETCH_N);
      this.showCacheDlg = true;
    });
  }

  build() {
    Column() {
      Stack({ alignContent: Alignment.Bottom }) {
        if (this.loading || this.errMsg.length > 0) {
          // 加载中 / 失败态：抽到 `ReaderStatusView`（加载中整块可点开菜单；
          // 失败页有「跳到下一章 / 重试 / 跳过缓存重抓 / 打开菜单」）
          ReaderStatusView({
            loading: this.loading,
            loadingText: this.loadingText,
            errMsg: this.errMsg,
            themeIdx: this.themeIdx,
            onMenu: (): void => { this.showSheet = true; },
            onSkip: (): void => { this.nav.skipFailedChapter(); },
            onRetry: (): void => { this.nav.retryChapter(); },
            onRefresh: (): void => { this.nav.refreshChapter(); }
          })
        } else {
          Swiper(this.swiperCtl) {
            // 窗口 = [头槽] + 本章各页 + [尾槽]
            // 槽位恒在 → 长度恒为「本章页数 + 2」→ 下标恒为 pageIndex + 1，
            // 跨章与章内是同一种原生滑动。
            ForEach(this.winPages(), (wp: WindowPage) => {
              if (wp.placeholder) {
                // 槽位没内容：放一个说明性的提示页。
                // 不用「本章边界页副本」占位——那会让用户滑过去看到同一页又出现一遍。
                ReaderPlaceholder({
                  hint: wp.hint,
                  themeIdx: this.themeIdx
                })
              } else {
                ReaderPageView({
                  pg: wp.text,
                  title: wp.title,
                  // 章内页号：槽位是越界值，天然不会命中朗读高亮
                  curPage: wp.chapterIndex,
                  fontSize: ReaderPrefs.fontSize(this.fontVp),
                  titleFont: ReaderPrefs.titleFont(this.fontVp),
                  lineHeight: ReaderPrefs.lineHeight(this.fontVp, this.lineGap),
                  fgColor: ReaderTheme.body(this.themeIdx),
                  paraGap: this.paraGap,
                  themeIdx: this.themeIdx,
                  padH: ReaderPrefs.marginVp(this.marginVp),
                  speaking: this.speaking,
                  hlPage: this.hlPage,
                  hlStart: this.hlStart,
                  hlEnd: this.hlEnd,
                  onTap: (e: ClickEvent): void => {
                    this.handleBodyTap(e);
                  }
                })
              }
            }, (wp: WindowPage) => wp.key)
          }
          // 恒定：头槽恒在，所以本章第 1 页永远在窗口下标 1
          .index(this.pageIndex + ReaderWindow.base())
          .indicator(false)
          .loop(false)
          .duration(PAGE_ANIM_MS)
          // 动画**开始**就回调（比 onChange 早一整个动画）。
          // 跨章时靠它提前把页脚的章名换成目标章，否则要等动画结束才换。
          .onAnimationStart((_index: number, targetIndex: number) => {
            this.nav.onSwiperAnimationStart(targetIndex);
          })
          .onChange((i: number) => {
            this.nav.onSwiperChange(i);
          })
          // 滑到槽位、动画停下之后再换章：动画期间换数据会闪。
          .onAnimationEnd((_index: number) => {
            this.nav.onSwiperAnimationEnd();
          })
          .width('100%')
          .height('100%')
          .backgroundColor(ReaderTheme.bg(this.themeIdx))
          .onAreaChange((_old: Area, now: Area) => {
            // 正文区的真实宽高只有布局完成才知道。boot 时按屏幕尺寸估的那份必然有偏差，
            // 偏差就是「页面没填满」「最后一行被裁」或者「折叠后行宽全错」。
            //
            // 宽度也要校准：阔折叠展开、分屏、旋转都会改窗口宽度，而
            // 宽度是按 **display 宽度**算的，在分屏/悬浮窗下和窗口宽度不等。
            // 只校高度不校宽度 → 展开后分页按旧宽度算，右边一截字被裁掉。
            const changed: boolean = this.typo.applyMeasuredSize(Number(now.width), Number(now.height));
            if (changed && this.content.length > 0) {
              // reflow 会按当前页记住的位置重新定位，不会跳页
              this.repaginate();
            }
          })
        }

        // 提示条：浮层，不占正文高度（放布局流里会触发重排、跳页码）
        if (this.notice.length > 0) {
          ReaderNotice({
            text: this.notice,
            themeIdx: this.themeIdx,
            onClose: (): void => {
              this.notice = '';
            }
          })
        }

        // 朗读进度线：3 vp，贴在正文下方，不遮字、不占布局流。
        // 完整的朗读控制（停止/语速/定时）在菜单里，屏幕上不放按钮。
        if (this.speaking) {
          ReaderTtsLine({
            progress: this.ttsProgress,
            themeIdx: this.themeIdx
          })
        }

        // ---- 缓存章节弹窗 ----
        // 做成页面内的全屏浮层，不用第二个 bindSheet：
        // 它是由**弹窗里的按钮**触发的，开 sheet 套 sheet 时层级和收起动画都会打架。
        if (this.showCacheDlg) {
          ReaderCacheDialog({
            cacheInput: this.cacheInput,
            themeIdx: this.themeIdx,
            onInput: (v: string): void => {
              this.cacheInput = v;
            },
            onCancel: (): void => {
              this.showCacheDlg = false;
            },
            onConfirm: (): void => {
              this.showCacheDlg = false;
              this.nav.runCache(ReaderNavigator.cacheCount(this.cacheInput));
            },
            onQuick: (n: number): void => {
              this.cacheInput = String(n);
            }
          })
        }
      }
      .layoutWeight(1)
      .width('100%')

      // ---- 底部小字：章名 + 当前页/本章页数 ----
      // 放在 Swiper **外面**（布局流里、固定高度）：
      // 浮在正文上会盖住最后一行字，高度会变又会触发重排。
      ReaderFooter({
        text: this.footText(),
        themeIdx: this.themeIdx
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ReaderTheme.bg(this.themeIdx))
    // 沉浸式：背景铺到屏幕边缘，正文避开状态栏与手势条
    .padding({ top: this.ui.insetTop, bottom: this.ui.insetBottom })
    .bindSheet($$this.showSheet, this.sheetContent(), {
      height: SheetSize.FIT_CONTENT,
      dragBar: true,
      showClose: false,
      preferType: SheetType.BOTTOM,
      backgroundColor: ReaderTheme.sheetBg(this.themeIdx),
      onDisappear: (): void => {
        this.showSheet = false;
      }
    })
  }

  /** 当前章标题。目录没加载出来时先占位 */
  private chapterTitle(): string {
    if (this.chapters.length === 0) {
      return '加载中';
    }
    if (this.curIndex < 0 || this.curIndex >= this.chapters.length) {
      return '';
    }
    return this.chapters[this.curIndex].name;
  }

  /** 任意一章的标题。导航器要拿邻章标题算槽位的标题高度 */
  private chapterTitleOf(idx: number): string {
    if (idx < 0 || idx >= this.chapters.length) {
      return '';
    }
    return this.chapters[idx].name;
  }
}
