/**
 * 宽屏 / 折叠屏（HOP 阔折叠）布局常量与换算。
 *
 * ## 为什么需要它
 *
 * 手机竖屏宽度约 360~400vp，而这个工程原来的排版是按「一屏一行放得下」
 * 硬写死的：书架单列、正文铺满、弹窗铺满、内边距 20。
 * 到了 Pura X Max 这种**展开约 700~800vp** 的阔折叠上：
 *
 * - 正文一行能塞 40+ 个汉字，眼睛回行会串行（阅读类 App 的经典问题）
 * - 书架单列卡片被拉成一条 800vp 的长条，封面和文字隔着一大片空白
 * - 设置弹窗、列表页同样被拉宽，视觉上「散架」
 *
 * ## 两条策略
 *
 * 1. **内容页限宽 + 居中**：内容页最大 760vp，超过就左右留白。
 * 2. **书架换列**：≥600vp 两列、≥900vp 三列，卡片保持原来的手感。
 *
 * ## ⚠ 阅读正文**不限宽**（2026-10-22 改）
 *
 * 原来正文限宽 640vp（理由是「一行 40+ 字眼睛回行会串行」）。
 * 真机实测后用户要求**展开态放开**：正文铺满窗口宽度。
 *
 * 限宽还带来一个副作用：阅读页的**九宫格点击分区**是从正文宽度推出来的，
 * 展开态正文被限在中间 640vp，点击分区就只覆盖中间那一段、
 * 两边点不动（见 `reader/BodyTap.ets`）。
 * 现在正文宽度 = 窗口宽 - 两侧边距，点击分区也跟着铺满。
 * 
 * ## 宽度从哪来
 *
 * `EntryAbility` 在主窗口上挂 `windowSizeChange`，把**像素宽**写进
 * `winWpxSignal`（见 `common/Signals.ets`）；页面订阅后自己 `px2vp` 换算。
 * 折叠/展开、分屏、旋转都会触发这个回调，所以页面不需要自己监听。
 *
 * 存 px 而不是 vp：`px2vp` 是 UI 上下文的全局函数，Ability 里没有；
 * 页面里换算一次就够了（每帧一次乘法，可以忽略）。
 */

/** 列表/表单类页面的最大内容宽度（vp） */
export const CONTENT_MAX_W: number = 760;

/** 阅读菜单（bindSheet）的最大宽度（vp） */
export const SHEET_MAX_W: number = 620;

/** 进入「大屏」的分界（vp） */
export const WIDE_W: number = 600;

/**
 * 进入「超宽」的分界（vp）——页面左右内边距从 32 提到 40。
 *
 * 注意：**书架列数不再用这个断点**（改按 `SHELF_COVER_MAX` 算），
 * 861vp 的展开态 Pura X Max 正好落在这个分界下面，用断点会被判成「2 列」。
 */
export const XL_W: number = 900;

/**
 * 竖排封面网格里单张封面的**最大宽度**（vp）。
 *
 * 这个数就是**列数的基准**：一列至少要放得下一个封面，
 * 所以 `列数 = floor((可用宽 + 间隙) / (封面宽 + 间隙))`。
 *
 * 原来列数按 `SHELF_CARD_W = 220`（横排行卡的宽度）算，
 * 结果展开态 672vp 的可用宽只够排 2 列，每列 330vp，
 * 而封面封顶 200vp → 卡片里左右各空 65vp，看着还是「排版坏了」。
 * 改成按封面宽算：672vp 排 3 列，每列 216vp，封面 192vp 正好填满。
 */
export const SHELF_COVER_MAX: number = 200;

/**
 * 书架卡片之间的固定间隙（vp）。
 *
 * 用**固定 vp** 而不是百分比：列宽由可用宽直接算出来，
 * 百分比会在「最后一行不满」时把剩下的空间摊到整行上，列就错位了。
 */
export const SHELF_GAP: number = 12;

/** 封面宽高比（宽 / 高）。接近纸质书（76×104 ≈ 0.73） */
export const SHELF_COVER_RATIO: number = 0.73;

export class Layout {
  /** 大屏判定 */
  static isWide(vp: number): boolean {
    return vp >= WIDE_W;
  }

  /** 页面左右内边距：窄屏 20，宽屏 32，超宽 40 */
  static pagePad(vp: number): number {
    if (vp >= XL_W) {
      return 40;
    }
    if (vp >= WIDE_W) {
      return 32;
    }
    return 20;
  }

  /**
   * 书架列数：按**可用宽度**算（已扣掉左右内边距）。
   *
   * 公式：`floor((可用宽 + 间隙) / (封面宽 + 间隙))`——
   * 一列至少要放得下一个封面，否则就是「列数对、列宽不够」。
   *
   * 返回 1 时页面走**横排行卡**（封面在左、文字在右），
   * 返回 ≥2 时走**竖排封面网格**（封面在上、文字在下）。
   *
   * @param availW 可用宽度 vp
   */
  static shelfCols(availW: number): number {
    if (availW <= 0) {
      return 1;
    }
    return Math.max(1, Math.floor((availW + SHELF_GAP) / (SHELF_COVER_MAX + SHELF_GAP)));
  }

  /**
   * 书架卡片宽度（vp）。
   *
   * 用**绝对宽度**而不是百分比 + `SpaceBetween`：
   * 百分比方案在「最后一行不满」时，`SpaceBetween` 会把剩下的空间
   * 摊到那一行的项之间，导致最后一行和上面的行**列对不齐**。
   *
   * 宽度算成 vp 之后，每行 = `列数 × 卡宽 + (列数-1) × 间隙`，
   * 刚好等于可用宽，间隙由每张卡的右外边距显式给出。
   *
   * @param availW 可用宽度 vp（已扣掉左右内边距）
   */
  static shelfItemW(availW: number): number {
    const cols: number = Layout.shelfCols(availW);
    if (cols <= 1) {
      return Math.max(1, Math.floor(availW));
    }
    return Math.floor((availW - (cols - 1) * SHELF_GAP) / cols);
  }

  /**
   * 竖排网格里封面的宽度（vp）：随格宽连续变化，封顶 `SHELF_COVER_MAX`。
   *
   * @param cellW 格子宽度 vp（已扣掉卡片左右内边距）
   */
  static shelfCoverW(cellW: number): number {
    if (cellW <= 0) {
      return 76;
    }
    return Math.min(SHELF_COVER_MAX, Math.floor(cellW));
  }

  /** 竖排网格里封面的高度（vp）：按 `SHELF_COVER_RATIO` 从宽推高 */
  static shelfCoverH(cellW: number): number {
    return Math.round(Layout.shelfCoverW(cellW) / SHELF_COVER_RATIO);
  }

  /**
   * 阅读正文可用宽度：窗口宽 - 两侧边距。**不限宽**。
   *
   * 与 `ReaderPageView` 实际渲染的口径必须一致（内层 Column 撑满 padding 后的宽度），
   * 否则「分页测量」与「实际渲染」对不上，会裁字或留白。
   */
  static readBodyW(winW: number, padH: number): number {
    const avail: number = winW - padH * 2;
    if (avail <= 0) {
      return 280;
    }
    return avail;
  }
}
