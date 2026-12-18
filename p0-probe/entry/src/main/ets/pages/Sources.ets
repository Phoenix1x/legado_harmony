/**
 * 书源页。
 *
 * ## 为什么必须有这一页
 *
 * 在这之前，装书源的唯一方式是进「调试」跑探针 35——对外部用户等于没有入口。
 * 书架空 → 去搜索 → 「没有可用书源」→ 死路。这一页补上这条路：
 *
 * ```
 * 书架 → 书源 → 添加（粘贴 JSON / 订阅链接 / 本地文件）→ 回搜索
 * ```
 *
 * ## 三种导入方式为什么是「粘贴 / 订阅 / 本地文件」
 *
 * - **粘贴**：legado 用户手里最常见的就是一段书源 JSON，或从别人那抄来的一段；
 * - **订阅**：legado 的订阅本质就是一个返回书源数组的 URL，拉回来走同一套解析；
 * - **本地文件**：从系统文件选择器挑一个 JSON，不申请存储权限。
 *
 * 仓库不内置真实书源：书源内容由用户自行导入。
 *
 * ## 2026-11 性能改造（这就是「点一下卡半天」的根因）
 *
 * 有 400+ 书源的用户在这一页会遇到三个叠加的平方级开销：
 *
 * | 旧实现 | 后果 | 现在 |
 * |---|---|---|
 * | `List + ForEach` 全量建节点 | 458 行、每行 4 个 Text + 开关，首屏要几秒 | `LazyForEach` 只建视口内的 |
 * | `SELECT *` 连 4 个大规则列一起读 | 1~3 MB 字符串穿过 native → ArkTS | `listSourcesBrief` 只读列表要的列（规则正文按需再取） |
 * | 每收到一个源的体检结果就 `checkedVersion++` | 整表 key 重算 + 全行重渲染，n 个源 → O(n²) | 只 `notifyDataChange(该行)` |
 * | `garbage()` 在 build 里被调 3 次 | 每次重渲染都全表扫 | 增量维护 `garbageCount` |
 *
 * ## 关键约束
 *
 * - 列表里的开关/删除是**即时生效**的：改完直接落库并重排列表，不给「保存」按钮。
 * - `bindSheet` 里 `Row.onClick` 不触发（见 AGENTS.md §5），所以弹窗内的
 *   可点元素一律用 `Text.onClick`，不要用 `Row`。
 * - 删书源会**连带删掉该源下的书**，所以先查数量再弹确认框，不写模糊的「相关数据」。
 */

import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Db } from 'appcore';
import { BookSource, SourceBrief } from 'appcore';
import { BookService } from 'appcore';
import { SourceService, ImportResult } from 'appcore';
import { SourceCheck, CheckResult } from 'appcore';
import { MultiSearch, SourceOutcome } from 'appcore';
import { JsEngine } from 'appcore';
import { AppTheme } from 'appcore';
import { CONTENT_MAX_W } from 'appcore';
import {
  darkSignal, insetBottomSignal, insetTopSignal, SignalListener, UiSnapshot
} from 'appcore';
import { AppButton, BTN_FILLED } from 'appcore';
import { EmptyState, SkeletonList } from 'appcore';
import { NoticeBar, NOTICE_INFO, NOTICE_OK, NOTICE_ERR, NOTICE_WARN } from 'appcore';
import { TopBar, TOP_NAV } from 'appcore';
import {
  SourceAddSheet, AddSheetActions, MODE_PASTE
} from 'appcore';
import { ArrayDataSource } from 'appcore';
import { picker } from '@kit.CoreFileKit';
import { FileUri } from 'appcore';

const DOMAIN: number = 0x0F0F;
const TAG: string = 'Sources';

/**
 * 列表行。
 *
 * 把「体检结果」和它的**展示字符串/颜色**一起存在行上，不是懒——是为了
 * 让渲染路径里一次 Map 查找、一次字符串拼接都不做。以前 `checkLabel` /
 * `checkColor` / `checkKey` 每行每次渲染各算一遍，458 行 × 每帧 = 白烧 CPU。
 */
class SourceRow {
  brief: SourceBrief = new SourceBrief();
  /** 体检结果；undefined = 还没跑过 */
  outcome: SourceOutcome | undefined = undefined;
  /** 派生展示字段（结果回来时算一次） */
  checkLabel: string = '';
  checkColor: string = AppTheme.FAINT;
  /** 在当前可见列表里的下标（过滤会重排，所以不能靠数组位置反推） */
  visibleIndex: number = 0;
  /** 在本轮体检源里的下标，-1 = 本轮没参加 */
  checkIdx: number = -1;
}

