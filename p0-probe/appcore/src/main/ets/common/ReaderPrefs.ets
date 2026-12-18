/**
 * 阅读排版参数：字号 / 行距 / 页边距 / 主题 / 语速。
 *
 * ## 为什么是「静态工具」而不是「可变的偏好对象」
 *
 * ArkUI 里 `@State` 只观测到对象引用本身，改 `prefs.fontVp` 这种内部字段
 * 不会触发重绘（除非套 `@Observed` + `@ObjectLink`，但那样页面之间
 * 会共享一个可变对象，布局页点一下会引发阅读页重排时序问题）。
 *
 * 所以：**页面仍然用独立的 `@State` 原始字段**，这个类只负责
 * 「值 → 排版尺寸」的换算和持久化。零观测风险。
 *
 * ## 为什么三项都按「数值」而不是「档位索引」
 *
 * 最早的实现是固定档位配索引：字号 5 档、行距 3 档、边距 3 档。
 * 问题：
 * - 相邻档位跨度不均匀（字号 17→20 跳 3，行距 1.75→2.0 一跳就是 14%）
 * - 用户想「再大一点点」做不到
 * - UI 只能放一排按钮，看不出当前到底多大
 *
 * 现在三项都直接存数值，UI 统一用 −/数字/+ 调节，**单位统一是 vp**：
 *
 * | 项 | 范围 | 步长 | 默认 |
 * |---|---|---|---|
 * | 字号 | 13 ~ 30 vp | 1 | 17 |
 * | 行距（行间空隙） | 2 ~ 30 vp | 2 | 14 |
 * | 段距（段间空隙） | 0 ~ 40 vp | 2 | 10 |
 * | 页边距 | 8 ~ 48 vp | 4 | 20 |
 *
 * 行距**不存倍数**：倍数和实际距离在同一个字号下才是线性的，换个字号就全变，
 * 而且和字号/边距的单位对不上。现在存的是"行与行之间留多少 vp"，
 * 渲染时 `lineHeight = 字号 + 行距`。
 *
 * 老版本存的是索引（`reader.sizeIdx` / `reader.lineIdx` / `reader.marginIdx`）
 * 或行高倍数（`reader.lineRatio`），读取时按当时字号折算一次，不丢用户设置。
 *
 * ## 为什么只做这三项，不做字距与首行缩进
 *
 * 分页靠 `measureTextSize` 实测高度，**测量参数必须和 Text 的渲染参数逐项一致**，
 * 否则会溢出裁字或留白。而：
 *
 * - 字距（`letterSpacing`）：中文 0.02em 只有 0.4vp，视觉收益接近 0，
 *   但一旦 Text 与 MeasureOptions 的单位口径不一致（fp vs vp），
 *   整页高度就会系统性偏移。收益/风险不划算，不做。
 * - 首行缩进（`textIndent`）：**源文本本身已带全角缩进**
 *   （书源正文里段落多以「　　」开头，见 `BookService.htmlToText` 的输出），
 *   再加 textIndent 会双重缩进。不做。
 */

import { Settings } from '../data/Settings';
import { TAP_MODE_CLASSIC, TAP_MODE_SIDES } from '../reader/BodyTap';

/** 字号范围（vp）。<13 读不动，>30 一行放不下几个字 */
export const FONT_MIN: number = 13;
export const FONT_MAX: number = 30;
export const FONT_DEF: number = 17;

/**
 * 行距 = **行与行之间的距离**（vp），不是行高。
 *
 * 实际渲染的 `lineHeight` = 字号 + 行距。这样三项的单位完全一致（都是 vp），
 * 用户调「行距 14」就是字与字之间留 14vp，符合直觉。
 *
 * 之前存的是「行高倍数」（1.2~2.6 倍），同一个字号下倍数和距离是非线性关系，
 * 而且和字号、边距的单位对不上，读起来很别扭。
 */
export const LINE_MIN: number = 2;
export const LINE_MAX: number = 30;
export const LINE_STEP: number = 2;
export const LINE_DEF: number = 14;

/** 页边距范围（vp，单侧） */
export const MARGIN_MIN: number = 8;
export const MARGIN_MAX: number = 48;
export const MARGIN_STEP: number = 4;
export const MARGIN_DEF: number = 20;

/**
 * 段距（vp）：**每个段落之间**的距离，独立于行距。
 *
 * 正文按 `\n` 切段（书源用 `</p>` → `\n\n`），渲染时每段是一个独立 `Text`，
 * 段与段之间留这么多空白；行距只作用于段内每一行。
 *
 * 为什么不做成「空行高度」：源文本本来就有空行语义，但不同书源空行有多有少，
 * 让用户直接控制段落间距更稳定；0 表示段落紧贴（仍会在段边界换行）。
 */
