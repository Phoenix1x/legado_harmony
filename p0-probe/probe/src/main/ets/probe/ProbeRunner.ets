/**
 * 探针调度：把「一项验证」封装成一个可独立执行、独立判定的单元。
 *
 * 判定原则：
 * - PASS 只给到「有正向证据」的项（回调到达、字节数>0、时间戳连续）；
 * - WARN 用于「系统受理了但未证明业务成立」；
 * - FAIL 必须带错误码，不接受「大概不行」。
 *
 * ## 2026-12-11 精简：只留平台能力项
 *
 * 纯逻辑探针已全部迁 hypium 单元测试（entry/src/ohosTest/ets/test/）：
 * 规则引擎 L1/L2/L3、正文/目录分页、exploreUrl、编码、P0 缺口、阅读窗口不变式、
 * DB CRUD/联查/持久化。它们本来就不需要设备，用探针测等于把一条断言
 * 变成一次人工流程（理由见 AGENTS.md §2.1b 与 §4.1）。
 *
 * 留在这里的 15 项都是单测做不了的：
 *   0 设备环境 / 1-2 真实网络 / 3-6 TTS 引擎 / 7-9 后台任务与 AVSession /
 *   10 native JSVM / 11 Worker 引擎门面（离线解析） /
 *   13-14 测试夹具 / 15 TTS 自渲染链路。
 *
 * 公开版本不携带真实书源，原来的 12「真实书源业务闭环」已移除。
 *
 * 已删除的一次性 gate 探针（30 分钟长跑 / 引擎回收 / 内存分项 / 多 Worker 崩溃 /
 * 媒体卡片实验）结论都在 AGENTS.md §9 与 docs/p0-verification-log.md 里，不再重复跑。
 */

import { common } from '@kit.AbilityKit';
import {
  ProbeItem, ST_FAIL, ST_PASS, ST_RUN, ST_WARN, LogBus, elapsed, fmtErr, buildReport, writeReport
} from './ProbeCore';
import { TtsBox, TtsStats } from './TtsProbe';
import { SysBox } from './SysProbe';
import { JsvmProbe } from './JsvmProbe';
import { EngineProbe } from './EngineProbe';
import { TtsSelfRenderProbe } from './TtsSelfRenderProbe';
import { FixtureProbe } from './FixtureProbe';
import { TtsSeqProbe } from './TtsSeqProbe';

export class Outcome {
  status: string;
  msg: string;
  detail: string;

  constructor(status: string, msg: string, detail: string) {
    this.status = status;
    this.msg = msg;
    this.detail = detail;
  }
}

/** 探针清单。顺序 = 执行顺序，按「先便宜后昂贵」排。 */
export function buildProbes(): ProbeItem[] {
  const list: ProbeItem[] = [];
  list.push(new ProbeItem('env', '0. 设备环境', '型号 / API / 是否模拟器'));
  list.push(new ProbeItem('http-async', '1. 异步 HTTP 对照', '证明网络本身通'));
  list.push(new ProbeItem('http-sync', '2. requestSync 同步 HTTP', 'API 26 新增，阻塞主线程'));
  list.push(new ProbeItem('tts-create', '3. createEngine', 'zh-CN / person 13 / isBackStage'));
  list.push(new ProbeItem('tts-speak', '4. speak 短文本', 'onStart/onComplete 是否到齐'));
  list.push(new ProbeItem('tts-playtype0', '5. playType=0 取音频流', 'onData 是否出 PCM'));
  list.push(new ProbeItem('tts-seq', '6. 分段串行连播', '5 段×60 字，看时间戳连续性'));
  list.push(new ProbeItem('bg-task', '7. 连续任务申请', 'AUDIO_PLAYBACK 是否受理'));
  list.push(new ProbeItem('bg-avsession', '8. AVSession', 'audioPlayback 任务的配套要求'));
  list.push(new ProbeItem('bg-play', '9. ★后台朗读（Gate 2）', '开播→切后台→看是否播完', true));
  list.push(new ProbeItem('jsvm', '10. ★JSVM/V8（Gate 1）', 'V8 能否跑 + JS 同步回调原生'));
  list.push(new ProbeItem('v1-engine', '11. ★JsEngine 门面', '离线搜索解析 + 串行队列'));
  list.push(new ProbeItem('v1-fixture-make', '13. 造测试夹具', '自造书 + 预填缓存，测试不碰用户数据'));
  list.push(new ProbeItem('v1-fixture-clean', '14. 清理测试夹具', '删掉夹具书/章节/正文缓存'));
  list.push(new ProbeItem('tts-self-render', '15. TTS 自渲染链路',
    'playType=0 合成→PCM→自渲染→drain；真暂停/stop/复用五项判定', true, true));
  return list;
}

