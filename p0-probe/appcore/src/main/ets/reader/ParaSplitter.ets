/**
 * 朗读段落切分（纯算法）。
 *
 * ## 为什么以段落为单位
 *
 * - **边界是确定的**：正文里的 `\n` 就是段落边界，不需要判断标点、不会猜错。
 * - **高亮粒度合适**：一段正好是「一眼能看完的一块」，比整页细、比逐句粗。
 * - **朗读停顿自然**：一段一停，和真人念书的换气位置一致。
 *
 * ## 一个例外：超长无换行的页
 *
 * 有些书源整章只有一两个换行（`htmlToText` 也只按段落切）。
 * 一段超过 `MAX_PARA` 字时，硬切到最近的句号/逗号处，
 * 否则中途停止的粒度太粗（要等十几秒才响应）。
 *
 * 首尾空白一律裁掉：`\n` 送进引擎会被当成停顿；高亮框包住换行时
 * 右端会多出一截空白，看着就像"没对齐"。
 */

/** 一段朗读单元的字符区间 [start, end) */
export class ParaRange {
  start: number = 0;
  end: number = 0;
}

/** 单段最大字数。超过就按句读硬切。 */
export const MAX_PARA: number = 220;

export class ParaSplitter {
  /**
   * 把一页正文切成朗读段落。
   *
   * @param text 整页文本
   * @return 段落区间列表（按阅读顺序）
   */
  static split(text: string): ParaRange[] {
    const out: ParaRange[] = [];
    if (text.length === 0) {
      return out;
    }
    let lineStart: number = 0;
    let i: number = 0;
    while (i <= text.length) {
      const atEnd: boolean = i === text.length;
      const isBreak: boolean = !atEnd && text.charAt(i) === '\n';
      if (isBreak || atEnd) {
        if (i - lineStart <= MAX_PARA) {
          ParaSplitter.pushPara(text, lineStart, i, out);
        } else {
          // 超长行：退到最近的句读处切开
          ParaSplitter.splitLong(text, lineStart, i, out);
        }
        lineStart = i + 1;
      }
      i++;
    }
    return out;
  }

  /** 超长行按标点硬切，保证每段不超过 MAX_PARA 附近 */
  private static splitLong(text: string, s: number, e: number, out: ParaRange[]): void {
    let a: number = s;
    while (e - a > MAX_PARA) {
      // 从 a+MAX 往前找最近的句读
      let cut: number = -1;
      for (let k = a + MAX_PARA; k > a + 40; k--) {
        const ch: string = text.charAt(k - 1);
        if (ch === '。' || ch === '！' || ch === '？' || ch === '；' || ch === '，' || ch === '、') {
          cut = k;
          break;
        }
      }
      if (cut < 0) {
        cut = a + MAX_PARA;
      }
      ParaSplitter.pushPara(text, a, cut, out);
      a = cut;
    }
    ParaSplitter.pushPara(text, a, e, out);
  }

  /** 收一段，裁掉首尾空白；空行直接丢弃 */
  private static pushPara(text: string, s: number, e: number, out: ParaRange[]): void {
    let a: number = s;
    let b: number = e;
    while (a < b && ParaSplitter.isSpaceChar(text.charAt(a))) {
      a++;
    }
    while (b > a && ParaSplitter.isSpaceChar(text.charAt(b - 1))) {
      b--;
    }
    if (b - a <= 0) {
      return;
    }
    const r: ParaRange = new ParaRange();
    r.start = a;
    r.end = b;
    out.push(r);
  }

  /** 空白字符判定。注意全角空格也要算——书源正文里常见 */
  static isSpaceChar(ch: string): boolean {
    return ch === ' ' || ch === '\t' || ch === '\n' || ch === '\r' || ch === '　';
  }
}
