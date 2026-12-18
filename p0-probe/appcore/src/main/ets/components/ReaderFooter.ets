/**
 * 阅读页底部的小字：当前章的章名 + 当前页 / 本章页数。
 *
 * ## 为什么放正文区外面，而不是浮在正文上
 *
 * 正文区的高度是**实测**出来的（`Swiper.onAreaChange`）。
 * 浮在正文上的东西会盖住最后一行字；放进布局流又会改变正文区高度 →
 * 触发重排 → 页码跳变（AGENTS.md §5 记过这个坑）。
 *
 * 所以它是**布局流里的固定高度**一行：在 Swiper 下面，
 * 正文区高度 = 屏幕 - 底部这一行，实测值自然把它算进去。
 * 高度写死 22vp 且 `maxLines(1)`，章名再长也不会换行 → 高度不会变 → 不会重排。
 *
 * ## 章名为什么不在这里重复「第 N 章」前缀
 *
 * 书源给的章名本身通常就带「第6章 …」，直接显示原样，
 * 不再自己拼一个「第 N 章」前缀（会变成「第6章 第6章 …」）。
 */

import { ReaderTheme } from '../common/ReaderTheme';

@Component
export struct ReaderFooter {
  /**
   * 页脚整行文字：「章名  ·  k/N」。
   *
   * 由页面算好传进来（`ReaderFoot.line`）：正常是「第6章 名称 · 3/9」，
   * 跨章滑动途中邻章还没加载，只能显示「首页」/「末页」。
   */
  @Prop text: string = '';
  @Prop themeIdx: number = 0;

  build() {
    Text(this.text)
      .fontSize(11)
      .fontColor(ReaderTheme.sub(this.themeIdx))
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .width('100%')
      .textAlign(TextAlign.Center)
      // 固定高度：章名再长也不换行，正文区高度不会变
      .height(22)
  }
}
