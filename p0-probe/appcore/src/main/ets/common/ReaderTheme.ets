/**
 * 阅读器与全 App 的设计 token。
 *
 * ## 为什么单独抽一个文件
 *
 * 改造前颜色是散落在各页面里写死的：`#4A90D9`（蓝）、`#F5F5F5`（灰）、
 * `#0B3D91`/`#FFE58F`（高亮）。三个问题：
 * - 蓝色和「纸感阅读」完全不搭，夜间主题下刺眼
 * - 改一处颜色要翻四个文件
 * - 主题切换后各处颜色不协调（正文换暖色了，按钮还是蓝的）
 *
 * ## 设计原则
 *
 * 阅读器的第一性原理是**正文占绝对视觉权重**。所以：
 * - 强调色只用在三处：当前项、进度、可点文字。其余一律细线（hairline）
 * - 不用纯黑纯白（#000/#FFF），用带一点点色相的近黑近白，长时间看不刺眼
 * - 四套主题共用同一套 token 名字，切主题只换表，不改布局代码
 *
 * ## 硬约束
 *
 * 这些方法**必须是普通静态方法，不能写成 getter**。
 * 本项目有过实测事故：ArkUI 的 `@State` 变化时 getter 不重新求值，
 * 返回 `undefined` 导致下游算出 `NaN`（见 AGENTS.md §1.5）。
 * 静态方法每次调用都真实执行，不会踩这个坑。
 */

/** 阅读主题数量。所有数组长度必须等于它。 */
const THEME_COUNT: number = 4;

/**
 * 四套阅读主题。
 * 索引含义固定：0=纸白 1=暖褐 2=深空 3=竹青。
 * 主题索引会持久化到 settings 表，**不要调整顺序**。
 */
export class ReaderTheme {
  static readonly COUNT: number = THEME_COUNT;
  static readonly NAMES: string[] = ['纸白', '暖褐', '深空', '竹青'];
  /** 色卡圆点用的代表色，选中态展示 */
  static readonly SWATCH: string[] = ['#FBFAF7', '#F2E8D5', '#121212', '#E9EFE4'];

  /** 页面/正文区背景 */
  private static readonly BG: string[] = ['#FBFAF7', '#F2E8D5', '#121212', '#E9EFE4'];
  /** 正文与主标题颜色 */
  private static readonly BODY: string[] = ['#2C2C2E', '#4A3B2A', '#B8B8B8', '#28331F'];
  /**
   * 次要信息：页码、作者、时间。
   * 浅色三套做了对比度加深（visual-ux-report V2）：原值对各自背景约 2.7:1，
   * 低于次要文字可读底线，2026-10-23 提到 ≈3.4:1。深空是深底浅字，本就够，不动。
   */
  private static readonly SUB: string[] = ['#86868A', '#8A7A62', '#7C7C80', '#66755A'];
  /** 可点文字与选中态 */
  private static readonly ACCENT: string[] = ['#A67C52', '#8C6239', '#C9A227', '#5C7A4A'];
  /** 极淡分割线。阅读页几乎不用，只在浮条上出现 */
  private static readonly HAIRLINE: string[] = ['#EAE7E0', '#DED0B8', '#262626', '#D6DFCC'];
  /** 弹窗/浮条底色 */
  private static readonly SHEET: string[] = ['#F5F3EF', '#EBE0CA', '#1C1C1E', '#DFE6D8'];
  /** 朗读高亮底色。夜间用低对比暖色，不刺眼 */
  private static readonly HIGHLIGHT: string[] = ['#F7E7B9', '#EBD6A8', '#3A3122', '#CFE0BC'];
  /** 主题色块上的文字色 */
  private static readonly ON_ACCENT: string[] = ['#FFFFFF', '#FFFFFF', '#121212', '#FFFFFF'];
  /** 弹窗里的分组卡片底 */
  private static readonly CARD: string[] = ['#FFFFFF', '#F8F1E3', '#1E1E20', '#F1F5EC'];

  private static idx(i: number): number {
    if (i < 0 || i >= THEME_COUNT) {
      return 0;
    }
    return i;
  }

  static bg(i: number): string {
    return ReaderTheme.BG[ReaderTheme.idx(i)];
  }

  static body(i: number): string {
    return ReaderTheme.BODY[ReaderTheme.idx(i)];
  }

  static sub(i: number): string {
    return ReaderTheme.SUB[ReaderTheme.idx(i)];
  }

  static accent(i: number): string {
    return ReaderTheme.ACCENT[ReaderTheme.idx(i)];
  }

  static hairline(i: number): string {
    return ReaderTheme.HAIRLINE[ReaderTheme.idx(i)];
  }

  static sheetBg(i: number): string {
    return ReaderTheme.SHEET[ReaderTheme.idx(i)];
  }

  static highlight(i: number): string {
    return ReaderTheme.HIGHLIGHT[ReaderTheme.idx(i)];
  }

  static onAccent(i: number): string {
    return ReaderTheme.ON_ACCENT[ReaderTheme.idx(i)];
  }

