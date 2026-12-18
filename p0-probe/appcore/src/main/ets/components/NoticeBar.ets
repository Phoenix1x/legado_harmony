/**
 * 统一提示条（visual-ux-plan 批次 1 / 报告 V6）。
 *
 * ## 为什么统一
 *
 * 改造前 7 个页面各自画了一条 notice：有的带「×」有的不带、有的浮层卡有的纯文本、
 * 颜色靠 `indexOf('失败')` 嗅探字符串、且全部不会自动消失——残影会误导下一次操作。
 * 这里收敛成一个组件：四种类型读 token 着色、自动消失、可选关闭。
 *
 * ## 用法
 *
 * ```ts
 * @State notice: string = '';
 * @State noticeType: string = NOTICE_INFO;
 *
 * if (this.notice.length > 0) {
 *   NoticeBar({ text: this.notice, type: this.noticeType, onDismiss: () => { this.notice = ''; } })
 * }
 * ```
 *
 * ## 注意
 *
 * - **阅读页不用它**：阅读页的 ReaderNotice 必须在正文 Stack 里浮着，
 *   放布局流会触发正文区 onAreaChange → 重排（AGENTS §5 已记录）。
 * - 自动消失用组件级 setTimeout，aboutToDisappear 里清理，不会泄漏。
 */

import { AppTheme } from '../common/ReaderTheme';

/** 类型名。用字符串常量而不是 enum，方便页面里直接写 */
export const NOTICE_INFO: string = 'info';
export const NOTICE_OK: string = 'ok';
export const NOTICE_WARN: string = 'warn';
export const NOTICE_ERR: string = 'err';

/** 各类型的自动消失时长（毫秒）。错误停留最久，成功最短 */
function autoDismissMs(type: string): number {
  if (type === NOTICE_ERR) {
    return 6000;
  }
  if (type === NOTICE_WARN) {
    return 4000;
  }
  return 2500;
}

@Component
export struct NoticeBar {
  /** 文案变化要重置计时器，否则「进行中」的倒计时会把新到的结果提前吞掉 */
  @Prop @Watch('restartTimer') text: string = '';
  @Prop @Watch('restartTimer') type: string = NOTICE_INFO;
  /** 点击「×」或自动消失时的回调。页面负责清空 notice 状态 */
  onDismiss: () => void = (): void => {};

  private timerId: number = -1;

  private color(): string {
    if (this.type === NOTICE_OK) {
      return AppTheme.SUCCESS;
    }
    if (this.type === NOTICE_WARN) {
      return AppTheme.WARN;
    }
    if (this.type === NOTICE_ERR) {
      return AppTheme.DANGER;
    }
    return AppTheme.ACCENT;
  }

  private clearTimer(): void {
    if (this.timerId >= 0) {
      clearTimeout(this.timerId);
      this.timerId = -1;
    }
  }

  private restartTimer(): void {
    this.clearTimer();
    const ms: number = autoDismissMs(this.type);
    this.timerId = setTimeout(() => {
      this.onDismiss();
    }, ms);
  }

  aboutToAppear(): void {
    this.restartTimer();
  }

  aboutToDisappear(): void {
    this.clearTimer();
  }

  build() {
    Row() {
      Text(this.text)
        .fontSize(12)
        .fontColor(this.color())
        .layoutWeight(1)
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text('×')
        .fontSize(14)
        .fontColor(AppTheme.FAINT)
        .width(28)
        .height(28)
        .textAlign(TextAlign.Center)
        .onClick(() => {
          this.onDismiss();
        })
    }
    .width('100%')
    .padding({ left: 4, right: 2, top: 4, bottom: 4 })
  }
}
