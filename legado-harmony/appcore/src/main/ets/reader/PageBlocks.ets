/**
 * 单页正文的「段落块」切分与朗读高亮区间计算（纯算法）。
 *
 * ## 为什么整页一个 Text 不行
 *
 * 段距要靠段与段之间的 margin 实现，整页塞进一个 Text 就没有段的概念。
 * 所以渲染时按段拆开，每段一个 Text。
 *
 * ## 渲染方式必须和分页测量严格一致
 *
 * 切段 → 丢空段 → 段间加 paraGap。
 * `Paginator.measureH` 用的就是同一套规则，两者对不上就会裁字或留白。
 */

/** 页内一个段落块 */
export class PageBlock {
  text: string = '';
  /** 在整页字符串里的起始偏移（高亮定位用） */
  start: number = 0;
  end: number = 0;
}

/** 高亮区间在某一段内的局部坐标 */
export class LocalRange {
  s: number = 0;
  e: number = 0;
}

export class PageBlocks {
  /** 把一页正文切成段落块（丢掉空段），带整页偏移供高亮使用 */
  static build(pg: string): PageBlock[] {
    const out: PageBlock[] = [];
    const n: number = pg.length;
    let i: number = 0;
    while (i < n) {
      let j: number = pg.indexOf('\n', i);
      if (j < 0) {
        j = n;
      }
      if (j > i) {
        const b: PageBlock = new PageBlock();
        b.text = pg.substring(i, j);
        b.start = i;
        b.end = j;
        out.push(b);
      }
      i = j + 1;
    }
    return out;
  }

  /**
   * 高亮区间的安全取值。
   *
   * 一定要夹取：页码一变、块数组一换，旧的 `hlStart/hlEnd` 可能已经超出新页长度，
   * `substring` 虽然不崩，但会高亮出一段**和字幕无关的文字**——
   * 这正是「对不齐」的另一个来源。
   */
  static clampStart(hlStart: number, pgLen: number): number {
    return Math.max(0, Math.min(hlStart, pgLen));
  }

  static clampEnd(hlStart: number, hlEnd: number, pgLen: number): number {
    const s: number = PageBlocks.clampStart(hlStart, pgLen);
    return Math.max(s, Math.min(hlEnd, pgLen));
  }

  /**
   * 高亮区间在本段内的局部坐标。
   *
   * 先把区间夹到整页长度内，再夹到本段——
   * 返回的区间绝不会越界串到别的段落。
   */
  static localRange(hlStart: number, hlEnd: number, b: PageBlock, pgLen: number): LocalRange {
    const r: LocalRange = new LocalRange();
    const s: number = PageBlocks.clampStart(hlStart, pgLen);
    const e: number = PageBlocks.clampEnd(hlStart, hlEnd, pgLen);
    r.s = Math.max(s, b.start) - b.start;
    r.e = Math.min(e, b.end) - b.start;
    return r;
  }

  /**
   * 这一段是否落在朗读高亮区间内。
   *
   * @param speaking 是否正在朗读
   * @param hlPage    高亮区间所属的页号（-1 = 无效）
   * @param curPage   当前渲染的页号
   */
  static inHighlight(speaking: boolean, hlPage: number, curPage: number,
    hlStart: number, hlEnd: number, b: PageBlock, pgLen: number): boolean {
    if (!speaking || hlPage < 0 || hlPage !== curPage) {
      return false;
    }
    const s: number = PageBlocks.clampStart(hlStart, pgLen);
    const e: number = PageBlocks.clampEnd(hlStart, hlEnd, pgLen);
    return e > s && e > b.start && s < b.end;
  }
}
