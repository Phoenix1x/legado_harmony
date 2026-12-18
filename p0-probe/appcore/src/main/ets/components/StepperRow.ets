/**
 * 数值步进行：`标签  −  当前值  +   提示`
 *
 * ## 为什么单独做成组件，而不是页面里的 @Builder
 *
 * 这一页最早用 `@Builder pill(label, selected, action)` 画选项，
 * 点了一下**选中态纹丝不动**——`@Builder` 的参数是**值传递**，
 * 参数变了 ArkUI 不会因此重跑那个 builder 节点（详见 AGENTS.md §5）。
 *
 * 用 `@Component` + `@Prop` 才是正确做法：`@Prop` 单向同步，
 * 父组件的 `@State` 一变，子组件就重建。
 *
 * ## 为什么颜色要跟 `themeIdx` 走，而不是用 AppTheme
 *
 * 踩过一次：这里原本用 `AppTheme.TEXT`（近黑）画数值。
 * 切到「深空」主题后，面板底色变深、数值变成黑底黑字，**整行数字直接看不见**，
 * 只剩两个空圆圈。阅读页的控件必须用 `ReaderTheme`，它才有 4 套主题的配色。
 *
 * ## compact 模式（2026-10-19）
 *
 * 原版一行 36vp 高、字号 20、左边 44vp 标签 + 右边一整列提示，
 * 四个参数叠起来 240vp，把「字体与布局」面板顶到半屏。
 *
 * compact 之后：按钮 28、数值 16、标签 11、**不画提示**（范围提示挪到
 * 面板右下角一行小字），一行压到 28vp。四个参数改成 2×2 排布，
 * 整个面板从 240vp 降到约 100vp。
 *
 * 不给 `compact` 传值就是原样，别的页面不受影响。
 */

import { ReaderTheme } from '../common/ReaderTheme';

@Component
export struct StepperRow {
  @Prop label: string = '';
  /** 已格式化好的当前值文案（数字、倍数都在外面格式化好再传进来） */
  @Prop valueText: string = '';
  @Prop hint: string = '';
  /** 到边界就置灰，避免用户按了没反应还以为卡了 */
  @Prop canMinus: boolean = true;
  @Prop canPlus: boolean = true;
  /** 当前阅读主题，决定文字与描边配色 */
  @Prop themeIdx: number = 0;
  /** 紧凑模式：按钮 28、数值 16、标签 11、隐藏右侧范围提示 */
  @Prop compact: boolean = false;

  onMinus: () => void = (): void => {};
  onPlus: () => void = (): void => {};

  private fg(): string {
    return ReaderTheme.body(this.themeIdx);
  }

  private sub(): string {
    return ReaderTheme.sub(this.themeIdx);
  }

  private hair(): string {
    return ReaderTheme.hairline(this.themeIdx);
  }

  private btnSize(): number {
    return this.compact ? 28 : 36;
  }

  @Builder
  btn(symbol: string, enabled: boolean, action: () => void) {
    // 视觉尺寸保持 28（compact），但热区补到 40：手指点得中比圆圈大更重要。
    // 禁用态用 sub 而不是 hairline——hairline 当字色几乎看不见（V18）。
    Stack() {
      Text(symbol)
        .fontSize(this.compact ? 15 : 19)
        .fontColor(enabled ? this.fg() : this.sub())
        .width(this.btnSize())
        .height(this.btnSize())
        .textAlign(TextAlign.Center)
        .borderRadius(this.btnSize() / 2)
        .border({ width: 1, color: this.hair() })
        .stateStyles({
          pressed: {
            .opacity(0.5)
          }
        })
    }
    .width(this.compact ? 40 : this.btnSize())
    .height(this.compact ? 40 : this.btnSize())
    .onClick(() => {
      if (enabled) {
        action();
      }
    })
  }

  build() {
    Row() {
      Text(this.label)
        .fontSize(this.compact ? 11 : 11)
        .fontColor(this.sub())
        .width(this.compact ? 30 : 44)
        .textAlign(TextAlign.Start)

      this.btn('−', this.canMinus, (): void => { this.onMinus(); })

      Text(this.valueText)
        .fontSize(this.compact ? 15 : 20)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.fg())
        .width(this.compact ? 38 : 64)
        .textAlign(TextAlign.Center)

      this.btn('+', this.canPlus, (): void => { this.onPlus(); })

      if (!this.compact) {
        Blank()

        Text(this.hint)
          .fontSize(11)
          .fontColor(this.sub())
      }
    }
    .width('100%')
  }
}
