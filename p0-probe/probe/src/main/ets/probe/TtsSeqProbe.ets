/**
 * TTS 串行播放探针：分段连播（探针 6）/ 后台朗读 Gate 2（探针 9）。
 *
 * 从旧的 LongRunProbe.ets 精简而来：2026-12-11 删掉 30 分钟长跑、引擎回收、
 * 内存分项三个一次性 gate 探针（结论记在 AGENTS.md §9 与
 * docs/p0-verification-log.md），只保留这两个仍会回归的场景。
 *
 * 与 ProbeRunner 的关系：
 * - ProbeRunner.dispatch() 是唯一调用方；
 * - ProbeRunner.needCtx() 提供已就绪的 UIAbilityContext；
 * - 返回值统一是 ProbeRunner.Outcome，判定口径与其它探针一致。
 */

import { common } from '@kit.AbilityKit';
import { ST_FAIL, ST_PASS, ST_WARN, LogBus, elapsed, fmtErr, stamp } from './ProbeCore';
import { TtsBox, TtsStats } from './TtsProbe';
import { SysBox } from './SysProbe';
import { Outcome, ProbeRunner } from './ProbeRunner';

export class TtsSeqProbe {
  /**
   * 串行多段播放。withBackground=true 时在第 2 段开始时切后台，
   * 用时间戳判断后台是否仍在推进 —— 这是 Gate 2 的核心证据。
   */
  static async runSequential(withBackground: boolean): Promise<Outcome> {
    const ctx: common.UIAbilityContext = ProbeRunner.needCtx();
    const notes: string[] = [];
    const timeline: string[] = [];

    if (withBackground) {
      // 前置条件：连续任务 + AVSession，缺一不可（API 20+ 约束）
      try {
        const t: string = await SysBox.startContinuousTask(ctx);
        notes.push('连续任务: ' + t);
      } catch (e) {
        notes.push('连续任务失败: ' + fmtErr(e as Object));
      }
      try {
        const s: string = await SysBox.createSession(ctx);
        notes.push('AVSession: ' + s);
      } catch (e) {
        notes.push('AVSession 失败: ' + fmtErr(e as Object));
      }
    }

    if (!TtsBox.isReady()) {
      const c: string = await TtsBox.create(true, 13);
      notes.push('引擎: ' + c);
    } else {
      notes.push('引擎复用: ' + TtsBox.engineInfo());
    }

    const full: string = TtsBox.makeText(300, withBackground ? '后台朗读段' : '分段连播段');
    const chunks: string[] = TtsBox.splitText(full, 60);
    notes.push('切分为 ' + chunks.length + ' 段，总长 ' + full.length + ' 字');

    let sentBg: boolean = false;
    let okCount: number = 0;
    let playDoneCount: number = 0;

    for (let i = 0; i < chunks.length; i++) {
      if (withBackground && i === 1 && !sentBg) {
        // 第 2 段开始前切后台：此时第 1 段已正常播放，排除"从未开播"的干扰
        sentBg = true;
        const before: number = elapsed();
        try {
          await SysBox.goBackground(ctx);
          notes.push('第 2 段前切后台成功 (at ' + stamp(before) + ')');
        } catch (e) {
          notes.push('切后台失败: ' + fmtErr(e as Object));
        }
      }
      const tag: string = (withBackground ? 'bg' : 'seq') + '-' + i;
      const tStart: number = elapsed();
      let st: TtsStats;
      try {
        st = await TtsBox.speakAndWait(chunks[i], tag, -1, 60000);
      } catch (e) {
        notes.push('第 ' + i + ' 段异常: ' + fmtErr(e as Object));
        break;
      }
      const tEnd: number = elapsed();
      const line: string = 'seg' + i + ' len=' + chunks[i].length
        + ' call=' + stamp(tStart)
        + ' start=' + stamp(st.tStart < 0 ? tEnd : st.tStart)
        + ' synthDone=' + (st.tSynthDone < 0 ? 'none' : stamp(st.tSynthDone))
        + ' playDone=' + (st.tPlayDone < 0 ? 'none' : stamp(st.tPlayDone))
        + ' play=' + st.playCost() + 'ms'
        + ' timedOut=' + st.timedOut;
      timeline.push(line);
      LogBus.log('[seq] ' + line);
      if (st.timedOut) {
        notes.push('第 ' + i + ' 段超时（可能是后台被冻结或合成卡住）');
        break;
      }
      okCount = okCount + 1;
      if (st.playDone > 0) {
        playDoneCount = playDoneCount + 1;
      }
    }

    const detail: string = notes.join('\n') + '\n--- 时间线 ---\n' + timeline.join('\n');
    if (withBackground) {
      if (okCount === chunks.length && playDoneCount === chunks.length) {
        return new Outcome(ST_PASS,
          '后台状态下 ' + chunks.length + ' 段全部播完（' + playDoneCount + ' 次播放完成回调）', detail);
      }
      if (okCount === chunks.length) {
        return new Outcome(ST_WARN,
          '全 ' + chunks.length + ' 段都有回调，但只有 ' + playDoneCount + ' 段确认播放完成', detail);
      }
      if (okCount > 1) {
        return new Outcome(ST_WARN,
          '切后台后只推进到 ' + okCount + '/' + chunks.length + ' 段', detail);
      }
      return new Outcome(ST_FAIL, '切后台后几乎未推进（ok=' + okCount + '）', detail);
    }
    if (okCount === chunks.length) {
      return new Outcome(ST_PASS, chunks.length + ' 段串行连播完成', detail);
    }
    return new Outcome(ST_FAIL, '仅完成 ' + okCount + '/' + chunks.length + ' 段', detail);
  }
}
