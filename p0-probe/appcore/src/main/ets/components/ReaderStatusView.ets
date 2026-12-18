/**
 * 阅读页的「还没正文」两态：加载中 / 加载失败。
 *
 * ## 为什么单独成组件
 *
 * 这两态原来内联在 `Reader.ets` 的 build() 里。它们和正文无关，却让
 * 页面文件越堆越长（AGENTS.md §3 规定 800 行上限）；抽出来之后
 * `Reader` 只留「状态 + 接线 + Swiper」，这里只管两态的展示与出口。
 *
 * ## 两个入口不能少
 *
 * - **加载中**整块可点：正文还没渲染，没有翻页目标，用户点屏幕中间
 *   想呼出菜单是合理预期（原来是死区，点不动）。
 * - **失败页**给「跳到下一章 / 重试 / 跳过缓存重抓」三个动作，
 *   再单独给一个「打开菜单」文字入口（目录/换源都在菜单里）。
 *   失败不能把用户卡死在一张错误页上。
 */

import { ReaderTheme } from '../common/ReaderTheme';
import { EmptyState } from './EmptyState';

@Component
export struct ReaderStatusView {
  /** true = 加载中；false = 错误态（errMsg 非空） */
  @Prop loading: boolean = true;
  @Prop loadingText: string = '';
  @Prop errMsg: string = '';
  @Prop themeIdx: number = 0;

  /** 打开阅读菜单 */
  onMenu: () => void = (): void => {};
  /** 错误页主按钮：跳到下一章 */
  onSkip: () => void = (): void => {};
  /** 错误页次按钮：重试（会清掉本次会话的坏记录） */
  onRetry: () => void = (): void => {};
  /** 错误页第三按钮：跳过缓存重抓 */
  onRefresh: () => void = (): void => {};

  build() {
    if (this.loading) {
      Column({ space: 10 }) {
        Text(this.loadingText)
          .fontSize(13)
          .fontColor(ReaderTheme.sub(this.themeIdx))
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
      // 加载中没有翻页目标：整块占位区都可点开菜单
      .onClick(() => { this.onMenu(); })
    } else {
      Column() {
        EmptyState({
          title: '打不开这一章',
          desc: this.errMsg,
          actionLabel: '跳到下一章',
          secondLabel: '重试',
          thirdLabel: '跳过缓存重抓',
          isError: true,
          onAction: (): void => { this.onSkip(); },
          onSecond: (): void => { this.onRetry(); },
          onThird: (): void => { this.onRefresh(); }
        })
        // 错误页也要能进目录/换源。用 Text 自己的 onClick，
        // 不挂外层 Column——那会和 EmptyState 的按钮冒泡冲突。
        Text('打开菜单')
          .fontSize(13)
          .fontColor(ReaderTheme.sub(this.themeIdx))
          .height(40)
          .padding({ left: 16, right: 16 })
          .onClick(() => { this.onMenu(); })
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
    }
  }
}
