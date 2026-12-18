/**
 * 阅读页底部小字的位置计算（纯函数）。
 *
 * ## 为什么不能用「已加载的当前章」来算
 *
 * 页脚要显示**屏幕上那一页**属于哪一章。但跨章时序是：
 *
 * ```
 * onAnimationStart  → 动画开始，屏幕已经在往下一章滑
 * onChange          → 动画结束才回调（官方口径）
 * onAnimationEnd    → 这时才真正换章（curIndex 才变）
 * ```
 *
 * 所以从「开始滑」到「换章完成」这整段时间里，`curIndex` 还是**上一章**——
 * 页脚会一直写着上一章的章名，而屏幕上已经是下一章的第一页了。
 *
 * 解法：用 `onAnimationStart` 给的 **targetIndex**（Swiper 的目标下标）
 * 反推「屏幕上该显示哪一章哪一页」，动画一开始就把页脚换掉。
 *
 * ## 下标怎么换算
 *
 * 窗口恒为 `[头槽] + 本章页[0..N-1] + [尾槽]`（见 `reader/ReaderWindow.ets`），
 * 所以绝对下标减 1（头槽的偏移）就是章内页号：
 *
 * | targetIndex | 屏幕上是 | 页脚该显示 |
 * |---|---|---|
 * | 0 | 头槽 = 上一章的最后一页 | 上一章 · 末页（页数未知） |
 * | 1..N | 本章第 k 页 | 本章 · k/N |
 * | N+1 | 尾槽 = 下一章的第一页 | 下一章 · 首页（页数未知） |
 */

import { Chapter } from '../data/Models';

/** 底部小字要显示的位置 */
export class FootPos {
  /** 章号（0 基）。-1 = 未知 */
  chapter: number = -1;
  /** 章内页号（1 基）。0 = 末页（页数未知，只能说「末页」） */
  page: number = 0;
  /** 该章总页数。0 = 未知 */
  count: number = 0;
}

export class ReaderFoot {
  /**
   * 按 Swiper 的目标下标算页脚位置。
   *
   * @param target 绝对下标。传 -1 = 跟随当前页（换章完成后用这个）
   * @param curIndex 当前已加载的章号
   * @param pageIndex 当前页号（章内，0 基）。target = -1 时用它算绝对下标
   * @param pagesLen 本章页数
   */
  static pos(target: number, curIndex: number, pageIndex: number, pagesLen: number): FootPos {
    const out: FootPos = new FootPos();
    const base: number = 1;              // 头槽恒在 → 本章第 1 页的绝对下标是 1
    const abs: number = target >= 0 ? target : (pageIndex + base);
    const k: number = abs - base;        // 章内页号（-1 = 头槽，>= pagesLen = 尾槽）

    if (k < 0) {
      // 头槽：上一章的最后一页。上一章的页数还没加载，只能说「末页」
      out.chapter = curIndex - 1;
      out.page = 0;
      out.count = 0;
      return out;
    }
    if (k >= pagesLen) {
      // 尾槽：下一章的第一页。下一章的页数还没加载，只能说「首页」
      out.chapter = curIndex + 1;
      out.page = 1;
      out.count = 0;
      return out;
    }
    out.chapter = curIndex;
    out.page = k + 1;
    out.count = pagesLen;
    return out;
  }

  /**
   * 页码文字。
   *
   * 已知总页数 → 「3/9」；只知道是首页/末页 → 「首页」/「末页」。
   */
  static pageText(pos: FootPos): string {
    if (pos.count > 0) {
      return pos.page + '/' + pos.count;
    }
    return pos.page === 1 ? '首页' : '末页';
  }

  /**
   * 页脚整行文字：「章名  ·  k/N」。
   *
   * 放在这里而不是页面里：这是**纯计算**（页面只该留 @State + 接线），
   * 而且页面文件已经顶到 800 行上限。
   *
   * @param chapters 章名数组，用来查目标章的名字
   * @param fallback 目标章号越界时的兜底文案（通常是当前章名）
   */
  static line(target: number, curIndex: number, pageIndex: number, pagesLen: number,
    chapters: Chapter[], fallback: string): string {
    const pos: FootPos = ReaderFoot.pos(target, curIndex, pageIndex, pagesLen);
    let name: string = fallback;
    if (pos.chapter >= 0 && pos.chapter < chapters.length) {
      name = chapters[pos.chapter].name;
    }
    const pt: string = ReaderFoot.pageText(pos);
    return name.length > 0 ? (name + '  ·  ' + pt) : pt;
  }
}