const HTTP_URL: string = 'https://www.baidu.com';

export class ProbeRunner {
  /** 已就绪的 UIAbilityContext。公开给跨文件调用方读取 */
  static ctx: common.UIAbilityContext | undefined = undefined;
  /** 「全部 / 快速集」的中止标记。当前项跑完就停 */
  private static cancelled: boolean = false;
  /** 每跑完一项回调一次，探针台用它刷新顶部汇总 */
  private static itemDone: ((id: string) => void) | undefined = undefined;

  static setItemDoneHook(fn: (id: string) => void): void {
    ProbeRunner.itemDone = fn;
  }

  static setContext(c: common.UIAbilityContext): void {
    ProbeRunner.ctx = c;
  }

  /**
   * 冒烟集：日常回归只跑这 3 项（实测约 3 秒）。
   *
   * 覆盖「设备环境 → 同步网络 → 离线解析与串行队列」。
   * 真实书源业务闭环需自备书源，不在公开仓库的快速集里。
   * 不放入慢项（分段连播 / 后台朗读 / 自渲染），也不放夹具（改夹具数据要显式点）。
   */
  static smokeIds(): string[] {
    return [
      'env',
      'http-sync',
      'v1-engine'
    ];
  }

  static async runOne(id: string, items: ProbeItem[]): Promise<void> {
    let target: ProbeItem | undefined = undefined;
    for (let i = 0; i < items.length; i++) {
      if (items[i].id === id) {
        target = items[i];
        break;
      }
    }
    if (target === undefined) {
      return;
    }
    target.status = ST_RUN;
    target.result = '运行中…';
    target.detail = '';
    // 清场：上一项可能还有残留播放/挂起钩子，必须先停并清钩子，
    // 否则它的 onComplete 会串到这一项的判定里。
    TtsBox.resetHooks();
    TtsBox.stop();
    const t0: number = elapsed();
    LogBus.section('探针 ' + id + ' 开始');
    try {
      const out: Outcome = await ProbeRunner.dispatch(id, target);
      target.status = out.status;
      target.result = out.msg + '  (' + (elapsed() - t0) + 'ms)';
      target.detail = out.detail;
      LogBus.log('[probe] ' + id + ' => ' + out.status + ' | ' + out.msg);
    } catch (e) {
      const msg: string = fmtErr(e as Object);
      target.status = ST_FAIL;
      target.result = msg;
      target.detail = msg;
      LogBus.log('[probe] ' + id + ' => FAIL | ' + msg);
    }
    const hook: ((id: string) => void) | undefined = ProbeRunner.itemDone;
    if (hook !== undefined) {
      hook(id);
    }
  }

  static async runAll(items: ProbeItem[]): Promise<void> {
    ProbeRunner.cancelled = false;
    let skipped: number = 0;
    for (let i = 0; i < items.length; i++) {
      if (ProbeRunner.cancelled) {
        LogBus.log('[probe] 已停止：跳过剩余 ' + (items.length - i) + ' 项');
        break;
      }
      if (items[i].solo) {
        // 15（TTS 自渲染）独占音频流、且走业务单例 TtsService，
        // 和别的项混跑会互相打断；这类项只能单独点「跑」。
        skipped++;
        LogBus.log('[probe] 跳过单跑项 ' + items[i].id + '（独占音频流，混跑会互相打断）');
        continue;
      }
      await ProbeRunner.runOne(items[i].id, items);
    }
    ProbeRunner.cancelled = false;
    if (skipped > 0) {
      LogBus.log('[probe] 全部探针执行完毕（跳过 ' + skipped + ' 个单跑项）');
    } else {
      LogBus.log('[probe] 全部探针执行完毕');
    }
  }