@Entry
@Component
struct Sources {
  @State ui: UiSnapshot = new UiSnapshot();
  /** 行数 / 启用数 / 垃圾源数：都增量维护，build 里不再遍历 */
  @State rowCount: number = 0;
  @State enabledCount: number = 0;
  @State garbageCount: number = 0;
  /**
   * 过滤后可见的行数。
   *
   * ⚠️ 必须是 `@State`。`viewRows` 是普通字段，用它做「空态 / 列表」的分支条件
   * 会出现「筛出 2 个」和「没有匹配的书源」同时显示——`keyword` 的 @State 变化
   * 触发的那次重建读到的是 applyFilter 之前的值，而 applyFilter 之后
   * 没有别的 @State 再变一次，界面就停在空态了。
   */
  @State visibleCount: number = 0;
  @State loading: boolean = true;
  @State errMsg: string = '';
  @State notice: string = '';
  @State noticeType: string = NOTICE_INFO;
  /** 添加面板 */
  @State showAdd: boolean = false;
  @State addMode: number = MODE_PASTE;
  @State rawJson: string = '';
  @State subUrl: string = '';
  /** 导入/拉取进行中，防重复点 */
  @State busy: boolean = false;
  /** 本地过滤（书源多了以后靠翻列表找源不现实） */
  @State keyword: string = '';

  /** 书源体检（对齐 legado 的「校验书源」） */
  @State checking: boolean = false;
  @State checkText: string = '';
  @State checkDone: number = 0;
  @State checkTotal: number = 0;
  @State goodCount: number = 0;
  @State zeroCount: number = 0;
  @State badCount: number = 0;

  /** 全量行（未过滤） */
  private allRows: SourceRow[] = [];
  /** 过滤后的行（= 当前列表顺序） */
  private viewRows: SourceRow[] = [];
  /** 本轮体检的源（下标与 SearchBatch.index 对齐） */
  private checkTargets: BookSource[] = [];
  /** 本轮体检下标 → 行 */
  private checkRows: SourceRow[] = [];
  private data: ArrayDataSource<SourceRow> = new ArrayDataSource<SourceRow>();

  /** 「添加书源」面板的动作接线。UI 在 components/SourceAddSheet.ets */
  private addActions: AddSheetActions = new AddSheetActions();

  private onDark: SignalListener<boolean> = (v: boolean): void => { this.ui.dark = v; };
  private onInTop: SignalListener<number> = (v: number): void => { this.ui.insetTop = v; };
  private onInBot: SignalListener<number> = (v: number): void => { this.ui.insetBottom = v; };

  aboutToAppear(): void {
    darkSignal.bind(this.onDark);
    insetTopSignal.bind(this.onInTop);
    insetBottomSignal.bind(this.onInBot);
    this.bindAddActions();
    this.reload();
  }

  aboutToDisappear(): void {
    darkSignal.unbind(this.onDark);
    insetTopSignal.unbind(this.onInTop);
    insetBottomSignal.unbind(this.onInBot);
    // 体检是几百个源的并发抓取，离开页面后没人看结果、还要占引擎队列
    if (this.checking) {
      SourceCheck.cancel();
    }
  }

  /**
   * 面板动作接线。
   *
   * 集中在一处绑定，免得 `addSheet()` 那个 builder 里堆 8 段 lambda。
   */
  private bindAddActions(): void {
    const a: AddSheetActions = this.addActions;
    a.onClose = (): void => { this.showAdd = false; };
    a.onMode = (m: number): void => { this.addMode = m; this.notice = ''; };
    a.onRawChange = (v: string): void => { this.rawJson = v; };
    a.onSubChange = (v: string): void => { this.subUrl = v; };
    a.onImportJson = (): void => { this.importJsonAction(); };
    a.onImportUrl = (): void => { this.importUrlAction(); };
    a.onPickFile = (): void => { this.importFileAction(); };
  }

  // ============================ 列表 ============================

