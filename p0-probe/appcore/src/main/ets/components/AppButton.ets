/**
 * 统一按钮。
 *
 * 改造前各页面按钮全靠默认样式 + 内联 background：蓝底大圆角、高度不一、
 * 禁用态没有视觉反馈。这里收敛成 4 个变体，全部胶囊形、统一高度，
 * 和阅读器的暖褐色系一致（不再出现 `#4A90D9` 蓝）。
 *
 * 为什么不用 `Button` 而用 `Row + Text`：
 * `Button` 自带最小宽度/内边距/字号，覆盖成本比重画一个还高，
 * 而且禁用态颜色由系统控，主题一换就对不上。
 */

import { AppTheme } from '../common/ReaderTheme';

/** 变体名。用字符串常量而不是 enum，方便页面里直接写 */
export const BTN_FILLED: string = 'filled';
export const BTN_OUTLINE: string = 'outline';
export const BTN_TEXT: string = 'text';
export const BTN_DANGER: string = 'danger';

/** 全透明。不要用 `Color.Transparent.toString()`，那会得到枚举数字串 */
const TRANSPARENT: string = '#00000000';

@Component
export struct AppButton {
  @Prop label: string = '';
  @Prop variant: string = BTN_FILLED;
  @Prop active: boolean = true;
  /** 高度，默认 44（保证可点区域） */
  @Prop h: number = 44;
  @Prop fs: number = 15;
  /**
   * 宽度。0 = 占满父容器；>0 = 固定宽度（vp）。
   * 不提供「随内容自适应」，因为 `width()` 不接受 undefined，
   * 而各页面实际只需要这两种之一。
   */
  @Prop w: number = 0;

  onTap: () => void = (): void => {};

  private bg(): string {
    if (!this.active) {
      return this.variant === BTN_TEXT ? TRANSPARENT : AppTheme.LINE;
    }
    if (this.variant === BTN_FILLED) {
      return AppTheme.BTN_BG;
    }
    if (this.variant === BTN_DANGER) {
      return AppTheme.DANGER_SOFT;
    }
    return TRANSPARENT;
  }

  private fg(): string {
    if (!this.active) {
      return AppTheme.FAINT;
    }
    if (this.variant === BTN_FILLED) {
      return AppTheme.BTN_FG;
    }
    if (this.variant === BTN_DANGER) {
      return AppTheme.DANGER;
    }
    if (this.variant === BTN_OUTLINE) {
      return AppTheme.TEXT;
    }
    return AppTheme.ACCENT;
  }

  private strokeW(): number {
    return (this.active && this.variant === BTN_OUTLINE) ? 1 : 0;
  }

  build() {
    Row() {
      Text(this.label)
        .fontSize(this.fs)
        .fontWeight(this.variant === BTN_FILLED ? FontWeight.Medium : FontWeight.Normal)
        .fontColor(this.fg())
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .height(this.h)
    .width(this.w > 0 ? this.w : '100%')
    .padding({ left: this.w > 0 ? 8 : 20, right: this.w > 0 ? 8 : 20 })
    .justifyContent(FlexAlign.Center)
    .backgroundColor(this.bg())
    .borderRadius(AppTheme.R_PILL)
    .border({ width: this.strokeW(), color: AppTheme.LINE })
    // 按压反馈：浅色底变淡、深色底变透，手指按下有回应（V14）
    .stateStyles({
      pressed: {
        .opacity(this.variant === BTN_FILLED ? 0.8 : 0.55)
      }
    })
    .onClick(() => {
      if (this.active) {
        this.onTap();
      }
    })
  }
}