export const PARA_MIN: number = 0;
export const PARA_MAX: number = 40;
export const PARA_STEP: number = 2;
export const PARA_DEF: number = 10;

/** 旧版档位表。只用于把老库里的索引迁移成数值 */
const LEGACY_SIZES: number[] = [15, 17, 20, 23, 26];
const LEGACY_LINES: number[] = [1.5, 1.75, 2.0];
const LEGACY_MARGINS: number[] = [12, 20, 32];

/** 持久化键集中在这里，避免字符串散落 */
const K_FONT: string = 'reader.fontSize';
const K_LINE: string = 'reader.lineGap';
/** 旧键：行高倍数，读一次做迁移 */
const K_RATIO: string = 'reader.lineRatio';
const K_MARGIN: string = 'reader.marginVp';
const K_PARA: string = 'reader.paraGap';
const K_THEME: string = 'reader.themeIdx';
const K_SPEED: string = 'reader.speed';
/** 正文点击的分区模式：0=经典九宫格 1=左侧回翻 */
const K_TAP: string = 'reader.tapMode';
/** 旧键，只读一次做迁移 */
const K_LEGACY_SIZE: string = 'reader.sizeIdx';
const K_LEGACY_LINE: string = 'reader.lineIdx';
const K_LEGACY_MARGIN: string = 'reader.marginIdx';

/** 一次性读回的偏好快照。避免 boot 里 await 五次。 */
export class PrefsSnapshot {
  /** 正文字号（vp），13~30 */
  fontSize: number = FONT_DEF;
  /** 行距（vp）= 行与行之间的距离 */
  lineGap: number = LINE_DEF;
  /** 页边距（vp，单侧），8~48 */
  marginVp: number = MARGIN_DEF;
  /** 段距（vp）：段落之间 */
  paraGap: number = PARA_DEF;
  themeIdx: number = 0;
  speed: number = 1.0;
  /** 正文点击分区模式：0=经典九宫格 1=左侧回翻 */
  tapMode: number = 0;
}

export class ReaderPrefs {
  static clampInt(v: number, min: number, max: number, def: number): number {
    if (isNaN(v)) {
      return def;
    }
    let x: number = Math.round(v);
    if (x < min) {
      x = min;
    }
    if (x > max) {
      x = max;
    }
    return x;
  }

  /** 正文字号（vp） */
  static fontSize(fontVp: number): number {
    return ReaderPrefs.clampInt(fontVp, FONT_MIN, FONT_MAX, FONT_DEF);
  }

  /** 行距（vp）：行与行之间的距离 */
  static lineGap(vp: number): number {
    return ReaderPrefs.clampInt(vp, LINE_MIN, LINE_MAX, LINE_DEF);
  }

  /**
   * 把「行高倍数」换算成「行距」。
   *
   * 旧版存的是倍数，迁移时按当时的字号折算：行距 = 字号×倍数 − 字号。
   * 字号之后改了也不会再变（值已经落地），符合"设置一次就固定"的预期。
   */
  static ratioToGap(ratio: number, fontVp: number): number {
    const f: number = ReaderPrefs.fontSize(fontVp);
    return ReaderPrefs.lineGap(Math.round(f * ratio) - f);
  }

  /** 页边距（vp，单侧） */
  static marginVp(vp: number): number {
    return ReaderPrefs.clampInt(vp, MARGIN_MIN, MARGIN_MAX, MARGIN_DEF);
  }

  /** 段距（vp）：段落与段落之间 */
  static paraGap(vp: number): number {
    return ReaderPrefs.clampInt(vp, PARA_MIN, PARA_MAX, PARA_DEF);
  }

  /**
   * 实际行高（vp）= 字号 + 行距。
   *
   * `Text.lineHeight` 要的是**行盒高度**，而用户理解的「行距」是行间空隙，
   * 所以这里加一次字号。取整避免亚像素导致测量与渲染不一致。
   */
  static lineHeight(fontVp: number, gapVp: number): number {
    return ReaderPrefs.fontSize(fontVp) + ReaderPrefs.lineGap(gapVp);
  }

  /** 首页章节标题字号：比正文大一些，但不无限放大 */
  static titleFont(fontVp: number): number {
    return Math.round(Math.min(ReaderPrefs.fontSize(fontVp) * 1.3, FONT_MAX + 4));
  }


