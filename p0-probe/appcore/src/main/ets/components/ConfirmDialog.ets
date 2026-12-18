/**
 * 统一确认对话框（visual-ux-plan 批次 2 / 报告 V8）。
 *
 * ## 为什么统一
 *
 * 改造前删书用系统 `AlertDialog`（不跟 AppTheme，深色/主题化后仍是系统灰白），
 * 恢复备份用页面里手画的浮层卡——两套语言、两种按钮顺序。
 * 这里收敛成一个：标题 + 说明 + 取消/确认，危险操作确认键用 DANGER。
 *
 * ## 用法
 *
 * ```ts
 * if (this.showDelete) {
 *   ConfirmDialog({
 *     title: '移除《' + this.deleteName + '》',
 *     message: '会同时删除目录、阅读进度和已缓存的正文。',
 *     confirmLabel: '移除',
 *     danger: true,
 *     onCancel: (): void => { this.showDelete = false; },
 *     onConfirm: (): void => { this.showDelete = false; this.doDelete(); }
 *   })
 * }
 * ```
 *
 * 注意：它自己铺满父容器并拦截点击，父容器必须是 Stack（或页面根 Stack），
 * 否则会参与布局流把下面的内容挤走。
 */

import { AppTheme } from '../common/ReaderTheme';

@Component
export struct ConfirmDialog {
  @Prop title: string = '';
  @Prop message: string = '';
  @Prop confirmLabel: string = '确认';
  @Prop cancelLabel: string = '取消';
  /** 危险操作：确认键用 DANGER 底 */
  @Prop danger: boolean = false;
  onConfirm: () => void = (): void => {};
  onCancel: () => void = (): void => {};

  build() {
    Column() {
      Column({ space: 12 }) {
        Text(this.title)
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor(AppTheme.TEXT)
          .width('100%')

        Text(this.message)
          .fontSize(12)
          .fontColor(AppTheme.SUB)
          .lineHeight(19)
          .width('100%')

        Row({ space: 10 }) {
          Text(this.cancelLabel)
            .fontSize(14)
            .fontColor(AppTheme.TEXT)
            .height(40)
            .layoutWeight(1)
            .textAlign(TextAlign.Center)
            .borderRadius(20)
            .border({ width: 1, color: AppTheme.LINE })
            .stateStyles({
              pressed: {
                .opacity(0.55)
              }
            })
            .onClick(() => { this.onCancel(); })

          Text(this.confirmLabel)
            .fontSize(14)
            .fontColor('#FFFFFF')
            .height(40)
            .layoutWeight(1)
            .textAlign(TextAlign.Center)
            .backgroundColor(this.danger ? AppTheme.DANGER : AppTheme.BTN_BG)
            .borderRadius(20)
            .stateStyles({
              pressed: {
                .opacity(0.75)
              }
            })
            .onClick(() => { this.onConfirm(); })
        }
        .width('100%')
        .margin({ top: 2 })
      }
      .width('86%')
      .constraintSize({ maxWidth: 400 })
      .padding(20)
      .backgroundColor(AppTheme.CARD)
      .borderRadius(18)
      .shadow({ radius: 24, color: '#33000000', offsetY: 6 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#66000000')
    .justifyContent(FlexAlign.Center)
    // 吞掉点击，避免穿透到下面的列表
    .onClick(() => {})
  }
}