  /**
   * 重读书源列表。
   *
   * 只查**轻量列**（见 `BookService.listSourcesBrief`）；规则正文等用户
   * 点体检/搜索时再读。行对象复用：同一个 id 的行保留原体检结果，
   * 避免「刷新一下体检结果全没了」。
   */
  private async reload(): Promise<void> {
    this.loading = true;
    this.errMsg = '';
    try {
      await Db.get().init(getContext(this) as common.UIAbilityContext);
      const briefs: SourceBrief[] = await BookService.listSourcesBrief();
      const old: Map<number, SourceRow> = new Map<number, SourceRow>();
      for (let i = 0; i < this.allRows.length; i++) {
        old.set(this.allRows[i].brief.id, this.allRows[i]);
      }
      const rows: SourceRow[] = [];
      let enabled: number = 0;
      for (let i = 0; i < briefs.length; i++) {
        let row: SourceRow | undefined = old.get(briefs[i].id);
        if (row === undefined) {
          row = new SourceRow();
        }
        row.brief = briefs[i];
        if (briefs[i].enabled) {
          enabled++;
        }
        rows.push(row);
      }
      this.allRows = rows;
      this.enabledCount = enabled;
      this.applyFilter();
      this.refreshCheckTotals();
    } catch (e) {
      this.errMsg = '读取书源失败: ' + (e as Error).message;
      hilog.error(DOMAIN, TAG, '读取书源失败: %{public}s', (e as Error).message);
    }
    this.loading = false;
  }

  /**
   * 按**现存的**体检结果重算汇总。
   *
   * 删除源之后旧的「可用 0 · 失败 300」还会挂在顶上，看着像刚体检完——
   * 统计必须跟着数据走。行被删掉，它的结果自然就不算数了。
   */
  private refreshCheckTotals(): void {
    let good: number = 0;
    let zero: number = 0;
    let bad: number = 0;
    let done: number = 0;
    for (let i = 0; i < this.allRows.length; i++) {
      const o: SourceOutcome | undefined = this.allRows[i].outcome;
      if (o === undefined) {
        continue;
      }
      done++;
      if (o.count > 0) {
        good++;
      } else if (o.reachable) {
        zero++;
      } else {
        bad++;
      }
    }
    this.goodCount = good;
    this.zeroCount = zero;
    this.badCount = bad;
    if (!this.checking) {
      this.checkTotal = done;
    }
  }

  /** 按关键字过滤并重建可见列表 + 数据源 */
  private applyFilter(): void {
    const k: string = this.keyword.trim().toLowerCase();
    const view: SourceRow[] = [];
    for (let i = 0; i < this.allRows.length; i++) {
      const r: SourceRow = this.allRows[i];
      if (k.length === 0
        || r.brief.name.toLowerCase().indexOf(k) >= 0
        || r.brief.url.toLowerCase().indexOf(k) >= 0) {
        r.visibleIndex = view.length;
        view.push(r);
      }
    }
    this.viewRows = view;
    this.rowCount = this.allRows.length;
    this.visibleCount = view.length;
    this.data.reset(view);
    // 可见集合变了，垃圾源统计/按钮文案要跟着走（否则会「看不见也算」）
    this.recomputeGarbage();
  }

  /**
   * 增量重算垃圾源数（只在结果变化/列表变化时调，不进 build）。
   *
   * 只统计**当前可见**的源：体检也只跑可见的，两边口径必须一致，
   * 否则会出现「过滤到 300 个压测源，点删除却连看不见的源一起删」。
   */
  private recomputeGarbage(): void {
    let n: number = 0;
    for (let i = 0; i < this.viewRows.length; i++) {
      const o: SourceOutcome | undefined = this.viewRows[i].outcome;
      if (o !== undefined && SourceCheck.isGarbage(o)) {
        n++;
      }
    }
    this.garbageCount = n;
  }

  /** 一行元信息：能搜/不能搜、有没有发现页、是否停用 */
  private metaText(r: SourceRow): string {
    const parts: string[] = [];
    parts.push(r.brief.searchable ? '可搜索' : '无搜索规则');
    if (r.brief.hasExplore) {
      parts.push('发现页');
    }
    if (!r.brief.enabled) {
      parts.push('已停用');
    }
    return parts.join(' · ');
  }

  /**
   * 只通知「确实还在列表那个位置」的行。
   *
   * 体检是异步的：结果回来时用户可能已经改了过滤条件，`visibleIndex` 就过期了。
   * 直接 `notifyAt(旧下标)` 会把**别的行**刷一遍（不会显示错数据，但白刷，
   * 而且看着像列表在抽动）。位置对不上就跳过，等下次过滤重建时自然带上新状态。
   */
  private notifyRow(row: SourceRow): void {
    const i: number = row.visibleIndex;
    if (i >= 0 && i < this.viewRows.length && this.viewRows[i] === row) {
      this.data.notifyAt(i);
    }
  }

