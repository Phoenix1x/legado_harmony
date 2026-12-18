/**
 * P0 验证台：一屏跑完两个 death gate 的所有关键假设。
 *
 * 这是 **ProbeAbility 的根页面**（`probe/ProbeAbility.ets` 里 loadContent 它）。
 * 探针台与主 App 的代码域隔离：页面 + Ability + 探针逻辑都在 `ets/probe/` 下，
 * `pages/` 只放业务页面；主题/沉浸式体系也完全不走主 App 的那套。
 *
 * 为什么做成「一屏 + 可搜索 + 可停止」：
 * 真机/模拟器上交互次数越少越好；每项验证必须能单独重跑（失败后不用全部重来），
 * 结果同时留在屏幕、hilog、沙箱文件三处，任何一条取证通道失效都不影响结论。
 *
 * ## 为什么有搜索框和「快速集」
 *
 * 2026-12-11 精简后只剩平台能力探针：纯逻辑项（规则引擎 / 阅读窗口 /
 * DB / 编码 / 分页缺口）已全部迁 hypium 单测（entry/src/ohosTest/ets/test/），
 * 见 AGENTS.md §2.1b 与 §4.1。
 *
 * 平铺列表不好找，所以保留搜索框（输入编号或名称，如 `tts` / `夹具` 直接筛出）。
 * 3 个慢项（6 分段连播 / 9 后台朗读 / 15 自渲染）不进「快速集」；
 * 公开版本移除了依赖真实书源的业务闭环探针；快速集跑 env → 同步网络 → 离线解析。
 *
 * ## 判据纪律（不要为了快放宽）
 *
 * - PASS 只给有正向证据的（回调到达、字节数 >0、时间戳连续）
 * - FAIL 必须带错误码
 * - WARN 用于「系统受理了但未证明业务成立」
 */

import { common } from '@kit.AbilityKit';
import { ProbeItem, LogBus, ST_PASS, ST_FAIL, ST_WARN, ST_RUN } from './ProbeCore';
import { ProbeRunner, buildProbes } from './ProbeRunner';
import {
  insetBottomSignal, insetTopSignal, SignalListener, UiSnapshot
} from 'appcore';
import { AppButton, BTN_FILLED, BTN_OUTLINE } from 'appcore';

/** 顶部小按钮的统一样式参数 */
const SMALL_H: number = 30;

@Entry
@Component
struct ProbePage {
  @State items: ProbeItem[] = buildProbes();
  @State logs: string[] = [];
  @State busy: boolean = false;
  @State keyword: string = '';
  /**
   * 顶部汇总。不能用方法在 build 里现算：
   * `ProbeItem.status` 是 @Observed 的，改它只会重渲染 ProbeRow（@ObjectLink），
   * 父组件不会重跑 build，现算的汇总会停在旧值（实测 PASS 了还显示「未跑 15」）。
   */
  @State summary: string = 'PASS 0 · WARN 0 · FAIL 0 · 未跑 15';
  @State summaryColor: string = '#2E7D32';
  @State notice: string = '可搜编号/名称；「快速」跑 3 项（约 3 秒），全跑含 3 个慢项。';

  /** 沉浸式：状态栏 / 手势条高度（vp） */
  @State ui: UiSnapshot = new UiSnapshot();

  private onInTop: SignalListener<number> = (v: number): void => { this.ui.insetTop = v; };
  private onInBot: SignalListener<number> = (v: number): void => { this.ui.insetBottom = v; };

  aboutToAppear(): void {
    insetTopSignal.bind(this.onInTop);
    insetBottomSignal.bind(this.onInBot);
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    ProbeRunner.setContext(ctx);
    // 每跑完一项就刷一次顶部汇总（长跑时也能看到进度在动）
    ProbeRunner.setItemDoneHook((id: string): void => {
      this.refreshSummary();
    });
    this.refreshSummary();
    LogBus.setSink((line: string): void => {
      this.logs.push(line);
      if (this.logs.length > 600) {
        this.logs.shift();
      }
    });
    LogBus.log('[app] UI 就绪 ability=' + ctx.abilityInfo.name + ' bundle=' + ctx.abilityInfo.bundleName);
  }

  aboutToDisappear(): void {
    insetTopSignal.unbind(this.onInTop);
    insetBottomSignal.unbind(this.onInBot);
  }

