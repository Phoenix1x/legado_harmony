/**
 * 统一顶栏（visual-ux-plan 批次 2 / 报告 V7）。
 *
 * ## 为什么统一
 *
 * 改造前各页各画一套顶栏：书架是大标题、书源/目录/备份是「‹ + 标题 + 副标题」、
 * 搜索/详情是居中标题；返回键有的是 26px 字号配 36×36 热区，有的是 22px。
 * 这里收敛成三种形态，返回热区统一 44×44（视觉上仍是小箭头）。
 *
 * ## 三种形态
 *
 * - `TOP_LARGE`：大标题（书架）。标题 22 加粗，副标题用三级文字。
 * - `TOP_NAV`：返回 + 左对齐标题/副标题（书源、目录、备份、换源）。
 * - `TOP_CENTER`：返回 + 居中标题（搜索、详情）。
 *
 * ## 右侧操作区
 *
 * 各页右侧差别太大（体检+添加、刷新、书源选择器、⋯ 菜单、重搜），
 * 所以用 `@BuilderParam trailing` 交给页面自己画，这里只负责排版。
 *
 * ## 注意
 *
 * 不要在 bindSheet 里用它的可点区域（AGENTS §5：sheet 内 Row.onClick 不触发）。
 * 顶栏都在页面布局流里，不受这条影响。
 */

import { router } from '@kit.ArkUI';
import { AppTheme } from '../common/ReaderTheme';

export const TOP_LARGE: string = 'large';
export const TOP_NAV: string = 'nav';
export const TOP_CENTER: string = 'center';

@Builder
function topBarEmpty() {
}

@Component
export struct TopBar {
  @Prop variant: string = TOP_NAV;
  @Prop title: string = '';
  @Prop subtitle: string = '';
  @Prop bg: string = AppTheme.CARD;
  @Prop showBack: boolean = true;
  /** 左右内边距。书架按窗口宽度自适应（20/32/40），所以由页面传 */
  @Prop padH: number = AppTheme.PAD_PAGE;
  /** 返回动作。默认 router.back() */
  onBack: () => void = (): void => { router.back(); };
  /** 右侧操作区，由页面提供 */
  @BuilderParam trailing: () => void = topBarEmpty;

  private isLarge(): boolean {
    return this.variant === TOP_LARGE;
  }

  private titleAlign(): TextAlign {
    return this.variant === TOP_CENTER ? TextAlign.Center : TextAlign.Start;
  }

  build() {
    Row() {
      if (!this.isLarge() && this.showBack) {
        Text('‹')
          .fontSize(24)
          .fontColor(AppTheme.TEXT)
          .width(44)
          .height(44)
          .textAlign(TextAlign.Center)
          .borderRadius(22)
          .stateStyles({
            pressed: {
              .opacity(0.55)
            }
          })
          .onClick(() => { this.onBack(); })
      }

      Column({ space: 2 }) {
        Text(this.title)
          .fontSize(this.isLarge() ? 22 : 15)
          .fontWeight(this.isLarge() ? FontWeight.Bold : FontWeight.Medium)
          .fontColor(AppTheme.TEXT)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .textAlign(this.titleAlign())
        if (this.subtitle.length > 0) {
          Text(this.subtitle)
            .fontSize(11)
            .fontColor(this.isLarge() ? AppTheme.FAINT : AppTheme.SUB)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .textAlign(this.titleAlign())
        }
      }
      .layoutWeight(1)
      .alignItems(this.variant === TOP_CENTER ? HorizontalAlign.Center : HorizontalAlign.Start)
      .margin({ left: this.isLarge() ? 0 : 2 })

      this.trailing()
    }
    .width('100%')
    .height(this.isLarge() ? 56 : 52)
    .padding({
      left: this.isLarge() ? this.padH : 4,
      right: this.padH
    })
    .backgroundColor(this.bg)
  }
}