  private async toggle(r: SourceRow, on: boolean): Promise<void> {
    try {
      await BookService.setSourceEnabled(r.brief.id, on);
      r.brief.enabled = on;
      this.enabledCount += on ? 1 : -1;
      // 只刷这一行：以前是整表换数组，458 行全部重建
      this.notifyRow(r);
      this.notice = '「' + r.brief.name + '」' + (on ? '已启用' : '已停用');
      this.noticeType = NOTICE_OK;
    } catch (e) {
      this.notice = '切换失败: ' + (e as Error).message;
      this.noticeType = NOTICE_ERR;
      // 开关控件已经拨过去了，落库失败要把行重建回真实状态
      this.notifyRow(r);
    }
  }

  /** 删之前先查连带书数，确认框里写清楚，不用「相关数据」这种模糊话 */
  private confirmDelete(r: SourceRow): void {
    BookService.countBooksBySource(r.brief.id).then((n: number) => {
      AlertDialog.show({
        title: '删除书源',
        message: '「' + r.brief.name + '」'
          + (n > 0 ? '及其书架上的 ' + n + ' 本书' : '')
          + '都会移除，无法恢复。',
        autoCancel: true,
        primaryButton: {
          value: '取消',
          action: (): void => {}
        },
        secondaryButton: {
          value: '删除',
          fontColor: AppTheme.DANGER,
          action: (): void => {
            this.doDelete(r);
          }
        }
      });
    }).catch((e: Object) => {
      this.notice = '查询失败: ' + (e as Error).message;
      this.noticeType = NOTICE_ERR;
    });
  }

  private async doDelete(r: SourceRow): Promise<void> {
    try {
      const n: number = await BookService.deleteSource(r.brief.id);
      await this.reload();
      this.notice = '已删除「' + r.brief.name + '」' + (n > 0 ? '，连带 ' + n + ' 本书' : '');
      this.noticeType = NOTICE_OK;
    } catch (e) {
      this.notice = '删除失败: ' + (e as Error).message;
      this.noticeType = NOTICE_ERR;
    }
  }

  // ============================ 书源体检 ============================

