/**
 * Gate 1 探针：JSVM（V8）原生层。
 *
 * 这一项与其它探针不同 —— 它跨越了 ArkTS 边界，真正的实现都在 cpp/napi_init.cpp 里。
 * 这里只负责调用、转发日志、把 key=value 报告翻译成人类可读的结论。
 *
 * 只保留「原生层能不能跑」这一条。MiniDom 解析 / 跨层同步回调 / 常驻 VM 内存
 * 三个旧项已删：
 * - 解析与规则逻辑现在由 hypium 单测覆盖（单测进程只有一套 JSVM 入口，
 *   见 entry/src/ohosTest/ets/test/rule-*.test.ets）；
 * - 内存项是一次性 gate，结论记在 docs/p0-verification-log.md。
 *
 * 判定逻辑刻意保守：
 * - 引擎起不来 → FAIL（Gate 1 直接判死）
 * - 引擎起了但同步回调不通 → FAIL（书源方案的核心前提不成立）
 * - 特性缺失（BigInt / 命名捕获组等）→ 只记入细节，不单独判 FAIL
 *   （缺个别语法糖不影响移植，缺「同步回调」才是致命的）
 */

import p0jsvm from 'libp0jsvm.so';
import { LogBus, elapsed } from './ProbeCore';

export class JsvmResult {
  ok: boolean = false;
  summary: string = '';
  detail: string = '';
}

/** 从 key=value 报告里取某个键的值。 */
function valueOf(report: string, key: string): string {
  const lines: string[] = report.split('\n');
  const prefix: string = key + '=';
  for (let i = 0; i < lines.length; i++) {
    if (lines[i].startsWith(prefix)) {
      return lines[i].substring(prefix.length);
    }
  }
  return '';
}

export class JsvmProbe {
  static run(): JsvmResult {
    const r = new JsvmResult();
    const t0: number = elapsed();

    let report: string = '';
    try {
      report = p0jsvm.runProbe();
    } catch (e) {
      const msg: string = (e as Error).message;
      LogBus.log('[jsvm] 调用 so 抛异常: ' + msg);
      r.ok = false;
      r.summary = 'libp0jsvm.so 调用失败: ' + msg;
      r.detail = msg;
      return r;
    }

    const cost: number = elapsed() - t0;
    LogBus.log('[jsvm] so 返回 ' + report.length + ' 字符，耗时 ' + cost + 'ms');

    // 逐行转发到 hilog（分号换行会被日志系统吃掉，这里保持单行）
    const lines: string[] = report.split('\n');
    for (let i = 0; i < lines.length; i++) {
      if (lines[i].length > 0) {
        LogBus.log('[jsvm] ' + lines[i]);
      }
    }

    const createVm: string = valueOf(report, 'createVm');
    const createEnv: string = valueOf(report, 'createEnv');
    const engine: string = valueOf(report, 'vmInfo.engine');
    const echo: string = valueOf(report, 'q2.echo');
    const add: string = valueOf(report, 'q2.add');
    const blocking: string = valueOf(report, 'q2.blocking');
    const blockingScope: string = valueOf(report, 'q2.blockingScope');
    const teardown: string = valueOf(report, 'teardown');

    // Q1：引擎是否起来了
    const engineUp: boolean = createVm === 'OK' && createEnv === 'OK';
    // Q2：同步回调是否通
    const nativeOk: boolean = echo === 'ping-from-js' && add === '7'
      && blocking.length > 0 && blockingScope === 'acc=10';

    // 统计特性支持情况（信息项，不参与判定）
    const featKeys: string[] = [
      'es.optionalChaining', 'es.nullish', 'es.bigint', 'es.namedGroup',
      'es.lookbehind', 'es.hasIndices', 'es.at', 'es.replaceAll'
    ];
    // ICU 依赖项单独统计：它们缺不影响书源，但决定 \p{...} 类正则能不能用
    const icuKeys: string[] = ['icu.propL', 'icu.propHan', 'icu.normalize', 'icu.intl', 'icu.toLocale'];

    let featYes: number = 0;
    const featNo: string[] = [];
    for (let i = 0; i < featKeys.length; i++) {
      const v: string = valueOf(report, featKeys[i]);
      if (v === 'true') {
        featYes++;
      } else {
        featNo.push(featKeys[i] + '=' + (v.length > 0 ? v : 'MISSING'));
      }
    }
    let icuYes: number = 0;
    const icuNo: string[] = [];
    for (let i = 0; i < icuKeys.length; i++) {
      const v: string = valueOf(report, icuKeys[i]);
      if (v === 'true') {
        icuYes++;
      } else {
        icuNo.push(icuKeys[i]);
      }
    }

    const detail: string = 'VM=' + engine
      + ' teardown=' + teardown
      + '\n特性 ' + featYes + '/' + featKeys.length + ' 支持'
      + (featNo.length > 0 ? '，缺: ' + featNo.join(', ') : '')
      + '\nICU ' + icuYes + '/' + icuKeys.length + ' 可用'
      + (icuNo.length > 0 ? '，缺: ' + icuNo.join(', ') : '')
      + '\n--- 原始报告 ---\n' + report;

    if (!engineUp) {
      r.ok = false;
      r.summary = 'V8 引擎未能创建 (' + createVm + '/' + createEnv + ')';
      r.detail = detail;
      return r;
    }
    if (!nativeOk) {
      r.ok = false;
      r.summary = 'V8 起来了，但 JS→原生同步调用不通 (echo=' + echo + ' add=' + add + ')';
      r.detail = detail;
      return r;
    }
    r.ok = true;
    r.summary = 'V8 可用 (' + engine + ')，同步回调成立，特性 ' + featYes + '/' + featKeys.length
      + '，ICU ' + icuYes + '/' + icuKeys.length + '，耗时 ' + cost + 'ms';
    r.detail = detail;
    return r;
  }
}
