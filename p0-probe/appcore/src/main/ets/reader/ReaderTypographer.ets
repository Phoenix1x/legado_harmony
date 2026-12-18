/**
 * 排版器：把正文排成页（测量 → 二分填页 → 定位）。
 *
 * ## 为什么独立成文件
 *
 * 分页是阅读页最容易出错的一块（AGENTS.md §1.7 记了四个坑），
 * 而它本质上是**纯计算**：给定文本和排版参数，算出每页的字符串。
 * 混在页面文件里既看不清主线，页面也越改越大。
 *
 * 分页算法本体在 `reader/Paginator.ets`（纯函数，可单独验证）；
 * 本类负责「喂参数、缓存测量、记录每页起始偏移」。
 *
 * ## 三条铁律（搬移自原页面实现，逻辑一字未改）
 *
 * 1. **必须实测**：`measureTextSize` 测真实高度 + 二分找断点。
 *    估算永远要打折，打折就是留白。
 * 2. **正文区高度只能实测**（`Swiper.onAreaChange`），不能拿屏幕尺寸硬减。
 * 3. **进度按「章内字符偏移」存**，不是「第几页」。每页字数不相等。
 *
 * ## 测量为什么由页面注入
 *
 * `measureTextSize` 要 `UIContext.getMeasureUtils()`，普通类拿不到。
 * 所以测量能力由页面用 lambda 注入（lambda 捕获组件的 `this`）。
 */

import { display } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Layout } from '../common/Layout';
import { PagedChapter, PageMetrics, Paginator } from './Paginator';
import { PAD_TOP, PAD_BOTTOM, TITLE_GAP, DOMAIN, TAG } from './ReaderConst';

/**
 * 排版器需要页面提供的输入。
 *
 * 全是回调：排版参数（字号/行距/段距/边距）是页面的 `@State`，
 * 改了要立刻反映到测量结果里。
 */
export class TypoHooks {
  /** 字号（vp） */
  fontSize: () => number = (): number => 17;
  /** 行高（vp） */
  lineHeight: () => number = (): number => 30;
  /** 段距（vp） */
  paraGap: () => number = (): number => 10;
  /** 左右页边距（vp，单侧） */
  bodyPadH: () => number = (): number => 20;
  /** 章节标题字号（vp） */
  titleFont: () => number = (): number => 20;
  /** 当前章标题。首页的标题块要占高度 */
  chapterTitle: () => string = (): string => '';
  /** 状态栏高度（vp）。正文要避开它 */
  insetTop: () => number = (): number => 0;
  /** 手势条高度（vp） */
  insetBottom: () => number = (): number => 0;

  /**
   * 测量一段**不含换行**的文本渲染出来有多高（vp）。
   *
   * 必须由页面注入：测量要 `UIContext.getMeasureUtils()`，普通类拿不到。
   * 测量失败时返回 -1，由排版器走「按平均字宽估算」的兜底。
   */
  measurePara: (text: string, fontSize: number, lineHeight: number, constraintWidth: number) => number =
    (_t: string, _f: number, _l: number, _c: number): number => -1;
  /** 测量任意字号的文本高度（vp）。标题没设行高，走这个 */
  measurePlain: (text: string, fontSize: number, constraintWidth: number) => number =
    (_t: string, _f: number, _c: number): number => -1;
}

/** 重新分页的结果：新的页数组 + 落点页号 */
export class Repaginated {
  pages: string[] = [];
  pageIndex: number = 0;
}

export class ReaderTypographer {
  /** 正文可用宽度（vp）。所有测量都以它为准，和 Text 的实际宽度一致 */
  bodyW: number = 0;
  /** 正文可用高度（vp）= Swiper 实测高度 - 上下内边距 */
  bodyH: number = 0;
  /** 首页章节标题块占用的高度（vp），只有第 1 页要扣 */
  titleH: number = 0;
  /** 每页起始字符在章内的偏移。存进度、改字号后定位都靠它 */
  pageStartChars: number[] = [];

  private h: TypoHooks = new TypoHooks();
  /** 段落到高度的缓存。二分找断点时同一段落会被反复测量，缓存掉绝大部分调用 */
  private paraHCache: Map<string, number> = new Map<string, number>();
  /** 分页用的排版参数。与 bodyW/bodyH/lineHeight/paraGap 同步，改一处即改全部 */
  private metrics: PageMetrics = new PageMetrics();
  /** 分页器。测量能力由 metrics 里的 lambda 注入（测量要本组件的 UIContext） */
  private paginator: Paginator = new Paginator(this.metrics);