  static cardBg(i: number): string {
    return ReaderTheme.CARD[ReaderTheme.idx(i)];
  }

  /** 夜间主题要额外降低次要素材的亮度，判断浮层使用 */
  static isDark(i: number): boolean {
    return ReaderTheme.idx(i) === 2;
  }

  /**
   * 页面底色的**全透明版本**（同样的色相，alpha=0）。
   *
   * 顶栏要盖在正文上，如果边缘是硬切的一条线，被压住的半行字看起来像渲染错。
   * 用「底色 → 同色透明」的渐变做一条渐隐带，视觉上就变成「文字淡出」。
   *
   * 返回值形如 `#00F2E8D5`（ARGB，前两位是 alpha）。
   * 前提：BG 里存的是 `#RRGGBB` 六位色。改成 8 位要同步改这里。
   */
  static bgFade(i: number): string {
    const c: string = ReaderTheme.BG[ReaderTheme.idx(i)];
    if (c.length !== 7) {
      return c;
    }
    return '#00' + c.substring(1);
  }
}

/**
 * 全 App 的界面 token（书架 / 搜索 / 详情 / 目录）。
 *
 * 与阅读主题错开：阅读页会跟着主题变，而这几个页面固定用一套中性暖白。
 * 否则用户在夜间主题下进书架会被一片纯白闪到。
 *
 * ## 深浅双值（2026-10-23，visual-ux-plan 批次 3）
 *
 * 用户拍板「深空主题就是全局深色模式」，所以深色值**直接复用深空主题的配色**，
 * 不另造一套深色 token——书架和阅读页的深色同源，视觉不会打架。
 *
 * 为什么用 `static get` 而不是方法：
 * 全 App 有 200+ 处 `AppTheme.BG` 的引用，改成 `AppTheme.bg()` 是一次纯噪音的大改。
 * getter 调用点不变，只把字段换成访问器。
 *
 * ⚠️ 但 getter 不会自己触发重绘（AGENTS §1.5）。每个 `@Entry` 页面都订阅了
 * `darkSignal`，深浅色切换时用它把状态写回 `@State`，页面再整棵重建，getter 随之重算。
 */
export class AppTheme {
  /** 当前是否深色。由 ThemeSync 写入，页面不要直接改 */
  private static dark: boolean = false;

  static setDark(d: boolean): void {
    AppTheme.dark = d;
  }

  static isDark(): boolean {
    return AppTheme.dark;
  }

  /** 页面底 */
  static get BG(): string {
    return AppTheme.dark ? '#121212' : '#F7F6F3';
  }

  /** 卡片底 */
  static get CARD(): string {
    return AppTheme.dark ? '#1E1E20' : '#FFFFFF';
  }

  /** 主文字 */
  static get TEXT(): string {
    return AppTheme.dark ? '#B8B8B8' : '#1C1C1E';
  }

  /** 次要文字 */
  static get SUB(): string {
    return AppTheme.dark ? '#8E8E93' : '#8A8A8E';
  }

  /**
   * 三级文字（时间、字数）。
   * 原值 #B0B0B4 对 BG 仅 ≈2.2:1（visual-ux-report V2），加深到 ≈3.2:1。
   */
  static get FAINT(): string {
    return AppTheme.dark ? '#6E6E73' : '#8F8F93';
  }

  /** 强调色：可点文字、当前项、进度条 */
  static get ACCENT(): string {
    return AppTheme.dark ? '#C9A227' : '#8B6239';
  }

  /** 强调色的淡底，用于胶囊/标签 */
  static get ACCENT_SOFT(): string {
    return AppTheme.dark ? '#2C2618' : '#F0E6D9';
  }

  /** 分割线 */
  static get LINE(): string {
    return AppTheme.dark ? '#333338' : '#E8E5DF';
  }

  /** 主按钮底（近黑，不用纯黑） */
  static get BTN_BG(): string {
    return AppTheme.dark ? '#E6E4DF' : '#2C2C2E';
  }

  static get BTN_FG(): string {
    return AppTheme.dark ? '#1C1C1E' : '#FFFFFF';
  }

  /** 危险操作 */
  static get DANGER(): string {
    return AppTheme.dark ? '#D06055' : '#B23A2E';
  }

  static get DANGER_SOFT(): string {
    return AppTheme.dark ? '#3A2422' : '#F7E4E1';
  }

  /** 成功状态（体检通过、操作成功）。与暖褐色系协调的绿，原硬编码 #2E7D32 收编 */
  static get SUCCESS(): string {
    return AppTheme.dark ? '#5FA97A' : '#3E7A4E';
  }

  /** 警示状态（体检存疑）。与暖褐色系协调的橙，原硬编码 #EF6C00 收编 */
  static get WARN(): string {
    return AppTheme.dark ? '#D08A3E' : '#B26A1E';
  }

  /** 卡片圆角 */
  static readonly R_CARD: number = 12;
  /** 胶囊按钮圆角 */
  static readonly R_PILL: number = 999;
  /** 页面左右边距 */
  static readonly PAD_PAGE: number = 20;
  /** 卡片间距 */
  static readonly GAP: number = 12;
}
