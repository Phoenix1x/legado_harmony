/**
 * 备份与恢复页。
 *
 * ## 为什么值得单独一页
 *
 * 这是**唯一一个会让用户数据整体消失的操作**（恢复 = 覆盖当前全部书源/书架/进度）。
 * 塞在书架长按菜单里点两下就执行，风险太高；
 * 单独一页能摆下「当前有多少数据」「恢复会覆盖什么」这些前置信息，
 * 也让恢复多一次确认。
 *
 * ## 文件怎么进出
 *
 * 都走 `DocumentViewPicker`：备份 → 用户选保存位置；恢复 → 用户选文件。
 * App 不声明任何存储权限（`READ_MEDIA` 这类在 API 26 上要么受限、要么读不到
 * 「下载」目录里的普通文件），用户选中哪个就只拿到哪个 URI 的临时授权。
 */

import { router } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Db } from 'appcore';
import { BackupService, BackupCounts, RestoreResult } from 'appcore';
import { AppTheme } from 'appcore';
import { NoticeBar, NOTICE_INFO, NOTICE_OK, NOTICE_ERR } from 'appcore';
import { TopBar, TOP_NAV } from 'appcore';
import { ConfirmDialog } from 'appcore';
import { CONTENT_MAX_W } from 'appcore';
import {
  darkSignal, insetBottomSignal, insetTopSignal, SignalListener, UiSnapshot
} from 'appcore';

const DOMAIN: number = 0x0F0F;
const TAG: string = 'BackupPage';

@Entry
@Component
struct Backup {
  @State ui: UiSnapshot = new UiSnapshot();
  @State counts: BackupCounts = new BackupCounts();
  @State loading: boolean = true;
  @State busy: boolean = false;
  @State notice: string = '';
  @State noticeType: string = NOTICE_INFO;
  /** 恢复确认弹层 */
  @State confirming: boolean = false;


  private onDark: SignalListener<boolean> = (v: boolean): void => { this.ui.dark = v; };
  private onInTop: SignalListener<number> = (v: number): void => { this.ui.insetTop = v; };
  private onInBot: SignalListener<number> = (v: number): void => { this.ui.insetBottom = v; };

  aboutToAppear(): void {
    darkSignal.bind(this.onDark);
    insetTopSignal.bind(this.onInTop);
    insetBottomSignal.bind(this.onInBot);
    this.load();
  }

  aboutToDisappear(): void {
    darkSignal.unbind(this.onDark);
    insetTopSignal.unbind(this.onInTop);
    insetBottomSignal.unbind(this.onInBot);
  }

  private async load(): Promise<void> {
    this.loading = true;
    try {
      await Db.get().init(getContext(this) as common.UIAbilityContext);
      this.counts = await BackupService.counts();
    } catch (e) {
      this.notice = '读取数据规模失败: ' + (e as Error).message;
      this.noticeType = NOTICE_ERR;
      hilog.error(DOMAIN, TAG, '统计失败: %{public}s', (e as Error).message);
    }
    this.loading = false;
  }

