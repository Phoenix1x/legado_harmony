/**
 * 单页正文视图（阅读页 Swiper 里的一格）。
 *
 * ## 为什么要独立成组件
 *
 * 一页正文 = 若干段 = 若干 `Text`，其中有一段可能带朗读高亮。
 * 把它从阅读页搬出来有两个好处：
 * - 阅读页文件瘦一大截（这段占了阅读页近 1/5 的篇幅）；
 * - 高亮的判定规则（夹取区间、按页号归属）收敛到一处，不用在页面里翻。
 *
 * ## 高亮必须按页号归属
 *
 * Swiper 会同时渲染相邻页。若只判断「高亮区间是否落在这段里」，
 * 旧页的偏移会套到新页的文本上——实测过一次同时亮起三段完全无关的文字。
 * 所以只有 `hlPage === curPage` 才画高亮（`PageBlocks.inHighlight`）。
 *
 * ## 渲染方式必须和分页测量严格一致
 *
 * 切段 → 丢空段 → 段间加 `paraGap`。
 * `Paginator` 的测量用的就是同一套规则，两者对不上就会裁字或留白。
 */

import { PageBlock, PageBlocks } from '../reader/PageBlocks';
import { ReaderTheme } from '../common/ReaderTheme';
import { PAD_TOP, PAD_BOTTOM, TITLE_GAP } from '../reader/ReaderConst';

@Component
export struct ReaderPageView {
  // ---- 本页内容 ----
  /** 本页正文 */
  @Prop pg: string = '';
  /** 本页顶部标题（本章首页是本章标题，尾槽是下一章标题）；空串则不画 */
  @Prop title: string = '';
  /**
   * 本页的**章内页号**。
   *
   * 高亮归属判定用：只有 `hlPage === curPage` 才画高亮。
   * 头/尾槽传 -1 或页数（越界值），天然不会命中高亮。
   */
  @Prop curPage: number = -1;

  // ---- 排版参数 ----
  @Prop fontSize: number = 17;
  @Prop titleFont: number = 20;
  @Prop lineHeight: number = 30;
  @Prop fgColor: string = '#000000';
  @Prop paraGap: number = 10;
  @Prop themeIdx: number = 0;
  /** 左右内边距（vp，单侧） */
  @Prop padH: number = 20;

  // ---- 朗读高亮 ----
  @Prop speaking: boolean = false;
  /** 高亮区间所属的页号（-1 = 无效） */
  @Prop hlPage: number = -1;
  /** 高亮区间 [hlStart, hlEnd) */
  @Prop hlStart: number = -1;
  @Prop hlEnd: number = -1;

  /** 正文点击（九宫格翻页）。坐标给父组件算，它知道页面尺寸 */
  onTap: (e: ClickEvent) => void = (_e: ClickEvent): void => {};

  /** 把一页正文切成段落块（丢掉空段），带整页偏移供高亮使用 */
  private blocks(): PageBlock[] {
    return PageBlocks.build(this.pg);
  }

  /** 这一段是否落在朗读高亮区间内 */
  private hlIn(b: PageBlock): boolean {
    return PageBlocks.inHighlight(this.speaking, this.hlPage, this.curPage,
      this.hlStart, this.hlEnd, b, this.pg.length);
  }

  /** 高亮区间在本段内的起点（段内坐标） */
  private hlLocalS(b: PageBlock): number {
    return PageBlocks.localRange(this.hlStart, this.hlEnd, b, this.pg.length).s;
  }

  /** 高亮区间在本段内的终点（段内坐标） */
  private hlLocalE(b: PageBlock): number {
    return PageBlocks.localRange(this.hlStart, this.hlEnd, b, this.pg.length).e;
  }

  build() {
    Column() {
      // 内层宽度 = 撑满外层 padding 后的宽度，和 measure 用的 bodyW 口径一致，
      // 所以「分页测量」与「实际渲染」不会错位。
      // **不限宽**：展开态正文铺满窗口（2026-10-22 改）。
      Column() {
        if (this.title.length > 0) {
          Text(this.title)
            .fontSize(this.titleFont)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.fgColor)
            .width('100%')
            .margin({ bottom: TITLE_GAP })
        }
        // 按段渲染：整页一个 Text 没法做「段距」，只能用段间的 margin-bottom。
        // 渲染方式必须和 measureH 完全一致（切段 → 丢空段 → 段间加 paraGap），
        // 否则分页高度和实际渲染对不上，会裁字或留白。
        ForEach(this.blocks(), (b: PageBlock, bi: number) => {
          if (this.hlIn(b)) {
            // 朗读中：段内再拆三段，中间那段加底色。
            //
            // 三个细节：
            // 1. **只改底色不改字色**——夜间主题下改字色会跳对比度。
            // 2. 区间已用 `hlLocalS/E` 夹到本段，绝不会越界串到别的段落。
            // 3. 三个 Span 都参与同一个 Text 的排版，换行结果和纯文本完全一致，
            //    所以高亮框不会把行挤歪。
            Text() {
              Span(b.text.substring(0, this.hlLocalS(b)))
              Span(b.text.substring(this.hlLocalS(b), this.hlLocalE(b)))
                .textBackgroundStyle({
                  color: ReaderTheme.highlight(this.themeIdx),
                  radius: 3
                })
              Span(b.text.substring(this.hlLocalE(b)))
            }
            .fontSize(this.fontSize)
            .lineHeight(this.lineHeight)
            .fontColor(this.fgColor)
            .width('100%')
            .margin({ bottom: this.paraGap })
          } else {
            Text(b.text)
              .fontSize(this.fontSize)
              .lineHeight(this.lineHeight)
              .fontColor(this.fgColor)
              .width('100%')
              .margin({ bottom: this.paraGap })
          }
        }, (b: PageBlock, bi: number) => this.curPage + '_' + bi + '_' + b.start + '_' + b.text.length)
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
    .padding({
      left: this.padH,
      right: this.padH,
      top: PAD_TOP,
      bottom: PAD_BOTTOM
    })
    // 居中：限宽后多出来的宽度均匀分到左右，正文列在屏幕正中
    .alignItems(HorizontalAlign.Center)
    // 兜底：测量总有极小偏差，宁可裁掉尾部也不让它盖到别的元素上
    .clip(true)
    .onClick((e: ClickEvent) => { this.onTap(e); })
  }
}