  /**
   * 体检：对齐 legado「校验书源」——用固定关键词跑一次搜索，
   * 把「能搜到 / 0 条 / 连不上」分开，供批量清理。
   *
   * 只体检**当前可见**的源（用户过滤了就只跑过滤出来的），
   * 每回来一个结果只刷新它那一行。
   */
  private async startCheck(): Promise<void> {
    if (this.checking) {
      SourceCheck.cancel();
      this.notice = '正在停止体检：已跑完的源保留结果…';
      this.noticeType = NOTICE_INFO;
      return;
    }
    if (this.viewRows.length === 0) {
      return;
    }
    this.checking = true;
    this.notice = '';
    this.errMsg = '';
    this.goodCount = 0;
    this.zeroCount = 0;
    this.badCount = 0;
    this.checkDone = 0;
    this.checkTotal = this.viewRows.length;
    this.checkText = '准备体检…';
    // 清掉旧的体检结果（只清要参加的这一批）
    for (let i = 0; i < this.viewRows.length; i++) {
      const r: SourceRow = this.viewRows[i];
      r.outcome = undefined;
      r.checkLabel = '';
      r.checkColor = AppTheme.FAINT;
      r.checkIdx = -1;
    }
    // 几百行逐条 notifyAt 就是几百次列表变更；这里要的本来就是「整表重画」，
    // 走一次 applyFilter（一次 onDataReloaded）更省，顺带把垃圾源数也重算了
    this.applyFilter();
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      // 体检要跑规则，必须先有引擎。预热通常已经完成，这里兜底（幂等）。
      await JsEngine.get().init(ctx);
      this.checkText = '读取书源规则…';
      const all: BookSource[] = await BookService.listSourcesAll();
      const byId: Map<number, BookSource> = new Map<number, BookSource>();
      for (let i = 0; i < all.length; i++) {
        byId.set(all[i].id, all[i]);
      }
      this.checkTargets = [];
      this.checkRows = [];
      for (let i = 0; i < this.viewRows.length; i++) {
        const r: SourceRow = this.viewRows[i];
        const s: BookSource | undefined = byId.get(r.brief.id);
        if (s === undefined) {
          continue;
        }
        r.checkIdx = this.checkTargets.length;
        this.checkTargets.push(s);
        this.checkRows.push(r);
      }
      this.checkTotal = this.checkTargets.length;
      this.checkText = '体检中 0/' + this.checkTotal;

      await SourceCheck.run(this.checkTargets,
        (r: CheckResult): void => {
          this.checkDone = r.done;
          this.checkText = r.text();
        },
        (o: SourceOutcome): void => {
          this.onOutcome(o);
        });
      if (MultiSearch.isRunning()) {
        // 本轮被别的搜索挤掉了（用户切到搜索页/换源页时后发的那轮接管了引擎）。
        // 这时报「体检完成」是错的，会让人以为剩下的源都正常。
        this.notice = '体检被打断（另一轮搜索接管了引擎）：已跑完 '
          + this.checkDone + '/' + this.checkTotal;
        this.noticeType = NOTICE_WARN;
      } else {
        this.notice = '体检完成：可用 ' + this.goodCount + ' · 0 条 '
          + this.zeroCount + ' · 失败 ' + this.badCount;
        this.noticeType = NOTICE_OK;
      }
    } catch (e) {
      this.notice = '体检失败: ' + (e as Error).message;
      this.noticeType = NOTICE_ERR;
    }
    this.checking = false;
  }

  /** 一个源的体检结果回来：只刷新它那一行 */
  private onOutcome(o: SourceOutcome): void {
    const row: SourceRow | undefined = (o.index >= 0 && o.index < this.checkRows.length)
      ? this.checkRows[o.index] : undefined;
    if (row === undefined) {
      return;
    }
    row.outcome = o;
    if (o.count > 0) {
      row.checkLabel = '✓ ' + o.count + ' 条 · ' + o.ms + 'ms';
      row.checkColor = AppTheme.SUCCESS;
      this.goodCount++;
    } else if (o.reachable) {
      row.checkLabel = '0 条 · ' + o.ms + 'ms';
      row.checkColor = AppTheme.WARN;
      this.zeroCount++;
    } else {
      row.checkLabel = '失败' + (o.message.length > 0 ? '（' + o.message + '）' : '');
      row.checkColor = AppTheme.DANGER;
      this.badCount++;
    }
    if (SourceCheck.isGarbage(o)) {
      this.garbageCount++;
    }
    this.notifyRow(row);
  }

  /** 垃圾源：连不上，或能连上但 0 条。**只取当前可见的行** */
  private garbageRows(): SourceRow[] {
    const out: SourceRow[] = [];
    for (let i = 0; i < this.viewRows.length; i++) {
      const o: SourceOutcome | undefined = this.viewRows[i].outcome;
      if (o !== undefined && SourceCheck.isGarbage(o)) {
        out.push(this.viewRows[i]);
      }
    }
    return out;
  }

  private async disableGarbage(): Promise<void> {
    const list: SourceRow[] = this.garbageRows();
    if (list.length === 0) {
      return;
    }
    // 一条 `UPDATE ... WHERE id IN (...)` 搞定几百个源：
    // 逐条 await 的话，300 个垃圾源就是 300 次往返，按钮按下去像没反应
    const ids: number[] = [];
    for (let i = 0; i < list.length; i++) {
      if (list[i].brief.enabled) {
        ids.push(list[i].brief.id);
      }
    }
    try {
      await BookService.setSourcesEnabled(ids, false);
      for (let i = 0; i < list.length; i++) {
        if (list[i].brief.enabled) {
          list[i].brief.enabled = false;
          this.enabledCount--;
        }
      }
      // 一次重载可见列表（LazyForEach 只重建视口内的行）
      this.applyFilter();
      this.notice = '已停用 ' + list.length + ' 个垃圾源（随时可以重新启用）';
      this.noticeType = NOTICE_OK;
    } catch (e) {
      this.notice = '停用失败: ' + (e as Error).message;
      this.noticeType = NOTICE_ERR;
    }
  }

  private confirmDeleteGarbage(): void {
    const list: SourceRow[] = this.garbageRows();
    if (list.length === 0) {
      return;
    }
    AlertDialog.show({
      title: '删除垃圾书源',
      message: '将删除 ' + list.length + ' 个「搜不到 / 连不上」的书源，'
        + '其书架里的书会一并移除，无法恢复。',
      autoCancel: true,
      primaryButton: {
        value: '取消',
        action: (): void => {}
      },
      secondaryButton: {
        value: '删除',
        fontColor: AppTheme.DANGER,
        action: (): void => { this.deleteGarbage(list); }
      }
    });
  }

  private async deleteGarbage(list: SourceRow[]): Promise<void> {
    let ok: number = 0;
    this.notice = '正在删除 0/' + list.length + '…';
    this.noticeType = NOTICE_INFO;
    for (let i = 0; i < list.length; i++) {
      try {
        await BookService.deleteSource(list[i].brief.id);
        ok++;
      } catch (e) {
        // 单个失败不影响其余
      }
      // 每 20 个刷一次进度：几百个源删起来是几秒级，没有反馈像卡死
      if (i % 20 === 19) {
        this.notice = '正在删除 ' + (i + 1) + '/' + list.length + '…';
      }
    }
    await this.reload();
    this.notice = '已删除 ' + ok + ' 个垃圾书源';
    this.noticeType = NOTICE_OK;
  }

  // ============================ 添加面板 ============================

  private openAdd(): void {
    this.addMode = MODE_PASTE;
    this.rawJson = '';
    this.subUrl = '';
    this.notice = '';
    this.showAdd = true;
  }

  private async importJsonAction(): Promise<void> {
    if (this.busy) {
      return;
    }
    if (this.rawJson.trim().length === 0) {
      this.notice = '先粘贴书源 JSON';
      this.noticeType = NOTICE_WARN;
      return;
    }
    this.busy = true;
    this.notice = '导入中…';
    this.noticeType = NOTICE_INFO;
    try {
      await this.afterImport(await SourceService.importJson(this.rawJson));
    } catch (e) {
      this.notice = '导入失败: ' + (e as Error).message;
      this.noticeType = NOTICE_ERR;
    }
    this.busy = false;
  }

  private async importUrlAction(): Promise<void> {
    if (this.busy) {
      return;
    }
    if (this.subUrl.trim().length === 0) {
      this.notice = '先填订阅链接';
      this.noticeType = NOTICE_WARN;
      return;
    }
    this.busy = true;
    this.notice = '拉取中…';
    this.noticeType = NOTICE_INFO;
    try {
      await this.afterImport(await SourceService.importFromUrl(this.subUrl));
    } catch (e) {
      this.notice = '拉取失败: ' + (e as Error).message;
      this.noticeType = NOTICE_ERR;
    }
    this.busy = false;
  }

  /**
   * 从本地 JSON 文件导入书源。
   *
   * ## 为什么用系统文件选择器，而不是申请存储权限
   *
   * `ohos.permission.READ_MEDIA` / `WRITE_MEDIA` 这类权限在新版本上要么是
   * 受限权限、要么只管媒体库，读不了用户随手丢在「下载」里的书源文件。
   * `DocumentViewPicker` 由用户在系统 UI 里选中文件后**按需授权**，
   * App 只拿到那一个 URI 的临时读权限，零权限声明，也不用管沙箱路径。
   *
   * 选完直接读文本 → 走和「粘贴 JSON」完全相同的 `SourceService.importJson`，
   * 所以文件里是单个对象、数组、`{"bookSources":[…]}` 都能吃。
   */
  private async importFileAction(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.notice = '选择文件…';
    this.noticeType = NOTICE_INFO;
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const p: picker.DocumentViewPicker = new picker.DocumentViewPicker(ctx);
      const opt: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 1;
      const uris: string[] = await p.select(opt);
      if (uris.length === 0) {
        // 用户取消：什么都不做，别把「取消」显示成失败
        this.notice = '';
        this.busy = false;
        return;
      }
      const text: string = FileUri.readText(uris[0]);
      if (text.trim().length === 0) {
        this.notice = '文件是空的';
        this.noticeType = NOTICE_WARN;
        this.busy = false;
        return;
      }
      this.notice = '导入中…';
      this.noticeType = NOTICE_INFO;
      // 顺带把内容填进粘贴框，失败时用户能直接看到/改文件里的原文
      this.rawJson = text;
      await this.afterImport(await SourceService.importJson(text));
    } catch (e) {
      this.notice = '读取文件失败: ' + (e as Error).message;
      this.noticeType = NOTICE_ERR;
      hilog.error(DOMAIN, TAG, '文件导入失败: %{public}s', (e as Error).message);
    }
    this.busy = false;
  }

  /** 导入成功就关面板并刷新列表；失败留在面板里显示原因 */
  private async afterImport(r: ImportResult): Promise<void> {
    const msg: string = r.summary();
    if (r.ok()) {
      this.showAdd = false;
      await this.reload();
      this.notice = '导入完成：' + msg;
      this.noticeType = NOTICE_OK;
    } else {
      this.notice = '没有导入任何书源：' + msg;
      this.noticeType = NOTICE_WARN;
    }
  }

  // ============================ UI ============================

  /** 「添加书源」面板。UI 在 components/SourceAddSheet.ets，这里只做接线 */
  @Builder
  addSheet() {
    SourceAddSheet({
      mode: this.addMode,
      rawJson: this.rawJson,
      subUrl: this.subUrl,
      busy: this.busy,
      notice: this.notice,
      actions: this.addActions
    })
  }

  @Builder
  topTrailing() {
    Row() {
      // 体检：对齐 legado「校验书源」，找出搜不到/连不上的垃圾源
      Text(this.checking ? '停止' : '体检')
        .fontSize(12)
        .fontColor(this.checking ? AppTheme.DANGER : AppTheme.ACCENT)
        .height(44)
        .padding({ left: 8, right: 10 })
        .textAlign(TextAlign.Center)
        .stateStyles({
          pressed: {
            .opacity(0.55)
          }
        })
        .onClick(() => { this.startCheck(); })

      AppButton({
        label: '添加',
        variant: BTN_FILLED,
        h: 32,
        fs: 13,
        w: 72,
        onTap: (): void => { this.openAdd(); }
      })
    }
  }

  /** 一行书源 */
  @Builder
  rowView(r: SourceRow) {
    Row({ space: 8 }) {
      Column({ space: 4 }) {
        Text(r.brief.name)
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(r.brief.enabled ? AppTheme.TEXT : AppTheme.FAINT)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
        Text(r.brief.url)
          .fontSize(11)
          .fontColor(AppTheme.FAINT)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
        Text(this.metaText(r))
          .fontSize(11)
          .fontColor(r.brief.enabled ? AppTheme.ACCENT : AppTheme.FAINT)
          .width('100%')
        if (r.outcome !== undefined) {
          Text(r.checkLabel)
            .fontSize(11)
            .fontColor(r.checkColor)
            .width('100%')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Toggle({ type: ToggleType.Switch, isOn: r.brief.enabled })
        .selectedColor(AppTheme.ACCENT)
        .onChange((on: boolean) => { this.toggle(r, on); })

      Text('删除')
        .fontSize(12)
        .fontColor(AppTheme.DANGER)
        .padding({ left: 6, right: 0, top: 10, bottom: 10 })
        .onClick(() => { this.confirmDelete(r); })
    }
    .width('100%')
    .padding(14)
    .backgroundColor(AppTheme.CARD)
    .borderRadius(AppTheme.R_CARD)
  }

  /**
   * 页面主体。抽成 @Builder 是为了深浅色切换时整棵重建（见 build）。
   */
  @Builder
  pageBody() {
    Column() {
      // ---- 顶栏 ----
      TopBar({
        variant: TOP_NAV,
        title: '书源',
        subtitle: this.loading
          ? '读取中…'
          : (this.rowCount + ' 个 · 已启用 ' + this.enabledCount)
      }) {
        this.topTrailing()
      }

      // ---- 提示条 ----
      if (this.notice.length > 0) {
        NoticeBar({
          text: this.notice,
          type: this.noticeType,
          onDismiss: (): void => { this.notice = ''; }
        })
        .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, top: 10, bottom: 2 })
      }

      // ---- 过滤 + 说明 ----
      if (this.rowCount > 0) {
        Row({ space: 8 }) {
          TextInput({ placeholder: '搜书源名或域名', text: this.keyword })
            .layoutWeight(1)
            .height(36)
            .fontSize(13)
            .fontColor(AppTheme.TEXT)
            .placeholderColor(AppTheme.FAINT)
            .backgroundColor(AppTheme.CARD)
            .borderRadius(9)
            .padding({ left: 12, right: 12 })
            .onChange((v: string) => {
              this.keyword = v;
              this.applyFilter();
            })
          if (this.keyword.length > 0) {
            Text('清空')
              .fontSize(12)
              .fontColor(AppTheme.ACCENT)
              .height(36)
              .padding({ left: 6, right: 6 })
              .onClick(() => {
                this.keyword = '';
                this.applyFilter();
              })
          }
        }
        .width('100%')
        .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, top: 10, bottom: 4 })

        Text(this.keyword.length > 0
          ? ('筛出 ' + this.rowCount + ' 个里的 ' + this.visibleCount + ' 个')
          : '停用的书源不会出现在搜索里；导入同 URL 会覆盖原书源。')
          .fontSize(11)
          .fontColor(AppTheme.FAINT)
          .width('100%')
          .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, bottom: 8 })
      }

      // ---- 体检状态 / 垃圾源清理 ----
      if (this.checking || this.checkTotal > 0) {
        Column({ space: 6 }) {
          Row() {
            Text(this.checking ? this.checkText
              : ('体检完成：可用 ' + this.goodCount + ' · 0 条 ' + this.zeroCount
                + ' · 失败 ' + this.badCount))
              .fontSize(12)
              .fontColor(AppTheme.SUB)
              .layoutWeight(1)
              .maxLines(2)
          }
          .width('100%')

          // 进度条：几百个源时「到哪了」比一句文字更能安抚等待
          if (this.checking && this.checkTotal > 0) {
            Stack({ alignContent: Alignment.Start }) {
              Row()
                .width('100%')
                .height(3)
                .backgroundColor(AppTheme.LINE)
                .borderRadius(2)
              Row()
                .width(Math.round(Math.min(100, this.checkDone * 100 / this.checkTotal)) + '%')
                .height(3)
                .backgroundColor(AppTheme.ACCENT)
                .borderRadius(2)
            }
            .width('100%')
          }

          if (!this.checking && this.garbageCount > 0) {
            Row({ space: 10 }) {
              Text('停用垃圾源 (' + this.garbageCount + ')')
                .fontSize(12)
                .fontColor(AppTheme.TEXT)
                .height(30)
                .layoutWeight(1)
                .textAlign(TextAlign.Center)
                .backgroundColor(AppTheme.CARD)
                .borderRadius(15)
                .border({ width: 1, color: AppTheme.LINE })
                .onClick(() => { this.disableGarbage(); })

              Text('删除垃圾源 (' + this.garbageCount + ')')
                .fontSize(12)
                .fontColor(AppTheme.DANGER)
                .height(30)
                .layoutWeight(1)
                .textAlign(TextAlign.Center)
                .backgroundColor(AppTheme.DANGER_SOFT)
                .borderRadius(15)
                .onClick(() => { this.confirmDeleteGarbage(); })
            }
            .width('100%')
          }
        }
        .width('100%')
        .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, bottom: 8 })
      }

      // ---- 列表 ----
      if (this.loading) {
        SkeletonList({ count: 4, withCover: false })
          .layoutWeight(1)
      } else if (this.errMsg.length > 0) {
        EmptyState({
          title: '书源读不出来',
          desc: this.errMsg,
          actionLabel: '重试',
          isError: true,
          onAction: (): void => { this.reload(); }
        })
          .layoutWeight(1)
      } else if (this.rowCount === 0) {
        EmptyState({
          title: '还没有书源',
          desc: '书源决定从哪里搜书。可以粘贴 legado 书源的 JSON、粘贴订阅链接，或从本地 JSON 文件导入。',
          actionLabel: '添加书源',
          onAction: (): void => { this.openAdd(); },
        })
          .layoutWeight(1)
      } else if (this.visibleCount === 0) {
        EmptyState({
          title: '没有匹配的书源',
          desc: '「' + this.keyword + '」在书源名和域名里都没找到。',
          actionLabel: '清空筛选',
          onAction: (): void => {
            this.keyword = '';
            this.applyFilter();
          }
        })
          .layoutWeight(1)
      } else {
        List({ space: AppTheme.GAP }) {
          // LazyForEach：只建视口内的行。458 个源用 ForEach 会一次建 458 行
          LazyForEach(this.data, (r: SourceRow) => {
            ListItem() {
              this.rowView(r)
            }
          }, (r: SourceRow) => String(r.brief.id) + '_' + (r.brief.enabled ? '1' : '0'))
        }
        .layoutWeight(1)
        .width('100%')
        .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, bottom: 16 })
        // 阔折叠/平板：列表限宽居中
        .constraintSize({ maxWidth: CONTENT_MAX_W })
        .scrollBar(BarState.Off)
        .cachedCount(6)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(AppTheme.BG)
    // 沉浸式：背景铺满，内容避开状态栏与手势条
    .padding({ top: this.ui.insetTop, bottom: this.ui.insetBottom })
    .bindSheet($$this.showAdd, this.addSheet(), {
      height: SheetSize.FIT_CONTENT,
      dragBar: true,
      showClose: false,
      preferType: SheetType.BOTTOM,
      backgroundColor: AppTheme.CARD,
      onDisappear: (): void => {
        this.showAdd = false;
      }
    })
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
  }
}