  /** 绑定页面输入，并把测量能力接给分页器 */
  setup(h: TypoHooks): void {
    this.h = h;
    this.metrics.measurePara = (p: string): number => this.measurePara(p);
    this.metrics.measureH = (s: string): number => this.measureH(s);
    this.metrics.ensureLayout = (): void => {
      this.layoutBody();
    };
  }

  /**
   * 把排版参数同步给分页器。
   *
   * 分页器看不到组件，只能读 `metrics`。凡是改了字号/行距/宽/高，
   * 都要同步一次，否则它会拿旧参数排版。
   */
  private syncMetrics(): void {
    this.metrics.bodyH = this.bodyH;
    this.metrics.bodyW = this.bodyW;
    this.metrics.lineHeight = this.h.lineHeight();
    this.metrics.paraGap = this.h.paraGap();
  }

  // ============================ 尺寸 ============================

  /**
   * 按屏幕宽度算正文宽度；正文高度优先用实测值，实测前先按屏幕估算兜底。
   */
  layoutBody(): void {
    this.layoutWidth();
    if (this.bodyH <= 0) {
      try {
        const d = display.getDefaultDisplaySync();
        // 屏幕上没有任何常驻 bar，但要扣掉系统栏（沉浸式下正文不能压到时间/手势条上）。
        // 这只是首屏估算，`Swiper.onAreaChange` 拿到实测值后会校准一次。
        this.bodyH = px2vp(d.height) - PAD_TOP - PAD_BOTTOM
          - this.h.insetTop() - this.h.insetBottom();
      } catch (e) {
        this.bodyH = 480;
      }
    }
    this.syncMetrics();
  }

  /** 只重算宽度（改页边距时用，高度不受影响） */
  layoutWidth(): void {
    const pad: number = this.h.bodyPadH();
    try {
      const d = display.getDefaultDisplaySync();
      // 阔折叠/分屏：正文限制最大列宽，超宽时左右留白居中，避免一行 40+ 字
      this.bodyW = Layout.readBodyW(px2vp(d.width), pad);
    } catch (e) {
      this.bodyW = 320 - pad * 2;
    }
    if (this.bodyW <= 0) {
      this.bodyW = 280;
    }
    this.syncMetrics();
  }

  /**
   * 用 `Swiper.onAreaChange` 的实测尺寸校准正文区。
   *
   * 宽度也要校准：阔折叠展开、分屏、旋转都会改窗口宽度，
   * 而 `layoutWidth()` 用的是 **display 宽度**，在分屏/悬浮窗下和窗口宽度不等。
   * 只校高度不校宽度 → 展开后分页按旧宽度算，右边一截字被裁掉。
   *
   * @return true = 尺寸变了，需要重新分页
   */
  applyMeasuredSize(winW: number, winH: number): boolean {
    let changed: boolean = false;
    if (!isNaN(winW) && winW > 0) {
      const targetW: number = Layout.readBodyW(winW, this.h.bodyPadH());
      if (Math.abs(targetW - this.bodyW) >= 1) {
        this.bodyW = targetW;
        // 宽度变了，之前缓存的段落高度全部作废
        this.paraHCache.clear();
        changed = true;
      }
    }
    if (!isNaN(winH) && winH > 0) {
      const avail: number = winH - PAD_TOP - PAD_BOTTOM;
      if (avail > 0 && Math.abs(avail - this.bodyH) >= 2) {
        this.bodyH = avail;
        changed = true;
      }
    }
    return changed;
  }

  // ============================ 测量 ============================

  /**
   * 测量一段**不含换行**的文本渲染出来有多高（vp）。
   *
   * 单位陷阱：返回值是 **px**，而 constraintWidth 输入是 vp。不转换会差 3 倍。
   * 转换在页面侧做（见 `TypoHooks.measurePara`）。
   */
  private measurePara(p: string): number {
    const cached: number | undefined = this.paraHCache.get(p);
    if (cached !== undefined) {
      return cached;
    }
    let h: number = 0;
    if (p.length > 0) {
      const measured: number =
        this.h.measurePara(p, this.h.fontSize(), this.h.lineHeight(), this.bodyW);
      if (measured >= 0) {
        h = measured;
      } else {
        // 测量不可用时退回按平均字宽估算，并且估高不估低：宁可少放一行，别把字裁掉
        const perRow: number = Math.max(8, Math.floor(this.bodyW / this.h.fontSize()));
        h = Math.ceil(p.length / perRow) * this.h.lineHeight();
      }
    }
    this.paraHCache.set(p, h);
    return h;
  }