  /** 只跑指定的一组（冒烟集）。 */
  static async runSet(ids: string[], items: ProbeItem[]): Promise<void> {
    ProbeRunner.cancelled = false;
    for (let i = 0; i < ids.length; i++) {
      if (ProbeRunner.cancelled) {
        LogBus.log('[probe] 已停止：跳过剩余 ' + (ids.length - i) + ' 项');
        break;
      }
      await ProbeRunner.runOne(ids[i], items);
    }
    ProbeRunner.cancelled = false;
    LogBus.log('[probe] 快速集执行完毕');
  }

  /** 请求中止「全部 / 快速集」。当前项会跑完，下一项不再开始 */
  static cancel(): void {
    ProbeRunner.cancelled = true;
    LogBus.log('[probe] 收到停止请求');
  }

  /** 一行汇总，给探针台顶部显示 */
  static summarize(items: ProbeItem[]): string {
    let pass: number = 0;
    let warn: number = 0;
    let fail: number = 0;
    let idle: number = 0;
    for (let i = 0; i < items.length; i++) {
      const s: string = items[i].status;
      if (s === ST_PASS) {
        pass++;
      } else if (s === ST_WARN) {
        warn++;
      } else if (s === ST_FAIL) {
        fail++;
      } else if (s !== ST_RUN) {
        idle++;
      }
    }
    return 'PASS ' + pass + ' · WARN ' + warn + ' · FAIL ' + fail + ' · 未跑 ' + idle;
  }

  /** 取已就绪的 UIAbilityContext。跨文件调用方也走这里 */
  static needCtx(): common.UIAbilityContext {
    const c = ProbeRunner.ctx;
    if (c === undefined) {
      throw new Error('UIAbilityContext 未就绪');
    }
    return c;
  }

  private static async dispatch(id: string, self: ProbeItem): Promise<Outcome> {
    if (id === 'env') {
      const info: string = SysBox.deviceInfo();
      LogBus.log('[env] ' + info);
      return new Outcome(ST_PASS, '已读取设备信息', info);
    }
    if (id === 'http-async') {
      const r: string = await SysBox.httpAsync(HTTP_URL, 5000);
      return new Outcome(ST_PASS, r, '');
    }
    if (id === 'http-sync') {
      const r: string = SysBox.httpSync(HTTP_URL, 5000);
      return new Outcome(ST_PASS, r, '同步接口可用；注意其阻塞语义需评估');
    }
    if (id === 'tts-create') {
      if (TtsBox.isReady()) {
        return new Outcome(ST_PASS, '引擎已存在，复用：' + TtsBox.engineInfo(), '');
      }
      const r: string = await TtsBox.create(true, 13);
      return new Outcome(ST_PASS, r, TtsBox.aliveCheck());
    }
    if (id === 'tts-speak') {
      if (!TtsBox.isReady()) {
        await TtsBox.create(true, 13);
      }
      const text: string = TtsBox.makeText(40, '');
      const st: TtsStats = await TtsBox.speakAndWait(text, 'short-1', -1, 30000);
      return ProbeRunner.judgeSpeak(st, 40);
    }
    if (id === 'tts-playtype0') {
      if (!TtsBox.isReady()) {
        await TtsBox.create(true, 13);
      }
      const text: string = TtsBox.makeText(60, '');
      const st: TtsStats = await TtsBox.speakAndWait(text, 'pt0-1', 0, 30000);
      const detail: string = 'chunks=' + st.chunks + ' bytes=' + st.bytes
        + ' seqHead=' + ProbeRunner.seqHead(st.seqs)
        + ' orderOk=' + st.seqOrderOk()
        + ' synthDone=' + st.synthDone + ' playDone=' + st.playDone
        + ' startLatency=' + st.startLatency() + 'ms'
        + ' synthCost=' + st.synthCost() + 'ms';
      if (st.chunks > 0 && st.bytes > 0) {
        const note: string = st.playDone > 0
          ? '但同时也收到播放完成回调 => playType=0 未生效，可能已废弃'
          : '未收到播放完成回调 => 符合「只合成不播放」语义';
        return new Outcome(ST_PASS, '收到 ' + st.chunks + ' 个音频分片 共 ' + st.bytes + ' 字节', detail + '\n' + note);
      }
      return new Outcome(ST_FAIL, '未收到任何 onData 音频流', detail);
    }
    if (id === 'tts-seq') {
      return await TtsSeqProbe.runSequential(false);
    }
    if (id === 'bg-task') {
      const r: string = await SysBox.startContinuousTask(ProbeRunner.needCtx());
      return new Outcome(ST_WARN, r + '（受理≠不会被业务校验取消）',
        'API 20+ 若无 AVSession 会被 SYSTEM_CANCEL_AUDIO_PLAYBACK_NOT_USE_AVSESSION 取消');
    }
    if (id === 'bg-avsession') {
      const r: string = await SysBox.createSession(ProbeRunner.needCtx());
      return new Outcome(ST_PASS, r, '');
    }
    if (id === 'bg-play') {
      return await TtsSeqProbe.runSequential(true);
    }
    if (id === 'jsvm') {
      const r = JsvmProbe.run();
      return new Outcome(r.ok ? ST_PASS : ST_FAIL, r.summary, r.detail);
    }
    if (id === 'v1-engine') {
      const r = await EngineProbe.run(ProbeRunner.needCtx());
      return new Outcome(r.ok ? ST_PASS : ST_FAIL, r.summary, r.detail);
    }
    if (id === 'v1-fixture-make') {
      const r = await FixtureProbe.make(ProbeRunner.needCtx());
      return new Outcome(r.ok ? ST_PASS : ST_FAIL, r.summary, r.detail);
    }
    if (id === 'v1-fixture-clean') {
      const r = await FixtureProbe.clean(ProbeRunner.needCtx());
      return new Outcome(r.ok ? ST_PASS : ST_FAIL, r.summary, r.detail);
    }
    if (id === 'tts-self-render') {
      const r = await TtsSelfRenderProbe.run();
      return new Outcome(r.ok ? ST_PASS : ST_FAIL, r.summary, r.detail);
    }
    throw new Error('未知探针: ' + id);
  }