  /** 语速档位文案，1.0 显示为「1×」而不是「1 倍」 */
  static speedText(v: number): string {
    if (Math.abs(v - Math.round(v)) < 0.001) {
      return Math.round(v) + '×';
    }
    // 0.1 步长：1.1 / 1.5 这种一位小数就够，别显示 1.10
    return v.toFixed(1) + '×';
  }

  /** 读回全部偏好。任何一项读失败都退回默认值，不影响打开书。 */
  static async load(): Promise<PrefsSnapshot> {
    const s: PrefsSnapshot = new PrefsSnapshot();
    try {
      // 字号：新键优先；老库只有索引，映射一次
      const fontStr: string = await Settings.getStr(K_FONT, '');
      if (fontStr.length > 0) {
        s.fontSize = ReaderPrefs.fontSize(parseFloat(fontStr));
      } else {
        const legacy: number = await Settings.getInt(K_LEGACY_SIZE, -1);
        if (legacy >= 0 && legacy < LEGACY_SIZES.length) {
          s.fontSize = LEGACY_SIZES[legacy];
        }
      }

      // 行距：新键（vp）优先 → 旧键（行高倍数）折算 → 最老的档位索引折算
      const lineStr: string = await Settings.getStr(K_LINE, '');
      if (lineStr.length > 0) {
        s.lineGap = ReaderPrefs.lineGap(parseInt(lineStr, 10));
      } else {
        const ratioStr: string = await Settings.getStr(K_RATIO, '');
        if (ratioStr.length > 0) {
          s.lineGap = ReaderPrefs.ratioToGap(parseFloat(ratioStr), s.fontSize);
        } else {
          const legacy: number = await Settings.getInt(K_LEGACY_LINE, -1);
          if (legacy >= 0 && legacy < LEGACY_LINES.length) {
            s.lineGap = ReaderPrefs.ratioToGap(LEGACY_LINES[legacy], s.fontSize);
          }
        }
      }

      // 页边距
      const marginStr: string = await Settings.getStr(K_MARGIN, '');
      if (marginStr.length > 0) {
        s.marginVp = ReaderPrefs.marginVp(parseInt(marginStr, 10));
      } else {
        const legacy: number = await Settings.getInt(K_LEGACY_MARGIN, -1);
        if (legacy >= 0 && legacy < LEGACY_MARGINS.length) {
          s.marginVp = LEGACY_MARGINS[legacy];
        }
      }

      // 段距：老库没有这个键，直接用默认值
      const paraStr: string = await Settings.getStr(K_PARA, '');
      if (paraStr.length > 0) {
        s.paraGap = ReaderPrefs.paraGap(parseInt(paraStr, 10));
      }

      const theme: number = await Settings.getInt(K_THEME, 0);
      const speedStr: string = await Settings.getStr(K_SPEED, '1');
      const speed: number = parseFloat(speedStr);
      // 主题数量由 ReaderTheme 定义，这里只做保守上界检查
      s.themeIdx = (isNaN(theme) || theme < 0 || theme > 3) ? 0 : Math.floor(theme);
      s.speed = (isNaN(speed) || speed < 0.5 || speed > 2.0) ? 1.0 : speed;
      const tap: number = await Settings.getInt(K_TAP, 0);
      s.tapMode = (tap === TAP_MODE_SIDES) ? TAP_MODE_SIDES : TAP_MODE_CLASSIC;
    } catch (e) {
      // 走默认值
    }
    return s;
  }

  static async saveFont(fontVp: number): Promise<void> {
    await Settings.set(K_FONT, String(ReaderPrefs.fontSize(fontVp)));
  }

  static async saveLine(gapVp: number): Promise<void> {
    await Settings.set(K_LINE, String(ReaderPrefs.lineGap(gapVp)));
  }

  static async saveMargin(vp: number): Promise<void> {
    await Settings.set(K_MARGIN, String(ReaderPrefs.marginVp(vp)));
  }

  static async savePara(vp: number): Promise<void> {
    await Settings.set(K_PARA, String(ReaderPrefs.paraGap(vp)));
  }

  static async saveTheme(i: number): Promise<void> {
    await Settings.set(K_THEME, String(i));
  }

  static async saveSpeed(v: number): Promise<void> {
    await Settings.set(K_SPEED, String(v));
  }

  /** 保存正文点击分区模式（0=经典九宫格 1=左侧回翻） */
  static async saveTapMode(mode: number): Promise<void> {
    await Settings.set(K_TAP, String(mode));
  }
}
