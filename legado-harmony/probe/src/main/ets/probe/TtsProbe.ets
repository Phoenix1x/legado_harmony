/**
 * 系统 TTS（CoreSpeechKit）验证。
 *
 * 关键待验证假设（来自 SDK d.ts + 官方 FAQ，均未经真机证实）：
 * A1. createEngine 在目标设备/模拟器上可用（person=13 zh-CN offline）。
 * A2. extraParams['isBackStage']=true 能让播放存活于后台。
 * A3. extraParams['playType']=0 只合成不播放，音频从 onData 流出（PCM 16k/16bit）。
 * A4. 长文按 10,000 字上限分段、串行 speak，可无缝连播（legado 朗读的核心机制）。
 * A5. onComplete.type: 0=合成完成 1=播放完成，可用于驱动下一段。
 *
 * 全部结论用时间戳 + 字数/字节数取证，不依赖"听起来正常"。
 */

import { textToSpeech } from '@kit.CoreSpeechKit';
import { LogBus, elapsed, stamp, fmtErr } from './ProbeCore';

/** 一次 speak 请求的观测量。 */
export class TtsStats {
  startCount: number = 0;
  synthDone: number = 0;
  playDone: number = 0;
  stopCount: number = 0;
  errors: string[] = [];
  chunks: number = 0;
  bytes: number = 0;
  seqs: number[] = [];
  sampleRate: number = 0;
  sampleBit: number = 0;
  channels: number = 0;
  audioType: string = '';
  tCall: number = 0;
  tStart: number = -1;
  tSynthDone: number = -1;
  tPlayDone: number = -1;
  timedOut: boolean = false;

  /** 首字节延迟：speak() 返回到 onStart 的间隔。 */
  startLatency(): number {
    return this.tStart < 0 ? -1 : this.tStart - this.tCall;
  }

  /** 合成耗时。 */
  synthCost(): number {
    return (this.tSynthDone < 0 || this.tStart < 0) ? -1 : this.tSynthDone - this.tStart;
  }

  /** 播放耗时（决定后续能否用 duration 做进度插值）。 */
  playCost(): number {
    return (this.tPlayDone < 0 || this.tSynthDone < 0) ? -1 : this.tPlayDone - this.tSynthDone;
  }

  seqOrderOk(): boolean {
    for (let i = 1; i < this.seqs.length; i++) {
      if (this.seqs[i] <= this.seqs[i - 1]) {
        return false;
      }
    }
    return true;
  }
}

/**
 * TTS 引擎持有者（单例）。刻意长期存活：
 * 官方 FAQ 明确 shutdown() 后再 createEngine 会报 "engine not initialized"。
 */
export class TtsBox {
  private static engine: textToSpeech.TextToSpeechEngine | undefined = undefined;
  private static engineName: string = '';
  private static person: number = 13;
  private static backStage: boolean = true;

  // 当前活跃请求的完成钩子（串行模型：同一时刻只有一段在播）
  private static cur: TtsStats | undefined = undefined;
  private static onPlayDone: (() => void) | undefined = undefined;
  private static onSynthDone: (() => void) | undefined = undefined;
  private static onFail: ((e: Error) => void) | undefined = undefined;

  static isReady(): boolean {
    return TtsBox.engine !== undefined;
  }

  static engineInfo(): string {
    return TtsBox.engine === undefined
      ? '未创建'
      : ('name=' + TtsBox.engineName + ' person=' + TtsBox.person + ' isBackStage=' + TtsBox.backStage);
  }

