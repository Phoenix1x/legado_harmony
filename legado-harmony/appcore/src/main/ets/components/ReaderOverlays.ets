/**
 * 阅读页的三个浮层：提示条、朗读进度线、缓存章节弹窗。
 *
 * ## 为什么做成浮层而不是布局流里的元素
 *
 * 正文区的高度是**实测**出来的（`Swiper.onAreaChange`）。
 * 任何放进布局流的东西都会改变正文区高度 → 触发重排 → 页码跳变。
 * 所以提示条和进度线都浮在正文之上，不占高度。
 *
 * ## 为什么缓存弹窗不用第二个 bindSheet
 *
 * 它是由**弹窗里的按钮**触发的。开 sheet 套 sheet 时层级和收起动画都会打架，
 * 表现是「旧弹窗浮在新页面上层，收不掉」。做成页面内的全屏浮层就没这问题。
 *
 * ## ⚠️ ArkUI 坑：@Builder 的参数是值传递
 *
 * 这三个浮层里的数字/文案都直接从 `this.xxx` 读，不靠参数传进来——
 * 参数变了不会重跑节点（`@Builder` 值传递坑，见 AGENTS.md §5）。
 */

import { ReaderTheme } from '../common/ReaderTheme';
import { AUTO_PREFETCH_N } from '../reader/ReaderConst';

/** 临时提示条（「已缓存 3/5 章」这类）。浮在正文下方，不占正文高度 */
@Component
export struct ReaderNotice {
  @Prop text: string = '';
  @Prop themeIdx: number = 0;
  onClose: () => void = (): void => {};

  build() {
    Row() {
      Text(this.text)
        .fontSize(12)
        .fontColor(ReaderTheme.body(this.themeIdx))
        .maxLines(2)
        .layoutWeight(1)
      Text('知道了')
        .fontSize(12)
        .fontColor(ReaderTheme.accent(this.themeIdx))
        .padding({ left: 12 })
        .onClick(() => { this.onClose(); })
    }
    .width('100%')
    .padding({ left: 14, right: 10, top: 10, bottom: 10 })
    .backgroundColor(ReaderTheme.sheetBg(this.themeIdx))
    .borderRadius(12)
    .border({ width: 1, color: ReaderTheme.hairline(this.themeIdx) })
    .shadow({ radius: 16, color: '#1A000000', offsetY: 4 })
    .margin({ left: 16, right: 16, bottom: 16 })
  }
}

/**
 * 朗读进度线：3 vp，贴在正文下方，不遮字、不占布局流。
 *
 * 完整的朗读控制（停止 / 语速 / 定时）在菜单里，屏幕上不放按钮。
 */
@Component
export struct ReaderTtsLine {
  /** 0~1 */
  @Prop progress: number = 0;
  @Prop themeIdx: number = 0;

  build() {
    Stack({ alignContent: Alignment.Start }) {
      Row()
        .width('100%').height(3).borderRadius(2)
        .backgroundColor(this.themeIdx === 2 ? '#33FFFFFF' : '#00000012')
      Row()
        .width((Math.min(1, Math.max(0, this.progress)) * 100) + '%')
        .height(3).borderRadius(2)
        .backgroundColor(ReaderTheme.accent(this.themeIdx))
    }
    .width('100%')
    .height(3)
    .margin({ left: 16, right: 16, bottom: 8 })
  }
}

/** 缓存章节弹窗：输入要缓存的章数 */
@Component
export struct ReaderCacheDialog {
  /** 输入框文本。用 string 存：数字类型在 TextInput 里做「清空重输」会跳回 0 */
  @Prop cacheInput: string = '';
  @Prop themeIdx: number = 0;

  onInput: (v: string) => void = (_v: string): void => {};
  onCancel: () => void = (): void => {};
  onConfirm: () => void = (): void => {};
  /** 一键填入章数（100 / 5） */
  onQuick: (n: number) => void = (_n: number): void => {};

  build() {
    Column() {
      Column({ space: 12 }) {
        Text('缓存章节')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor(ReaderTheme.body(this.themeIdx))
          .width('100%')

        Text('从下一章开始缓存。缓存过的章节离线也能读。')
          .fontSize(12)
          .fontColor(ReaderTheme.sub(this.themeIdx))
          .lineHeight(18)
          .width('100%')

        TextInput({ text: this.cacheInput })
          .type(InputType.Number)
          .height(44)
          .fontSize(15)
          .fontColor(ReaderTheme.body(this.themeIdx))
          .backgroundColor(ReaderTheme.bg(this.themeIdx))
          .borderRadius(10)
          .border({ width: 1, color: ReaderTheme.hairline(this.themeIdx) })
          .padding({ left: 12, right: 12 })
          .width('100%')
          .onChange((v: string) => { this.onInput(v); })

        Row({ space: 8 }) {
          Text('接下来 100 章')
            .fontSize(12)
            .fontColor(ReaderTheme.accent(this.themeIdx))
            .height(30)
            .padding({ left: 12, right: 12 })
            .borderRadius(15)
            .border({ width: 1, color: ReaderTheme.accent(this.themeIdx) })
            .onClick(() => { this.onQuick(100); })

          Text('5 章')
            .fontSize(12)
            .fontColor(ReaderTheme.sub(this.themeIdx))
            .height(30)
            .padding({ left: 12, right: 12 })
            .borderRadius(15)
            .border({ width: 1, color: ReaderTheme.hairline(this.themeIdx) })
            .onClick(() => { this.onQuick(AUTO_PREFETCH_N); })

          Blank()
        }
        .width('100%')

        Row({ space: 10 }) {
          Text('取消')
            .fontSize(14)
            .fontColor(ReaderTheme.body(this.themeIdx))
            .height(40)
            .layoutWeight(1)
            .textAlign(TextAlign.Center)
            .borderRadius(20)
            .border({ width: 1, color: ReaderTheme.hairline(this.themeIdx) })
            .onClick(() => { this.onCancel(); })

          Text('开始缓存')
            .fontSize(14)
            .fontColor(ReaderTheme.onAccent(this.themeIdx))
            .height(40)
            .layoutWeight(1)
            .textAlign(TextAlign.Center)
            .backgroundColor(ReaderTheme.accent(this.themeIdx))
            .borderRadius(20)
            .onClick(() => { this.onConfirm(); })
        }
        .width('100%')
        .margin({ top: 2 })
      }
      .width('86%')
      .constraintSize({ maxWidth: 420 })
      .padding(20)
      .backgroundColor(ReaderTheme.sheetBg(this.themeIdx))
      .borderRadius(18)
      .shadow({ radius: 24, color: '#33000000', offsetY: 6 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#66000000')
    .justifyContent(FlexAlign.Center)
    // 吃掉背景点击，避免穿透到下面的正文触发翻页
    .onClick(() => {})
  }
}