  /** 过滤后的列表。普通方法而不是 getter（AGENTS §1.5） */
  private visible(): ProbeItem[] {
    const q: string = this.keyword.trim().toLowerCase();
    if (q.length === 0) {
      return this.items;
    }
    const out: ProbeItem[] = [];
    for (let i = 0; i < this.items.length; i++) {
      const it: ProbeItem = this.items[i];
      if (it.title.toLowerCase().indexOf(q) >= 0
        || it.id.toLowerCase().indexOf(q) >= 0
        || it.hint.toLowerCase().indexOf(q) >= 0) {
        out.push(it);
      }
    }
    return out;
  }

  /** 重算顶部汇总（状态变化不会触发父组件重渲染，见 summary 字段注释） */
  private refreshSummary(): void {
    this.summary = ProbeRunner.summarize(this.items);
    let fail: number = 0;
    let warn: number = 0;
    for (let i = 0; i < this.items.length; i++) {
      const s: string = this.items[i].status;
      if (s === ST_FAIL) {
        fail++;
      } else if (s === ST_WARN) {
        warn++;
      }
    }
    this.summaryColor = fail > 0 ? '#C62828' : (warn > 0 ? '#EF6C00' : '#2E7D32');
  }

  private async runOne(id: string): Promise<void> {
    if (this.busy) {
      this.notice = '正在执行中，点「停止」可中止';
      return;
    }
    this.busy = true;
    await ProbeRunner.runOne(id, this.items);
    this.busy = false;
  }

  private async runAll(): Promise<void> {
    if (this.busy) {
      // 运行中再点 = 停止（当前项跑完才停，不会撕裂正在写库/正在播的项）
      ProbeRunner.cancel();
      this.notice = '正在停止：当前探针跑完就停…';
      return;
    }
    this.busy = true;
    this.notice = '全部运行中…（6/9/15 是慢项；点「停止」可中止）';
    await ProbeRunner.runAll(this.items);
    this.busy = false;
    this.notice = '全部跑完，点「导出」把报告写进沙箱。';
  }

  private async runSmoke(): Promise<void> {
    if (this.busy) {
      ProbeRunner.cancel();
      this.notice = '正在停止：当前探针跑完就停…';
      return;
    }
    this.busy = true;
    this.notice = '快速集：设备环境 → 同步网络 → 离线解析与串行队列';
    await ProbeRunner.runSet(ProbeRunner.smokeIds(), this.items);
    this.busy = false;
    this.notice = '快速集完成 · ' + ProbeRunner.summarize(this.items);
  }

  private exportReport(): void {
    try {
      const p: string = ProbeRunner.exportReport(this.items);
      this.notice = '报告已写入: ' + p;
      LogBus.log('[app] 报告路径 ' + p);
    } catch (e) {
      this.notice = '导出失败: ' + JSON.stringify(e);
    }
  }