  /**
   * 测量任意文本（可含换行）的高度。
   *
   * 段落之间用 `paraGap`，**空行不再单独占一行**（书源的 `</p>` 会产出 `\n\n`，
   * 再叠空行会和段距重复）。这和 `pageContent` 的渲染方式严格对应：
   * 渲染时也是按 `\n` 切段、丢掉空段、相邻段之间加 `paraGap`。
   */
  private measureH(s: string): number {
    if (s.length === 0) {
      return 0;
    }
    let h: number = 0;
    const parts: string[] = s.split('\n');
    let hasPara: boolean = false;
    for (let i = 0; i < parts.length; i++) {
      const p: string = parts[i];
      if (p.length === 0) {
        continue;
      }
      if (hasPara) {
        h += this.h.paraGap();
      }
      h += this.measurePara(p);
      hasPara = true;
    }
    return h;
  }

  /** 测量任意字号的文本高度（给首页章节标题用，标题没设 lineHeight） */
  measureHOf(s: string, fontSize: number): number {
    if (s.length === 0) {
      return 0;
    }
    const measured: number = this.h.measurePlain(s, fontSize, this.bodyW);
    if (measured >= 0) {
      return measured;
    }
    return fontSize * 1.4;
  }

  /**
   * 正文区宽度（vp，含左右内边距）——九宫格的横向分界用它。
   *
   * 必须用**正文区**宽度而不是正文文字宽度：展开态正文限宽时，
   * 用文字宽度算出来的分界只覆盖中间那一段，两边点不动。
   */
  viewW(): number {
    return this.bodyW + this.h.bodyPadH() * 2;
  }

  /** 正文区高度（vp，含上下内边距）——九宫格的纵向分界用它 */
  viewH(): number {
    return this.bodyH + PAD_TOP + PAD_BOTTOM;
  }

  /** 章节标题块占用的高度（vp）：标题高 + 标题与正文的间距 */
  titleHeightFor(title: string): number {
    return this.measureHOf(title, this.h.titleFont()) + TITLE_GAP;
  }

  // ============================ 分页 ============================

  /**
   * 给当前章分页，并记下每页起始偏移（进度定位用）。
   *
   * 分页算法本体在 `reader/Paginator.ets`（纯函数，可单独验证）。
   * 本方法只负责三件事：把测好的排版参数喂进去、记下每页起始偏移、记日志。
   */
  paginate(text: string): string[] {
    const t0: number = Date.now();
    this.syncMetrics();
    const r: PagedChapter = this.paginator.paginateInto(text, this.titleH);
    this.pageStartChars = r.starts;
    hilog.info(DOMAIN, TAG,
      'paginate: %{public}d 页, bodyH %{public}d, titleH %{public}d, 正文 %{public}d 字, 耗时 %{public}d ms',
      r.pages.length, Math.round(this.bodyH), Math.round(this.titleH), text.length, Date.now() - t0);
    return r.pages;
  }

  /**
   * 邻章分页：只取首/末页用，不动本章的 `pageStartChars`。
   *
   * 邻章整章分页会把内存翻三倍，所以只留首/末两页的字符串。
   */
  paginateOnce(text: string, titleH: number): PagedChapter {
    this.syncMetrics();
    return this.paginator.paginateInto(text, titleH);
  }

  /** 章内字符偏移 → 页码 */
  pageIndexOf(offset: number): number {
    if (offset <= 0 || this.pageStartChars.length === 0) {
      return 0;
    }
    let target: number = 0;
    for (let i = 0; i < this.pageStartChars.length; i++) {
      if (this.pageStartChars[i] <= offset) {
        target = i;
      } else {
        break;
      }
    }
    return Math.max(0, Math.min(target, this.pageStartChars.length - 1));
  }

  /** 页码 → 章内字符偏移（存进度用） */
  offsetOf(pageIndex: number): number {
    if (pageIndex < 0 || pageIndex >= this.pageStartChars.length) {
      return 0;
    }
    return this.pageStartChars[pageIndex];
  }

  /** 重新分页，并尽量停在原来读到的地方 */
  repaginate(text: string, curPage: number): Repaginated {
    const out: Repaginated = new Repaginated();
    const anchor: number = this.offsetOf(curPage);
    this.titleH = this.titleHeightFor(this.h.chapterTitle());
    out.pages = this.paginate(text);
    out.pageIndex = this.pageIndexOf(anchor);
    return out;
  }

  /** 改字号 / 行距 / 边距 / 实测尺寸变化后重新分页 */
  reflow(text: string, curPage: number): Repaginated {
    // 字号或宽度变了，之前缓存的段落高度全部作废
    this.paraHCache.clear();
    return this.repaginate(text, curPage);
  }
}