  private async doBackup(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.notice = '';
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const uri: string = await BackupService.saveToFile(ctx);
      if (uri.length === 0) {
        this.notice = '已取消';
        this.noticeType = NOTICE_INFO;
      } else {
        // 文件名从**返回的 URI** 里取，不要重新调 fileName()：
        // 用户在 picker 里可能改了名，也可能停留了几分钟，
        // 重新生成会显示成另一个名字（实测 22:10 存的文件提示 22:11）。
        const cut: number = uri.lastIndexOf('/');
        const name: string = cut >= 0 ? uri.substring(cut + 1) : uri;
        this.notice = '备份已保存：' + decodeURIComponent(name);
        this.noticeType = NOTICE_OK;
      }
    } catch (e) {
      this.notice = '备份失败: ' + (e as Error).message;
      this.noticeType = NOTICE_ERR;
      hilog.error(DOMAIN, TAG, '备份失败: %{public}s', (e as Error).message);
    }
    this.busy = false;
  }

  private async doRestore(): Promise<void> {
    this.confirming = false;
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.notice = '';
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const text: string = await BackupService.pickFileText(ctx);
      if (text.length === 0) {
        this.notice = '已取消';
        this.noticeType = NOTICE_INFO;
        this.busy = false;
        return;
      }
      const r: RestoreResult = await BackupService.importJson(text);
      if (r.ok) {
        this.notice = '恢复完成：' + r.msg;
        this.noticeType = NOTICE_OK;
      } else {
        this.notice = '恢复失败：' + r.msg;
        this.noticeType = NOTICE_ERR;
      }
      await this.load();
    } catch (e) {
      this.notice = '恢复失败: ' + (e as Error).message;
      this.noticeType = NOTICE_ERR;
      hilog.error(DOMAIN, TAG, '恢复失败: %{public}s', (e as Error).message);
    }
    this.busy = false;
  }

  /**
   * 页面主体。抽成 @Builder 是为了深浅色切换时整棵重建（见 build）。
   */
  @Builder
  pageBody() {
    Stack() {
      Column() {
        // ---- 顶栏 ----
        TopBar({
          variant: TOP_NAV,
          title: '备份与恢复',
          subtitle: '书源 · 书架 · 目录 · 进度 · 阅读偏好'
        })

        Scroll() {
          Column({ space: 12 }) {
            // ---- 当前规模 ----
            Column({ space: 10 }) {
              Text('当前数据')
                .fontSize(13)
                .fontColor(AppTheme.SUB)
                .width('100%')

              // 三个数字必须**内联**，不能塞进 `@Builder statCell(value, label)`：
              // @Builder 的参数是值传递，`counts` 加载完不会重跑那个节点，
              // 页面会一直显示第一次渲染时的「—」（本项目 §5 反复踩过）。
              Row() {
                Column({ space: 2 }) {
                  Text(this.loading ? '—' : String(this.counts.sources))
                    .fontSize(20)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(AppTheme.TEXT)
                  Text('书源')
                    .fontSize(11)
                    .fontColor(AppTheme.SUB)
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Center)

                Column({ space: 2 }) {
                  Text(this.loading ? '—' : String(this.counts.books))
                    .fontSize(20)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(AppTheme.TEXT)
                  Text('本书')
                    .fontSize(11)
                    .fontColor(AppTheme.SUB)
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Center)

                Column({ space: 2 }) {
                  Text(this.loading ? '—' : String(this.counts.chapters))
                    .fontSize(20)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(AppTheme.TEXT)
                  Text('章目录')
                    .fontSize(11)
                    .fontColor(AppTheme.SUB)
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Center)
              }
              .width('100%')

              Text(this.loading
                ? '统计中…'
                : ('备份体积约 ' + BackupService.sizeText(this.counts.bytes)
                  + '（正文缓存不进备份，恢复后翻一章自动补）'))
                .fontSize(11)
                .fontColor(AppTheme.FAINT)
                .width('100%')
            }
            .width('100%')
            .padding(14)
            .backgroundColor(AppTheme.CARD)
            .borderRadius(AppTheme.R_CARD)
            .alignItems(HorizontalAlign.Start)

            // ---- 备份 ----
            Column({ space: 8 }) {
              Text('备份到文件')
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor(AppTheme.TEXT)
                .width('100%')

              Text('把书源、书架、目录、阅读进度和字号/主题/语速写进一个 JSON 文件，存到你选的位置。')
                .fontSize(12)
                .fontColor(AppTheme.SUB)
                .lineHeight(19)
                .width('100%')

              Text(this.busy ? '处理中…' : '选择保存位置')
                .fontSize(13)
                .fontColor(AppTheme.BTN_FG)
                .height(40)
                .width('100%')
                .textAlign(TextAlign.Center)
                .backgroundColor(this.busy ? AppTheme.LINE : AppTheme.BTN_BG)
                .borderRadius(20)
                .onClick(() => { this.doBackup(); })
            }
            .width('100%')
            .padding(14)
            .backgroundColor(AppTheme.CARD)
            .borderRadius(AppTheme.R_CARD)
            .alignItems(HorizontalAlign.Start)

            // ---- 恢复 ----
            Column({ space: 8 }) {
              Text('从文件恢复')
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor(AppTheme.TEXT)
                .width('100%')

              Text('恢复会覆盖当前全部书源、书架、目录与进度，且不可撤销。')
                .fontSize(12)
                .fontColor(AppTheme.DANGER)
                .lineHeight(19)
                .width('100%')

              Text(this.busy ? '处理中…' : '选择备份文件并恢复')
                .fontSize(13)
                .fontColor(AppTheme.DANGER)
                .height(40)
                .width('100%')
                .textAlign(TextAlign.Center)
                .backgroundColor(AppTheme.DANGER_SOFT)
                .borderRadius(20)
                .onClick(() => {
                  if (!this.busy) {
                    this.confirming = true;
                  }
                })
            }
            .width('100%')
            .padding(14)
            .backgroundColor(AppTheme.CARD)
            .borderRadius(AppTheme.R_CARD)
            .alignItems(HorizontalAlign.Start)

            if (this.notice.length > 0) {
              NoticeBar({
                text: this.notice,
                type: this.noticeType,
                onDismiss: (): void => { this.notice = ''; }
              })
            }
          }
          .width('100%')
          .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, bottom: 24 })
        }
        .layoutWeight(1)
        .width('100%')
        // 阔折叠/平板：备份页内容限宽居中
        .constraintSize({ maxWidth: CONTENT_MAX_W })
        .scrollBar(BarState.Off)
        .align(Alignment.Top)
      }
      .width('100%')
      .height('100%')
      .backgroundColor(AppTheme.BG)
      .padding({ top: this.ui.insetTop, bottom: this.ui.insetBottom })

      // ---- 恢复确认 ----
      if (this.confirming) {
        ConfirmDialog({
          title: '确认恢复？',
          message: '当前全部书源、书架、目录与阅读进度会被备份文件覆盖。这一步不可撤销。',
          confirmLabel: '确认覆盖',
          danger: true,
          onCancel: (): void => { this.confirming = false; },
          onConfirm: (): void => { this.doRestore(); }
        })
      }
    }
    .width('100%')
    .height('100%')
  }


  /**
   * 深浅色切换时整棵重建。
   *
   * 为什么还要 if/else 双分支：ArkUI 是最小更新，只有**读过**
   * appDark 的节点才会更新；颜色藏在 AppTheme 的静态 getter 里，框架看不到依赖。
   * 用 if/else 让条件翻转一次，整棵子树重建，getter 重新求值。
   */
  build() {
    if (this.ui.dark) {
      this.pageBody()
    } else {
      this.pageBody()
    }
  }}
