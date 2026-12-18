/**
 * 空态 / 错误态 / 加载骨架。
 *
 * 改造前三处都是「居中一行灰字 + 一个蓝色 Button」，信息量低，
 * 而且用户分不清「在加载」「加载失败」「本来就是空的」。
 * 这里把三种状态做成同一套视觉语言的三个变体。
 */

import { AppTheme } from '../common/ReaderTheme';
import { AppButton, BTN_FILLED, BTN_TEXT } from './AppButton';

/** 空态：说明 + 可选主操作 */
@Component
export struct EmptyState {
  @Prop title: string = '';
  @Prop desc: string = '';
  /** 主按钮文案，空串表示不显示 */
  @Prop actionLabel: string = '';
  /** 次按钮文案（一般用于「重试」） */
  @Prop secondLabel: string = '';
  /** 第三个按钮文案（阅读页失败态用：「跳过缓存重抓」） */
  @Prop thirdLabel: string = '';
  /** 是否错误态（标题用危险色） */
  @Prop isError: boolean = false;

  onAction: () => void = (): void => {};
  onSecond: () => void = (): void => {};
  onThird: () => void = (): void => {};

  build() {
    Column() {
      // 一个极简图形：圆环 + 中间短横，比纯文字更明确「这里没内容」
      Stack() {
        Circle()
          .width(56).height(56)
          .fill(AppTheme.BG)
          .stroke(AppTheme.LINE)
          .strokeWidth(1)
        Text(this.isError ? '!' : '—')
          .fontSize(20)
          .fontColor(this.isError ? AppTheme.DANGER : AppTheme.FAINT)
      }
      .width(56).height(56)
      .margin({ bottom: 16 })

      Text(this.title)
        .fontSize(15)
        .fontColor(this.isError ? AppTheme.DANGER : AppTheme.TEXT)
        .fontWeight(FontWeight.Medium)
        .textAlign(TextAlign.Center)

      if (this.desc.length > 0) {
        Text(this.desc)
          .fontSize(13)
          .fontColor(AppTheme.SUB)
          .lineHeight(20)
          .textAlign(TextAlign.Center)
          .margin({ top: 8 })
          .constraintSize({ maxWidth: 260 })
      }

      if (this.actionLabel.length > 0) {
        AppButton({
          label: this.actionLabel,
          variant: BTN_FILLED,
          w: 160,
          onTap: () => { this.onAction(); }
        })
          .margin({ top: 20 })
      }
      if (this.secondLabel.length > 0) {
        AppButton({
          label: this.secondLabel,
          variant: BTN_TEXT,
          w: 160,
          onTap: () => { this.onSecond(); }
        })
          .margin({ top: 4 })
      }
      if (this.thirdLabel.length > 0) {
        AppButton({
          label: this.thirdLabel,
          variant: BTN_TEXT,
          w: 160,
          onTap: () => { this.onThird(); }
        })
          .margin({ top: 4 })
      }
    }
    .width('100%')
    .padding({ left: 32, right: 32, top: 40, bottom: 40 })
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }
}

/** 一根骨架条 */
@Component
export struct SkeletonBar {
  @Prop w: string = '100%';
  @Prop h: number = 14;
  @Prop r: number = 6;

  build() {
    Row()
      .width(this.w)
      .height(this.h)
      .borderRadius(this.r)
      .backgroundColor(AppTheme.LINE)
  }
}

/** 列表骨架：标题条 + 副标题条，重复 n 次 */
@Component
export struct SkeletonList {
  @Prop count: number = 6;
  /** 每行左侧是否留封面位 */
  @Prop withCover: boolean = false;

  build() {
    Column({ space: 14 }) {
      ForEach([0, 1, 2, 3, 4, 5, 6, 7, 8, 9], (i: number) => {
        if (i < this.count) {
          Row() {
            if (this.withCover) {
              Column()
                .width(60).height(84)
                .borderRadius(8)
                .backgroundColor(AppTheme.LINE)
                .margin({ right: 14 })
            }
            Column({ space: 8 }) {
              SkeletonBar({ w: i % 3 === 0 ? '62%' : '78%', h: 15 })
              SkeletonBar({ w: '40%', h: 12 })
              if (!this.withCover) {
                SkeletonBar({ w: '88%', h: 11 })
              }
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
          }
          .width('100%')
        }
      }, (i: number) => 'sk' + i)
    }
    .width('100%')
    .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, top: 16 })
  }
}
