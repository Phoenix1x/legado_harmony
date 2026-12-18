/**
 * 窗口槽位的提示页。
 *
 * ## 为什么槽位要放提示页，而不是「本章边界页副本」
 *
 * 旧设计（固定三段那版）拿本章的边界页副本占位，用户滑过去会看到
 * **同一页又出现一遍**，比橡皮筋回弹还让人困惑。
 * 这里改成一句说明：正在加载 / 已经是最后一章。
 *
 * ## 为什么槽位恒在
 *
 * 槽位恒在 → 窗口长度恒为「本章页数 + 2」→ Swiper 的下标恒为 `pageIndex + 1`，
 * 邻章正文后到时只换槽内文本，**结构不动、下标不平移**。
 * 详见 `reader/ReaderWindow.ets`。
 */

import { ReaderTheme } from '../common/ReaderTheme';

@Component
export struct ReaderPlaceholder {
  /** 提示文案 */
  @Prop hint: string = '';
  @Prop themeIdx: number = 0;

  build() {
    Column() {
      Text(this.hint)
        .fontSize(14)
        .fontColor(ReaderTheme.sub(this.themeIdx))
        .textAlign(TextAlign.Center)
        .lineHeight(22)
        .width('100%')
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .padding({ left: 48, right: 48 })
  }
}
