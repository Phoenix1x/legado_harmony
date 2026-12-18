/**
 * 探针：TTS 自渲染链路（方案 A 实施后的业务同构验证）。
 *
 * ## 与探针 40 的分工
 *
 * - 旧 40 号（MediaCardProbe，已退场）：只证「有应用音频流时通知栏播控页会触发」；
 * - 41（本探针）：证**业务真正在用的** TtsService 端到端成立——
 *   playType=0 合成 → onData PCM → AudioRenderer 写入 → drain 播放完成判定，
 *   外加真暂停/恢复、stop 打断、renderer 复用四个关键行为。
 *
 * ## 判据（全部带数值，不接受「听起来正常」）
 *
 * 1. 首段 speak：ok=true 且墙钟时长 ≥ 字数 ÷ 15 字/秒（防「秒完成」无声）；
 * 2. 二段 speak：ok=true（renderer 复用，无需重建）；
 * 3. 真暂停：pause 后 Promise 保持未决 ≥2 秒，恢复后 ok=true；
 * 4. stop：在途 Promise 立刻结算为 false；
 * 5. stop 后再 speak：ok=true（渲染管线可复位重用）。
 */

import { TtsService } from 'appcore';

/**
 * 结算标志。用类而不是 `let settled = false`：
 * ArkTS 会把闭包里的布尔字面量窄化成 false / true 字面量类型，
 * 属性读写不受这个窄化影响。
 */
class SettleFlag {
  settled: boolean = false;
}

/** 探针结果：ok=全部子项通过；detail=每步的数值证据 */
export class TtsSelfRenderResult {
  ok: boolean = false;
  summary: string = '';
  detail: string = '';
}

export class TtsSelfRenderProbe {
  /**
   * 跑完整链路。总时长约 25~35 秒（真实播放占大头）。
   * 不抛异常：失败带步骤与数值写进 detail。
   */
  static async run(): Promise<TtsSelfRenderResult> {
    const r: TtsSelfRenderResult = new TtsSelfRenderResult();
    const lines: string[] = [];
    const fails: string[] = [];
    const tts: TtsService = TtsService.get();
    try {
      const t0: number = Date.now();
      await tts.init();
      lines.push('init ' + (Date.now() - t0) + 'ms');

      // ---- 1. 首段：合成 + 自渲染 + drain ----
      const s1: string = '自渲染链路验证。这一段由引擎只合成不出声，音频流经过应用进程的渲染器播放，播放完成的判定依据是写入字节全部排空。';
      let t: number = Date.now();
      const ok1: boolean = await tts.speak(s1, 1.0);
      const d1: number = Date.now() - t;
      const cps1: number = d1 > 0 ? s1.length / (d1 / 1000) : 999;
      lines.push('首段 ok=' + ok1 + ' ' + s1.length + ' 字 / ' + d1 + 'ms ≈ '
        + cps1.toFixed(1) + ' 字/秒（cpsEma=' + tts.getCps().toFixed(1) + '）');
      if (!ok1) {
        fails.push('首段 speak 失败');
      } else if (d1 < s1.length / 15 * 1000) {
        fails.push('首段秒完成（' + d1 + 'ms），疑似无声');
      }

      // ---- 2. 二段：renderer 复用 + 不串段 ----
      const s2: string = '第二段验证渲染器复用与段间衔接。';
      t = Date.now();
      const ok2: boolean = await tts.speak(s2, 1.0);
      const d2: number = Date.now() - t;
      lines.push('二段 ok=' + ok2 + ' ' + d2 + 'ms');
      if (!ok2) {
        fails.push('二段 speak 失败（渲染器复用）');
      } else if (d2 > s2.length / 2 * 1000) {
        // 16 字按 2 字/秒的下限也只要 8 秒；超了说明上一段的 PCM 混进来了
        // （实测踩过：失败段没切断引擎，下一段播了 15 秒）
        fails.push('二段耗时 ' + d2 + 'ms 远超自身时长，疑似串段');
      }

      // ---- 3. 真暂停 / 恢复 ----
      // 暂停期间 Promise 必须保持未决（真暂停的语义），恢复后从断点续播。
      // 注意：结算标志用对象包一层——ArkTS 会把闭包里的 `let settled = false`
      // 窄化成字面量 false，属性读写不受这个窄化影响。
      const s3: string = '这一段用来验证真暂停与恢复。暂停期间朗读的 Promise 应保持未决，恢复之后从断点继续播放并正常结束，整段听感不该有跳跃。';
      const state3: SettleFlag = new SettleFlag();
      t = Date.now();
      const p3: Promise<boolean> = tts.speak(s3, 1.0).then((ok: boolean): boolean => {
        state3.settled = true;
        return ok;
      });
      await TtsSelfRenderProbe.sleep(1500);
      await tts.pause();
      const pausedAt: number = Date.now();
      await TtsSelfRenderProbe.sleep(2000);
      const stillPending: boolean = !state3.settled;
      await tts.resume();
      const ok3: boolean = await p3;
      const d3: number = Date.now() - t;
      const pausedMs: number = Date.now() - pausedAt - 2000;   // resume 后额外耗时，应远小于暂停时长
      lines.push('暂停段 ok=' + ok3 + ' 总 ' + d3 + 'ms；暂停 2 秒期间 Promise 未决='
        + stillPending + '；恢复耗时 ~' + pausedMs + 'ms');
      if (!ok3) {
        fails.push('暂停段最终失败');
      } else if (!stillPending) {
        fails.push('暂停期间 Promise 提前结算（不是真暂停）');
      }

      // ---- 4. stop 打断：在途 Promise 立刻结算 false ----
      // await 能返回就证明已结算，ok=false + 耗时短即全部判据。
      const s4: string = '这段话比较长，用来在播放中途执行停止操作，验证停止能把在途的朗读 Promise 立刻结算掉，不会等到这段自然播完。';
      t = Date.now();
      const p4: Promise<boolean> = tts.speak(s4, 1.0);
      await TtsSelfRenderProbe.sleep(600);
      tts.stop();
      const ok4: boolean = await p4;
      const d4: number = Date.now() - t;
      lines.push('stop 打断 ok=' + ok4 + '（应为 false）从开播到结算 ' + d4 + 'ms');
      if (ok4 || d4 > 1500) {
        fails.push('stop 没有立刻结算在途 Promise（ok=' + ok4 + ' ' + d4 + 'ms）');
      }

      // ---- 5. stop 后复位重用 ----
      const s5: string = '最后一段验证停止之后可以重新开始朗读。';
      t = Date.now();
      const ok5: boolean = await tts.speak(s5, 1.0);
      const d5: number = Date.now() - t;
      lines.push('复位段 ok=' + ok5 + ' ' + d5 + 'ms');
      if (!ok5) {
        fails.push('stop 后 speak 失败（渲染管线没复位）');
      }

      r.ok = fails.length === 0;
      r.summary = r.ok
        ? '自渲染链路 ' + 5 + ' 项全部通过（语速 ' + cps1.toFixed(1) + ' 字/秒）'
        : fails.length + ' 项未过：' + fails.join('；');
      r.detail = lines.join('\n');
      return r;
    } catch (e) {
      r.ok = false;
      r.summary = '自渲染链路异常: ' + (e as Error).message;
      r.detail = lines.join('\n');
      return r;
    }
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(resolve, ms);
    });
  }
}