  /** 构造 listener。所有回调都落到当前 stats + 完成钩子。 */
  private static makeListener(): textToSpeech.SpeakListener {
    const listener: textToSpeech.SpeakListener = {
      onStart: (requestId: string, response: textToSpeech.StartResponse): void => {
        const st = TtsBox.cur;
        if (st !== undefined) {
          st.startCount = st.startCount + 1;
          st.tStart = elapsed();
          st.sampleRate = response.sampleRate;
          st.sampleBit = response.sampleBit;
          st.channels = response.audioChannel;
          st.audioType = response.audioType;
        }
        LogBus.log('[tts] onStart rid=' + requestId
          + ' audio=' + response.audioType
          + ' rate=' + response.sampleRate
          + ' bit=' + response.sampleBit
          + ' ch=' + response.audioChannel
          + ' at ' + stamp(elapsed()));
      },
      onComplete: (requestId: string, response: textToSpeech.CompleteResponse): void => {
        const st = TtsBox.cur;
        LogBus.log('[tts] onComplete rid=' + requestId
          + ' type=' + response.type + ' msg=' + response.message
          + ' at ' + stamp(elapsed()));
        if (st !== undefined) {
          if (response.type === 0) {
            st.synthDone = st.synthDone + 1;
            st.tSynthDone = elapsed();
            const f = TtsBox.onSynthDone;
            TtsBox.onSynthDone = undefined;
            if (f !== undefined) {
              f();
            }
          } else {
            st.playDone = st.playDone + 1;
            st.tPlayDone = elapsed();
            const f = TtsBox.onPlayDone;
            TtsBox.onPlayDone = undefined;
            if (f !== undefined) {
              f();
            }
          }
        }
      },
      onStop: (requestId: string, response: textToSpeech.StopResponse): void => {
        const st = TtsBox.cur;
        if (st !== undefined) {
          st.stopCount = st.stopCount + 1;
        }
        LogBus.log('[tts] onStop rid=' + requestId + ' type=' + response.type + ' msg=' + response.message);
      },
      onError: (requestId: string, errorCode: number, errorMessage: string): void => {
        const st = TtsBox.cur;
        const line = 'code=' + errorCode + ' msg=' + errorMessage;
        if (st !== undefined) {
          st.errors.push(line);
        }
        LogBus.log('[tts] onError rid=' + requestId + ' ' + line);
        const f = TtsBox.onFail;
        TtsBox.onFail = undefined;
        if (f !== undefined) {
          f(new Error('TTS onError ' + line));
        }
      },
      onData: (requestId: string, audio: ArrayBuffer, response: textToSpeech.SynthesisResponse): void => {
        const st = TtsBox.cur;
        if (st !== undefined) {
          st.chunks = st.chunks + 1;
          st.bytes = st.bytes + audio.byteLength;
          if (st.seqs.length < 200) {
            st.seqs.push(response.sequence);
          }
        }
      }
    };
    return listener;
  }

  /** 创建引擎。返回可读结论；失败抛出带错误码的 Error。 */
  static async create(backStage: boolean, person: number): Promise<string> {
    const extra: Record<string, Object> = {
      'style': 'interaction-broadcast',
      'locate': 'CN',
      'name': 'legado-p0',
      'isBackStage': backStage
    };
    const params: textToSpeech.CreateEngineParams = {
      language: 'zh-CN',
      person: person,
      online: 1,
      extraParams: extra
    };
    const t0: number = elapsed();
    try {
      const eng: textToSpeech.TextToSpeechEngine = await textToSpeech.createEngine(params);
      const cost: number = elapsed() - t0;
      TtsBox.engine = eng;
      TtsBox.engineName = 'legado-p0';
      TtsBox.person = person;
      TtsBox.backStage = backStage;
      eng.setListener(TtsBox.makeListener());
      LogBus.log('[tts] createEngine OK person=' + person + ' backStage=' + backStage + ' cost=' + cost + 'ms');
      return 'createEngine 成功 person=' + person + ' isBackStage=' + backStage + ' 耗时 ' + cost + 'ms';
    } catch (e) {
      const msg: string = fmtErr(e as Object);
      LogBus.log('[tts] createEngine FAILED ' + msg);
      throw new Error('createEngine 失败: ' + msg);
    }
  }

  /** 引擎存活探测：不销毁，只问 isBusy。 */
  static aliveCheck(): string {
    if (TtsBox.engine === undefined) {
      return 'engine=undefined';
    }
    try {
      const busy: boolean = TtsBox.engine.isBusy();
      return 'engine=alive isBusy=' + busy;
    } catch (e) {
      return 'engine=alive but isBusy threw: ' + fmtErr(e as Object);
    }
  }

