/**
 * 分页引擎（纯算法，不依赖 ArkUI）。
 *
 * ## 为什么单独成文件
 *
 * 分页是阅读页最容易出错的一块（AGENTS.md §1.7 记了四个坑），
 * 但它本身是**纯计算**：给定文本和排版参数，算出每页的字符串。
 * 混在页面文件里既看不清算法，也没法单独验证。
 *
 * ## 三条铁律（搬移自原页面实现，逻辑一字未改）
 *
 * 1. **必须实测**：`measureTextSize` 测真实高度 + 二分找断点。
 *    估算永远要打折，打折就是留白。
 * 2. **段落允许在页边界截断**，剩余顺延下一页——**不在页边界回退找标点**，
 *    回退的代价常常正好是一整行，等于主动留白。
 * 3. **页首换行要跳过**：换行渲染成空行，从换行开始分页会白白空掉一两行。
 */

/**
 * 一章分好页的结果。
 *
 * ## 为什么邻章只留首/末两页
 *
 * 每章第一页要扣章节标题高度，末页也要按同一套参数排版。
 * 直接拿邻章整章分页缓存会让内存翻三倍，所以只留首/末两页的字符串。
 */
export class PagedChapter {
  /** 每页的正文（已裁掉页尾换行） */
  pages: string[] = [];
  /** 每页在章内的起始字符偏移（只对本章有用，邻章丢弃） */
  starts: number[] = [];
}

/**
 * 本次分页用的排版参数 + 测量能力。
 *
 * 做成**可变对象**而不是每次传参：改字号/行距/边距时页面直接改这里，
 * 分页器始终看到最新值，不需要重建实例。
 *
 * 测量能力由页面注入（lambda 捕获组件的 `this`）：测量要
 * `UIContext.getMeasureUtils()`，本模块拿不到。
 */
export class PageMetrics {
  /** 正文可用高度（vp） */
  bodyH: number = 0;
  /** 正文可用宽度（vp） */
  bodyW: number = 0;
  /** 行高（vp） */
  lineHeight: number = 0;
  /** 段距（vp） */
  paraGap: number = 0;

  /**
   * 测量一段**不含换行**的文本渲染出来有多高（vp）。
   *
   * 单位陷阱（AGENTS.md §1.7）：`measureTextSize` 返回值是 **px**，
   * 而 `constraintWidth` 输入是 **vp**。不转换会差 3 倍。转换在页面侧做。
   */
  measurePara: (p: string) => number = (_p: string): number => 0;

  /** 测量任意文本（可含换行）的高度（vp）。段落之间用 paraGap，空行不单独占一行 */
  measureH: (s: string) => number = (_s: string): number => 0;

  /**
   * 排版参数还没就绪时的补救钩子。
   *
   * 页面首次进入时 `bodyH` 是 0（要等 `Swiper.onAreaChange` 实测）。
   * 原实现在这里回头调 `layoutBody()` 重新估算——保留这个行为，
   * 由页面注入具体怎么估。
   */
  ensureLayout: () => void = (): void => {};
}

/**
 * 分页器。
 *
 * 用法：页面持有一个 `PageMetrics` 实例和本类实例，
 * 改排版参数时改 metrics，然后调 `paginateInto`。
 */
export class Paginator {
  private m: PageMetrics;

  constructor(m: PageMetrics) {
    this.m = m;
  }

  /**
   * 按「这一页还能放下多少行」逐页填充。
   *
   * 每页做一次二分测量：找最大的 end，使 text[start, end) 的渲染高度不超过本页可用高度。
   */
  paginateInto(text: string, titleH: number): PagedChapter {
    const out: PagedChapter = new PagedChapter();
    if (text.length === 0) {
      out.pages = [''];
      return out;
    }
    if (this.m.bodyH <= 0 || this.m.bodyW <= 0) {
      this.m.ensureLayout();
    }
    let start: number = 0;
    let guard: number = 0;
    while (start < text.length && guard < 4000) {
      guard++;
      // 跳过页首换行：换行渲染成空行，从换行开始分页会白白空掉一两行
      while (start < text.length && text.charCodeAt(start) === 10) {
        start++;
      }
      if (start >= text.length) {
        break;
      }
      // 第 1 页要扣掉章节标题占的高度
      let cap: number = this.m.bodyH - (out.pages.length === 0 ? titleH : 0);
      if (cap < this.m.lineHeight) {
        cap = this.m.lineHeight;   // 标题再高也要保证至少放一行，否则死循环
      }
      const rest: string = text.substring(start);
      // 剩下的全放得下 → 收尾
      if (this.m.measureH(rest) <= cap) {
        out.starts.push(start);
        out.pages.push(Paginator.trimTail(rest));
        break;
      }
      // 二分：找最大的 n 使 text[start, start+n) 高度 <= cap
      let lo: number = 1;
      let hi: number = rest.length - 1;
      while (lo < hi) {
        const mid: number = Math.ceil((lo + hi) / 2);
        if (this.m.measureH(text.substring(start, start + mid)) <= cap) {
          lo = mid;
        } else {
          hi = mid - 1;
        }
      }
      let end: number = start + lo;
      // 避开把代理对（emoji 等）劈成两半，那会渲染成乱码方块
      const cc: number = text.charCodeAt(end - 1);
      if (cc >= 0xD800 && cc <= 0xDBFF && end > start + 1) {
        end--;
      }
      out.starts.push(start);
      // 页尾换行同理：留在页尾就是底部一条空白
      out.pages.push(Paginator.trimTail(text.substring(start, end)));
      start = end;
    }
    if (out.pages.length === 0) {
      out.pages = [''];
    }
    return out;
  }

  /** 去掉页尾换行：换行渲染成空行，留在页尾就是底部一条空白 */
  static trimTail(s: string): string {
    let e: number = s.length;
    while (e > 0 && s.charCodeAt(e - 1) === 10) {
      e--;
    }
    return e === s.length ? s : s.substring(0, e);
  }
}
