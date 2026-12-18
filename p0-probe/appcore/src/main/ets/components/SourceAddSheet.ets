/**
 * 「添加书源」面板（书源页的底部弹窗）。
 *
 * ## 为什么要独立成组件
 *
 * 面板本身有 140 行 UI，挤在书源页里让那页一直下不来。
 * 拆出来还有个好处：面板只认「模式 + 输入框的值 + 忙不忙」，
 * 导入的具体动作（粘贴 / 订阅 / 本地文件）由父页面用回调接，
 * 面板不用碰 `SourceService`，也不用碰 `picker`。
 *
 * ## 三个模式为什么是「粘贴 / 订阅 / 本地文件」
 *
 * - **粘贴**：legado 用户手里最常见的就是一段书源 JSON，或从别人那抄来的一段；
 * - **订阅**：legado 的订阅本质就是一个返回书源数组的 URL，拉回来走同一套解析；
 * - **本地文件**：从「下载」里选一个 .json，零存储权限（见父页面的实现注释）。
 *
 * 仓库不内置任何真实书源，示例源也不随包分发。
 *
 * ## 弹窗内的可点元素一律用 `Text.onClick`
 *
 * `bindSheet` 里 `Row.onClick` 不触发（AGENTS.md §5），所以按钮都用 `Text`。
 */

import { AppTheme } from '../common/ReaderTheme';

/** 添加面板的三种模式 */
export const MODE_PASTE: number = 0;
export const MODE_URL: number = 1;
/** 从本地文件导入。用系统文件选择器，不需要存储权限 */
export const MODE_FILE: number = 2;

/**
 * 面板要父页面做的动作。
 *
 * 收成对象而不是一串回调参数：书源页那一长串 lambda 就散在页面上，
 * 挪到一处绑定更好读。
 */
export class AddSheetActions {
  /** 关面板 */
  onClose: () => void = (): void => {};
  /** 切模式 */
  onMode: (m: number) => void = (_m: number): void => {};
  /** 粘贴框内容变了 */
  onRawChange: (v: string) => void = (_v: string): void => {};
  /** 订阅链接变了 */
  onSubChange: (v: string) => void = (_v: string): void => {};
  /** 导入粘贴的 JSON */
  onImportJson: () => void = (): void => {};
  /** 拉取订阅链接并导入 */
  onImportUrl: () => void = (): void => {};
  /** 从本地文件导入 */
  onPickFile: () => void = (): void => {};
}

@Component
export struct SourceAddSheet {
  // ---- 面板状态（父页面持有，这里只读 + 回写回调）----
  /** 当前模式，取值见 MODE_* */
  @Prop mode: number = MODE_PASTE;
  /** 粘贴框里的书源 JSON */
  @Prop rawJson: string = '';
  /** 订阅链接 */
  @Prop subUrl: string = '';
  /** 导入/拉取进行中 */
  @Prop busy: boolean = false;
  /** 面板内提示（导入失败原因等） */
  @Prop notice: string = '';

  /** 面板要父页面做的动作 */
  actions: AddSheetActions = new AddSheetActions();

  /**
   * 顶部模式切换按钮。
   *
   * 读的是 `this.mode`（响应式），传进来的 `mode` 只是「我是哪个按钮」，
   * 所以父页面改模式时这排按钮会跟着重画。
   */
  @Builder
  modeTab(label: string, mode: number) {
    Text(label)
      .fontSize(13)
      .fontColor(this.mode === mode ? AppTheme.BTN_FG : AppTheme.TEXT)
      .height(34)
      .layoutWeight(1)
      .textAlign(TextAlign.Center)
      .backgroundColor(this.mode === mode ? AppTheme.BTN_BG : '#00000000')
      .borderRadius(17)
      .border({ width: this.mode === mode ? 0 : 1, color: AppTheme.LINE })
      .onClick(() => {
        this.actions.onMode(mode);
      })
  }

  /** 提示文案：失败类用危险色，其余用强调色 */
  private noticeColor(): string {
    return this.notice.indexOf('失败') >= 0 || this.notice.indexOf('没有导入') >= 0
      ? AppTheme.DANGER : AppTheme.ACCENT;
  }