  build() {
    Column() {
      // ---- 标题 + 两个运行入口 ----
      Row() {
        Column({ space: 2 }) {
          Text('P0 验证台')
            .fontSize(17)
            .fontWeight(FontWeight.Bold)
            .fontColor('#1C1C1E')
          Text(this.summary)
            .fontSize(11)
            .fontColor(this.summaryColor)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        AppButton({
          label: this.busy ? '停止' : '全部',
          variant: BTN_FILLED,
          h: SMALL_H,
          fs: 13,
          w: 64,
          onTap: (): void => { this.runAll(); }
        })
        AppButton({
          label: this.busy ? '停止' : '快速',
          variant: BTN_OUTLINE,
          h: SMALL_H,
          fs: 13,
          w: 64,
          onTap: (): void => { this.runSmoke(); }
        })
        .margin({ left: 8 })
      }
      .width('100%')
      .padding({ left: 10, right: 10, top: 8, bottom: 6 })

      // ---- 搜索 + 一行辅助操作 ----
      Row({ space: 8 }) {
        TextInput({ placeholder: '搜编号或名称（如 tts / 夹具）', text: this.keyword })
          .height(SMALL_H)
          .fontSize(12)
          .fontColor('#1C1C1E')
          .placeholderColor('#B0B0B4')
          .backgroundColor('#F2F1EE')
          .borderRadius(8)
          .padding({ left: 10, right: 10 })
          .layoutWeight(1)
          .onChange((v: string) => { this.keyword = v; })

        // 清空搜索：几百个书源/十几个探针来回查时，不点一下就得手动删
        if (this.keyword.length > 0) {
          Text('×')
            .fontSize(16)
            .fontColor('#8A8A8E')
            .padding({ left: 4, right: 4 })
            .onClick((): void => { this.keyword = ''; })
        }

        Text('导出')
          .fontSize(12)
          .fontColor('#8B6239')
          .height(SMALL_H)
          .padding({ left: 8, right: 8 })
          .onClick((): void => { this.exportReport(); })

        Text('清空')
          .fontSize(12)
          .fontColor('#8A8A8E')
          .height(SMALL_H)
          .padding({ left: 6, right: 6 })
          .onClick((): void => {
            LogBus.clear();
            this.logs = [];
            this.notice = '日志已清空';
          })

        Text('书架')
          .fontSize(12)
          .fontColor('#8B6239')
          .height(SMALL_H)
          .padding({ left: 6, right: 2 })
          .onClick((): void => {
            // 探针台是独立 Ability：结束自己就回到主 App（书架），
            // 不能用 router.back()——这里不是主 App 的页面栈。
            const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
            ctx.terminateSelf();
          })
      }
      .width('100%')
      .padding({ left: 10, right: 10, bottom: 4 })

      Text(this.notice)
        .fontSize(10)
        .fontColor('#1565C0')
        .width('100%')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .padding({ left: 10, right: 10, bottom: 4 })

      // ---- 探针列表 ----
      if (this.visible().length === 0) {
        Column({ space: 8 }) {
          Text('没有匹配的探针')
            .fontSize(14)
            .fontColor('#8A8A8E')
          Text('试试关键词（如 tts / 夹具）')
            .fontSize(12)
            .fontColor('#B0B0B4')
          Text('清空搜索')
            .fontSize(13)
            .fontColor('#8B6239')
            .padding(8)
            .onClick((): void => { this.keyword = ''; })
        }
        .width('100%')
        .layoutWeight(6)
        .justifyContent(FlexAlign.Center)
      } else {
        List({ space: 4 }) {
          ForEach(this.visible(), (it: ProbeItem) => {
            ListItem() {
              ProbeRow({ item: it, onRun: (id: string): void => { this.runOne(id); } })
            }
          }, (it: ProbeItem) => it.id)
        }
        .layoutWeight(6)
        .width('100%')
        .padding({ left: 8, right: 8 })
      }

      Divider().color('#E0E0E0')

      Scroll() {
        Text(this.logs.join('\n'))
          .fontSize(9)
          .fontColor('#212121')
          .width('100%')
          .padding(6)
      }
      .layoutWeight(4)
      .width('100%')
      .align(Alignment.TopStart)
      .backgroundColor('#FAFAFA')
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Color.White)
    .padding({ top: this.ui.insetTop, bottom: this.ui.insetBottom })
  }
}

@Component
struct ProbeRow {
  @ObjectLink item: ProbeItem;
  onRun: (id: string) => void = (id: string): void => {};

  private color(): ResourceColor {
    const s: string = this.item.status;
    if (s === ST_PASS) {
      return '#2E7D32';
    }
    if (s === ST_FAIL) {
      return '#C62828';
    }
    if (s === ST_WARN) {
      return '#EF6C00';
    }
    if (s === ST_RUN) {
      return '#1565C0';
    }
    return '#616161';
  }

  build() {
    Column({ space: 2 }) {
      Row() {
        Text(this.item.title)
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .layoutWeight(1)
        if (this.item.slow) {
          Text('慢')
            .fontSize(9)
            .fontColor('#EF6C00')
            .backgroundColor('#FFF1E0')
            .padding({ left: 4, right: 4, top: 1, bottom: 1 })
            .borderRadius(3)
            .margin({ right: 6 })
        }
        if (this.item.solo) {
          Text('单跑')
            .fontSize(9)
            .fontColor('#616161')
            .backgroundColor('#EFEFEF')
            .padding({ left: 4, right: 4, top: 1, bottom: 1 })
            .borderRadius(3)
            .margin({ right: 6 })
        }
        Text(this.item.status)
          .fontSize(10)
          .fontColor(this.color())
          .margin({ right: 6 })
        Button('跑')
          .fontSize(11)
          .height(26)
          .padding({ left: 10, right: 10 })
          .onClick((): void => {
            this.onRun(this.item.id);
          })
      }
      .width('100%')

      Text(this.item.hint)
        .fontSize(9)
        .fontColor('#8A8A8A')
        .width('100%')

      if (this.item.result.length > 0) {
        Text(this.item.result)
          .fontSize(10)
          .fontColor(this.color())
          .width('100%')
      }
      if (this.item.detail.length > 0) {
        Text(this.item.detail)
          .fontSize(9)
          .fontColor('#424242')
          .width('100%')
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding(7)
    .borderRadius(5)
    .backgroundColor('#F7F7F7')
  }
}