  static seqHead(seqs: number[]): string {
    const n: number = Math.min(seqs.length, 8);
    const parts: string[] = [];
    for (let i = 0; i < n; i++) {
      parts.push(seqs[i].toString());
    }
    return '[' + parts.join(',') + (seqs.length > n ? ',…' : '') + ']';
  }

  private static judgeSpeak(st: TtsStats, len: number): Outcome {
    const detail: string = 'len=' + len
      + ' start=' + st.startCount + ' synthDone=' + st.synthDone + ' playDone=' + st.playDone
      + ' rate=' + st.sampleRate + ' bit=' + st.sampleBit + ' ch=' + st.channels
      + ' startLatency=' + st.startLatency() + 'ms'
      + ' playCost=' + st.playCost() + 'ms'
      + ' timedOut=' + st.timedOut
      + ' errors=' + JSON.stringify(st.errors);
    if (st.timedOut) {
      return new Outcome(ST_FAIL, 'speak 超时未收到完成回调', detail);
    }
    if (st.errors.length > 0) {
      return new Outcome(ST_FAIL, 'TTS 报错: ' + st.errors[0], detail);
    }
    if (st.startCount === 0) {
      return new Outcome(ST_FAIL, '未收到 onStart（可能引擎未初始化或文本非法）', detail);
    }
    if (st.synthDone === 0) {
      return new Outcome(ST_WARN, '收到 onStart 但无 onComplete(type=0)', detail);
    }
    if (st.playDone === 0) {
      return new Outcome(ST_WARN, '合成完成但无播放完成回调（可能仅合成模式）', detail);
    }
    return new Outcome(ST_PASS, '完整收到 onStart → 合成完成 → 播放完成', detail);
  }

  static exportReport(items: ProbeItem[]): string {
    const ctx: common.UIAbilityContext = ProbeRunner.needCtx();
    const body: string = buildReport(items);
    const p: string = writeReport(ctx, body);
    return p;
  }
}