  build() {
    Column({ space: 12 }) {
      Row() {
        Text('添加书源')
          .fontSize(17)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppTheme.TEXT)
          .layoutWeight(1)
        Text('关闭')
          .fontSize(13)
          .fontColor(AppTheme.SUB)
          .padding({ left: 12, right: 4, top: 6, bottom: 6 })
          .onClick(() => { this.actions.onClose(); })
      }
      .width('100%')

      // 三个入口分两行放：第一行两个，第二行「本地文件」占满整行。
      Row({ space: 8 }) {
        this.modeTab('粘贴 JSON', MODE_PASTE)
        this.modeTab('订阅链接', MODE_URL)
      }
      .width('100%')

      Row({ space: 8 }) {
        this.modeTab('本地文件', MODE_FILE)
      }
      .width('100%')

      if (this.mode === MODE_PASTE) {
        TextArea({ placeholder: '粘贴 legado 书源 JSON：单个对象或数组都行', text: this.rawJson })
          .height(118)
          .fontSize(12)
          .fontColor(AppTheme.TEXT)
          .placeholderColor(AppTheme.FAINT)
          .backgroundColor(AppTheme.BG)
          .borderRadius(10)
          .padding(10)
          .width('100%')
          .onChange((v: string) => { this.actions.onRawChange(v); })

        // 不做「读剪贴板」按钮：`ohos.permission.READ_PASTEBOARD` 是
        // system_basic 的受限权限（hos-docs ref-restricted-perms），普通应用申请不到，
        // 调了只会得到 201。文本域自带系统粘贴菜单，够用。
        Text(this.busy ? '导入中…' : '导入')
          .fontSize(13)
          .fontColor(AppTheme.BTN_FG)
          .height(40)
          .width('100%')
          .textAlign(TextAlign.Center)
          .backgroundColor(this.busy ? AppTheme.LINE : AppTheme.BTN_BG)
          .borderRadius(20)
          .onClick(() => { this.actions.onImportJson(); })

        Text('单个书源对象、书源数组、{"bookSources":[…]} 三种形态都认。')
          .fontSize(11)
          .fontColor(AppTheme.FAINT)
          .width('100%')
      } else if (this.mode === MODE_URL) {
        TextInput({ placeholder: 'https://… 书源订阅链接', text: this.subUrl })
          .height(42)
          .fontSize(13)
          .fontColor(AppTheme.TEXT)
          .placeholderColor(AppTheme.FAINT)
          .backgroundColor(AppTheme.BG)
          .borderRadius(10)
          .padding({ left: 12, right: 12 })
          .width('100%')
          .onChange((v: string) => { this.actions.onSubChange(v); })

        Text(this.busy ? '拉取中…' : '拉取并导入')
          .fontSize(13)
          .fontColor(AppTheme.BTN_FG)
          .height(40)
          .width('100%')
          .textAlign(TextAlign.Center)
          .backgroundColor(this.busy ? AppTheme.LINE : AppTheme.BTN_BG)
          .borderRadius(20)
          .onClick(() => { this.actions.onImportUrl(); })

        Text('订阅链接应返回书源数组（或单个书源对象）。')
          .fontSize(11)
          .fontColor(AppTheme.FAINT)
          .width('100%')
      } else if (this.mode === MODE_FILE) {
        Text('选一个 legado 书源 JSON 文件（.json / .txt）。从系统「文件管理」里挑，App 不申请存储权限。')
          .fontSize(12)
          .fontColor(AppTheme.SUB)
          .lineHeight(19)
          .width('100%')

        Text(this.busy ? '处理中…' : '选择 JSON 文件')
          .fontSize(13)
          .fontColor(AppTheme.BTN_FG)
          .height(40)
          .width('100%')
          .textAlign(TextAlign.Center)
          .backgroundColor(this.busy ? AppTheme.LINE : AppTheme.BTN_BG)
          .borderRadius(20)
          .onClick(() => { this.actions.onPickFile(); })

        Text('支持单个书源对象、书源数组、{"bookSources":[…]} 三种形态。')
          .fontSize(11)
          .fontColor(AppTheme.FAINT)
          .width('100%')
      }

      if (this.notice.length > 0) {
        Text(this.notice)
          .fontSize(12)
          .fontColor(this.noticeColor())
          .width('100%')
          .maxLines(3)
      }
    }
    .width('100%')
    .padding({ left: 20, right: 20, top: 10, bottom: 24 })
    .backgroundColor(AppTheme.CARD)
  }
}