  /**
   * speak 并等待完成。
   * playType: -1 = 不传（默认行为）；0 = 只合成返流；1 = 合成+播放。
   * 返回 stats；超时不抛异常而是标记 timedOut，避免把"慢"误判为"挂"。
   */
  static speakAndWait(text: string, reqId: string, playType: number, timeoutMs: number): Promise<TtsStats> {
    return new Promise<TtsStats>((resolve, reject) => {
      const eng = TtsBox.engine;
      if (eng === undefined) {
        reject(new Error('speak 前必须先 createEngine'));
        return;
      }
      const st = new TtsStats();
      st.tCall = elapsed();
      TtsBox.cur = st;

      let finished: boolean = false;
      let timer: number = -1;
      const finish = (): void => {
        if (finished) {
          return;
        }
        finished = true;
        if (timer !== -1) {
          clearTimeout(timer);
        }
        TtsBox.onPlayDone = undefined;
        TtsBox.onSynthDone = undefined;
        TtsBox.onFail = undefined;
        resolve(st);
      };

      // 等待目标必须明确：
      //   playType=0 → 只合成，等 onComplete(type=0)
      //   其他     → 合成+播放，必须等 onComplete(type=1)。
      // 若两者都挂同一个 finish，会在合成完成时就返回，
      // 导致上一段还在播、下一段已经开始（多段重叠，串行语义被破坏）。
      if (playType === 0) {
        TtsBox.onSynthDone = finish;
        TtsBox.onPlayDone = undefined;
      } else {
        TtsBox.onPlayDone = finish;
        TtsBox.onSynthDone = undefined;
      }
      TtsBox.onFail = (e: Error): void => {
        if (finished) {
          return;
        }
        finished = true;
        if (timer !== -1) {
          clearTimeout(timer);
        }
        TtsBox.onPlayDone = undefined;
        TtsBox.onSynthDone = undefined;
        TtsBox.onFail = undefined;
        reject(e);
      };

      timer = setTimeout(() => {
        if (finished) {
          return;
        }
        finished = true;
        st.timedOut = true;
        LogBus.log('[tts] TIMEOUT rid=' + reqId + ' after ' + timeoutMs + 'ms'
          + ' start=' + st.startCount + ' synthDone=' + st.synthDone + ' playDone=' + st.playDone);
        TtsBox.onPlayDone = undefined;
        TtsBox.onSynthDone = undefined;
        TtsBox.onFail = undefined;
        resolve(st);
      }, timeoutMs);

      let extra: Record<string, Object> = { 'isBackStage': true };
      if (playType >= 0) {
        extra = { 'isBackStage': true, 'playType': playType };
      }
      const sp: textToSpeech.SpeakParams = {
        requestId: reqId,
        extraParams: extra
      };

      LogBus.log('[tts] speak rid=' + reqId + ' len=' + text.length
        + ' playType=' + playType + ' at ' + stamp(elapsed()));
      try {
        eng.speak(text, sp);
      } catch (e) {
        const msg: string = fmtErr(e as Object);
        LogBus.log('[tts] speak THREW rid=' + reqId + ' ' + msg);
        finished = true;
        if (timer !== -1) {
          clearTimeout(timer);
        }
        reject(new Error('speak 抛出异常: ' + msg));
      }
    });
  }

  /** 主动停止。 */
  static stop(): void {
    if (TtsBox.engine !== undefined) {
      TtsBox.engine.stop();
      LogBus.log('[tts] stop() called');
    }
  }

  /** 清空所有完成钩子。新一轮探针开始前必须调用，否则上一项的残留回调会污染判定。 */
  static resetHooks(): void {
    TtsBox.onPlayDone = undefined;
    TtsBox.onSynthDone = undefined;
    TtsBox.onFail = undefined;
    TtsBox.cur = undefined;
  }

  /** 释放引擎（仅用于验证"销毁后重建"的 FAQ 结论）。 */
  static shutdown(): void {
    if (TtsBox.engine !== undefined) {
      TtsBox.engine.shutdown();
      TtsBox.engine = undefined;
      LogBus.log('[tts] shutdown() called, engine released');
    }
  }

  /** 生成 n 字中文测试文本（避免超长字面量）。 */
  static makeText(n: number, seed: string): string {
    const base: string = '春日迟迟，卉木萋萋。仓庚喈喈，采蘩祁祁。' +
      '执讯获丑，薄言还归。赫赫南仲，玁狁于夷。' +
      '这段文字用于验证语音合成的长文本稳定性与分段连播能力。';
    let s: string = seed;
    while (s.length < n) {
      s = s + base;
    }
    return s.substring(0, n);
  }

  /** 按标点切成不超过 maxLen 的段，模拟 legado 的分章朗读。 */
  static splitText(text: string, maxLen: number): string[] {
    const out: string[] = [];
    let i: number = 0;
    while (i < text.length) {
      let end: number = i + maxLen;
      if (end >= text.length) {
        end = text.length;
      } else {
        // 回退到最近的句末标点，避免切断词
        const window: string = text.substring(i, end);
        let cut: number = -1;
        for (let k = window.length - 1; k >= Math.floor(maxLen / 2); k--) {
          const c: string = window.charAt(k);
          if (c === '。' || c === '！' || c === '？' || c === '；' || c === '\n' || c === '.' || c === '!' || c === '?') {
            cut = k + 1;
            break;
          }
        }
        end = cut > 0 ? i + cut : end;
      }
      out.push(text.substring(i, end));
      i = end;
    }
    return out;
  }
}
