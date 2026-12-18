/**
 * P0 验证基础设施：探针结果模型 + 日志总线 + 报告落盘。
 *
 * 设计要点：
 * - 双重输出：屏幕可见（人看）+ hilog（hdc 抓）+ 沙箱文件（可 recv 拉出），
 *   任何一条通道失效都不影响取证。
 * - 时间戳统一用「相对 App 启动的毫秒数」，便于判断后台播放是否连续。
 */

import { hilog } from '@kit.PerformanceAnalysisKit';
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { ReaderTrace } from 'appcore';

export const P0_DOMAIN: number = 0x0F0F;
export const P0_TAG: string = 'P0PROBE';

export const ST_IDLE: string = 'idle';
export const ST_RUN: string = 'running';
export const ST_PASS: string = 'PASS';
export const ST_FAIL: string = 'FAIL';
export const ST_WARN: string = 'WARN';
export const ST_SKIP: string = 'SKIP';

const BOOT_AT: number = Date.now();

/** 相对启动的毫秒数，用于串行播放时间线分析。 */
export function elapsed(): number {
  return Date.now() - BOOT_AT;
}

function pad2(n: number): string {
  return n < 10 ? '0' + n.toString() : n.toString();
}

function pad3(n: number): string {
  if (n < 10) {
    return '00' + n.toString();
  }
  if (n < 100) {
    return '0' + n.toString();
  }
  return n.toString();
}

/** 毫秒 -> +mm:ss.mmm 形式，便于肉眼对比播放间隔。 */
export function stamp(ms: number): string {
  const totalSec: number = Math.floor(ms / 1000);
  const m: number = Math.floor(totalSec / 60);
  const s: number = totalSec % 60;
  return '+' + pad2(m) + ':' + pad2(s) + '.' + pad3(ms % 1000);
}

@Observed
export class ProbeItem {
  id: string;
  title: string;
  hint: string;
  /**
   * 慢项（单项 >30 秒）。列表里会标出来，方便决定「要不要现在跑」。
   * 判据来自实测：10 后台朗读、15 长时朗读 30 分钟、16 引擎回收。
   */
  slow: boolean;
  /**
   * 只能单跑：这类探针会**自己 new 一个 Worker**。
   * 和 `JsEngine` 的常驻 Worker 混在同一批里必崩（进程级 `gVm/gEnv` 互相覆盖），
   * 实测 `SIGSEGV in v8::ScriptCompiler::Compile`。
   * 「全部」会跳过它们并打日志，需要时单独点「跑」。
   */
  solo: boolean;
  status: string = ST_IDLE;
  result: string = '';
  detail: string = '';

  constructor(id: string, title: string, hint: string, slow: boolean = false, solo: boolean = false) {
    this.id = id;
    this.title = title;
    this.hint = hint;
    this.slow = slow;
    this.solo = solo;
  }

  reset(): void {
    this.status = ST_IDLE;
    this.result = '';
    this.detail = '';
  }
}

export type LogSink = (line: string) => void;

/**
 * 日志总线。单例，同时写 hilog / 内存 / UI 回调。
 * 注意：不放全局状态（`Signals`），避免与 Worker（未来章节）耦合。
 */
export class LogBus {
  private static lines: string[] = [];
  private static sink: LogSink | undefined = undefined;

  static setSink(fn: LogSink): void {
    LogBus.sink = fn;
  }

  static log(msg: string): void {
    const line: string = stamp(elapsed()) + ' ' + msg;
    LogBus.lines.push(line);
    hilog.info(P0_DOMAIN, P0_TAG, '%{public}s', line);
    if (LogBus.sink !== undefined) {
      LogBus.sink(line);
    }
  }

  static section(title: string): void {
    LogBus.log('========== ' + title + ' ==========');
  }

  static all(): string[] {
    return LogBus.lines;
  }

  static text(): string {
    return LogBus.lines.join('\n');
  }

  static clear(): void {
    LogBus.lines = [];
  }
}

/** 把探针结果 + 日志拼成报告，写入应用沙箱 filesDir。 */
export function buildReport(items: ProbeItem[]): string {
  const out: string[] = [];
  out.push('# legado-harmony P0 验证报告');
  out.push('# 生成时间(本地): ' + new Date().toString());
  out.push('# 设备启动至今: ' + stamp(elapsed()));
  out.push('');
  out.push('## 探针结果');
  for (let i = 0; i < items.length; i++) {
    const it: ProbeItem = items[i];
    out.push('');
    out.push('### [' + it.status + '] ' + it.id + ' - ' + it.title);
    out.push('说明: ' + it.hint);
    out.push('结果: ' + it.result);
    if (it.detail.length > 0) {
      out.push('细节:');
      out.push(it.detail);
    }
  }
  out.push('');
  out.push('## 原始日志');
  out.push(LogBus.text());
  out.push('');
  out.push('## 阅读页轨迹');
  out.push(ReaderTrace.text().length > 0 ? ReaderTrace.text() : '（无：没在阅读页滑动过）');
  return out.join('\n');
}

/** 写报告到沙箱，返回绝对路径（hdc file recv 用）。 */
export function writeReport(ctx: common.Context, body: string): string {
  const path: string = ctx.filesDir + '/p0-report.txt';
  try {
    const f = fileIo.openSync(path,
      fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    fileIo.writeSync(f.fd, body);
    fileIo.closeSync(f);
    LogBus.log('[report] 已写入 ' + path + ' (' + body.length + ' chars)');
  } catch (e) {
    const err = e as BusinessErrorLike;
    LogBus.log('[report] 写入失败: ' + err.message);
  }
  return path;
}

/** BusinessError 的结构化访问替身（避免到处 as BusinessError）。 */
export interface BusinessErrorLike {
  code?: number;
  message?: string;
  name?: string;
}

/** 把未知异常格式化成一行，保留 code（TTS 错误码定位全靠它）。 */
export function fmtErr(e: Object | undefined): string {
  if (e === undefined || e === null) {
    return 'undefined';
  }
  const be = e as BusinessErrorLike;
  const parts: string[] = [];
  if (be.code !== undefined) {
    parts.push('code=' + be.code.toString());
  }
  if (be.name !== undefined) {
    parts.push('name=' + be.name);
  }
  if (be.message !== undefined) {
    parts.push('msg=' + be.message);
  }
  if (parts.length === 0) {
    return JSON.stringify(e);
  }
  return parts.join(' ');
}

