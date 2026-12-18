/**
 * TtsService —— 系统 TTS 封装（自渲染架构）。
 *
 * ## 架构（docs/tts-media-card.md 方案 A，2026-10-25 实施）
 *
 * 引擎只合成不出声：speak 传 `playType=0`，PCM（16k/16bit/单声道，探针 6 实证）
 * 从 `onData` 流回，由本类持有的 `AudioRenderer(STREAM_USAGE_AUDIOBOOK)` 写入播放。
 *
 * ## 为什么必须自渲染（通知栏/锁屏媒体卡片）
 *
 * 官方 FAQ faqs-avsession-25：通知栏/锁屏播控页随**应用进程的媒体音频流启动**触发，
 * 不是随 AVSession 激活触发。引擎内部播报（playType=1）不产生应用侧音频流，
 * 卡片永远不出现——真机实测过，证据链见 docs/tts-media-card.md。
 *
 * ## 连带收益
 *
 * - 真暂停：`pause()/resume()` 只挂起/恢复 renderer，在途 speak 的 Promise 保持
 *   未决，恢复后从 PCM 断点续播——不再「打断引擎重念当前段」；
 * - 播放完成判定是事实：全部字节写完 + `drain()` 排空，不靠时间估算；
 * - 实测语速 `cpsEma` 按「PCM 字节 ÷ 字节率」折算真实播放时长校准，
 *   不再依赖引擎的 type=1 回调（playType=0 下它不会来）。
 *
 * ## 继承自旧实现的实测坑
 *
 * 1. `stop()` 与 `speak()` 竞态：`onStop` 可能晚到且重复 → 回调一律 token 失效 + 幂等。
 * 2. `stop()` 必须主动结算在途 Promise，否则 `await speak()` 永久挂起。
 * 3. 引擎是单例资源，`shutdown()` 释放不了多少内存，保持常驻即可。
 * 4. `playType` 0/1 互斥（官方 FAQ）：本类全程 0，不再切回播报模式。
 */

import { textToSpeech } from '@kit.CoreSpeechKit';
import { audio } from '@kit.AudioKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Utterance, UT_DEF_RATE, UT_DEF_BIT, UT_DEF_CH } from './TtsUtterance';

const DOMAIN: number = 0x0F0F;
const TAG: string = 'Tts';
/** 单次合成上限，官方文档写 10,000 字，留点余量 */
const MAX_CHUNK: number = 9000;

/** 音频焦点事件的通知对象（上层绑定，决定业务上暂停/恢复） */
export interface TtsInterruptHandler {
  /** 被系统或其它媒体打断（来电等）。SHARE 模式下系统只是建议，由上层决定 */
  onForciblyPaused: () => void;
  /** 打断结束、系统建议恢复（通话挂断等）。是否恢复由上层决定 */
  onResumeSuggested: () => void;
}

export class TtsService {
  private static inst: TtsService | undefined = undefined;

  private engine: textToSpeech.TextToSpeechEngine | undefined = undefined;
  private ready: boolean = false;
  private speaking: boolean = false;
  private seq: number = 0;
  /** 当前这次朗读的 token：stop 后旧回调全部失效 */
  private token: number = 0;
  /** 在途 speak 的幂等收尾（stop 时主动结算，见 speak 内注释） */
  private pendingResolve: ((ok: boolean) => void) | undefined = undefined;
  /** 当前在途合成。stop() 时唤醒后置空 */
  private cur: Utterance | undefined = undefined;

  /**
   * 实测语速（字/秒，指数滑动平均）。
   *
   * 自渲染下由「真实播放时长 = PCM 字节 ÷ 字节率」折算（calibrateCps），
   * 看门狗与 AVSession 的 duration 估算都依赖它。
   *
   * ⚠️ 不要用用户请求的语速来算时长——若引擎合成认 speed，播放语速真的会变，
   * 校准值会自己跟上；若不认，按请求值算就会「声音没快、估算先快」。
   */
  private cpsEma: number = 4.6;

  // ---- 自渲染状态 ----
  private renderer: audio.AudioRenderer | undefined = undefined;
  private rendererRate: number = UT_DEF_RATE;
  private rendererBit: number = UT_DEF_BIT;
  private rendererCh: number = UT_DEF_CH;
  /** renderer 挂起中（用户暂停或被焦点打断）。看门狗此时不判超时 */
  private rendererPaused: boolean = false;
  /** 焦点事件回调（上层绑定；未绑定则焦点事件只更新内部状态） */
  private interruptHandler: TtsInterruptHandler | undefined = undefined;

  static get(): TtsService {
    if (TtsService.inst === undefined) {
      TtsService.inst = new TtsService();
    }
    return TtsService.inst;
  }

  get isSpeaking(): boolean {
    return this.speaking;
  }

  /** 实测语速（字/秒）。朗读会话用它估算章节总时长，喂给媒体会话的 duration */
  getCps(): number {
    return this.cpsEma;
  }

  /** 绑定/解绑焦点事件处理。dispose 时传 undefined */
  setInterruptHandler(h: TtsInterruptHandler | undefined): void {
    this.interruptHandler = h;
  }

  /** 懒初始化。失败抛异常，调用方负责提示。 */
  async init(): Promise<void> {
    if (this.ready && this.engine !== undefined) {
      return;
    }
    const params: textToSpeech.CreateEngineParams = {
      language: 'zh-CN',
      person: 13,          // 聆小珊，实测状态 INSTALLED（免下载）
      online: 1,           // 离线引擎
      extraParams: { 'isBackStage': true }
    };
    this.engine = await textToSpeech.createEngine(params);
    hilog.info(DOMAIN, TAG, '引擎就绪');
    this.ready = true;
  }

  /**
   * 朗读一段文本，**真实播放完**（PCM 全部写完且 renderer 排空）后 resolve(true)。
   *
   * 失败、被打断、超时都 resolve(false)（不 reject）——朗读失败不该让阅读页崩掉。
   *
   * ⚠️ 暂停（pause）期间本 Promise 保持未决，恢复后从断点续播再 resolve。
   * 这是「真暂停」语义的一部分，调用方的循环天然挂在 await 上等它。
   *
   * @param speed 语速倍数 0.5~2.0。合成模式下引擎是否认它未实证；
   *              认了播放语速就真变（cpsEma 自动跟上），不认也无害。
   */
  speak(text: string, speed: number = 1.0): Promise<boolean> {
    return new Promise<boolean>((resolve: (ok: boolean) => void) => {
      if (this.engine === undefined) {
        hilog.error(DOMAIN, TAG, '引擎未初始化');
        resolve(false);
        return;
      }
      const body: string = text.length > MAX_CHUNK ? text.substring(0, MAX_CHUNK) : text;
      if (body.trim().length === 0) {
        resolve(false);
        return;
      }

      this.token++;
      const myToken: number = this.token;
      this.seq++;
      const reqId: string = 'read-' + this.seq;
      const ut: Utterance = new Utterance();
      ut.token = myToken;
      ut.reqId = reqId;
      ut.text = body;
      this.cur = ut;

      /** 本次调用的幂等收尾（局部 done 标记 + 只清自己的共享槽位 + clearTimeout） */
      let done: boolean = false;
      let watchdogId: number = -1;
      const settle = (ok: boolean): void => {
        if (done) {
          return;
        }
        done = true;
        if (watchdogId >= 0) {
          clearTimeout(watchdogId);
          watchdogId = -1;
        }
        if (this.pendingResolve === settle) {
          this.pendingResolve = undefined;
        }
        this.speaking = false;
        resolve(ok);
      };
      this.pendingResolve = settle;

      /**
       * 看门狗（ticker 式）：引擎/渲染管线彻底没进展时兜底。
       *
       * 与旧实现（一次性 setTimeout）的区别：活动续命——最近 3 秒写过 PCM，
       * 或 renderer 正在暂停（暂停中本来就不该有进展），就再等一轮。
       * 这样长段不会被「预估时长上限」误杀，而真正的死锁（引擎不出数据、
       * write 永不返回）仍会在初始超时后触发。
       */
      const perCharMs: number = 1000 / Math.max(1, this.cpsEma);
      let timeoutMs: number = body.length * perCharMs * 2 + 8000;
      if (timeoutMs < 5000) {
        timeoutMs = 5000;
      }
      const tick = (): void => {
        if (done || myToken !== this.token) {
          return;
        }
        if (this.rendererPaused || Date.now() - ut.activityAt < 3000) {
          watchdogId = setTimeout(tick, 5000) as number;
          return;
        }
        hilog.error(DOMAIN, TAG, '朗读超时 %{public}dms（%{public}d 字，已收 %{public}d 字节）%{public}s',
          Math.round(timeoutMs), body.length, ut.totalBytes, reqId);
        this.token++;   // 让这次的回调与写循环彻底失效
        this.abortEngineAndRender(ut);
        settle(false);
      };
      watchdogId = setTimeout(tick, timeoutMs) as number;

      // 引擎的 listener 是全局的，每次 speak 前重设，避免上一次的
      // onComplete 误触本次的 resolve（实测会串）
      this.attachListener(myToken, ut);

      const speakParams: textToSpeech.SpeakParams = {
        requestId: reqId,
        extraParams: {
          'queueMode': 0,
          // ★ 方案 A 的核心开关：只合成不出声，PCM 从 onData 流回，
          // 由应用进程的 AudioRenderer 播放（媒体卡片触发器在应用音频流上）
          'playType': 0,
          // speed 引擎合成是否认未实证；volume/pitch 只作用于引擎内部播报，
          // 自渲染下无意义，不传
          'speed': speed.toFixed(2)
        }
      };
      try {
        this.engine.speak(body, speakParams);
      } catch (e) {
        hilog.error(DOMAIN, TAG, 'speak 调用失败: %{public}s', (e as Error).message);
        this.abortEngineAndRender(ut);
        settle(false);
        return;
      }
      // 写循环异步跑，完成/失败时自己 settle
      this.pump(ut, settle);
    });
  }

  /**
   * 真暂停：renderer 挂起，在途 speak 的 Promise 保持未决，
   * 恢复后从 PCM 断点续播。
   */
  async pause(): Promise<void> {
    this.rendererPaused = true;
    const rd: audio.AudioRenderer | undefined = this.renderer;
    if (rd === undefined) {
      return;
    }
    try {
      if (rd.state === audio.AudioState.STATE_RUNNING) {
        await rd.pause();
        hilog.info(DOMAIN, TAG, 'renderer 已暂停（真暂停）');
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'renderer.pause 失败: %{public}s', (e as Error).message);
    }
  }

  /** 恢复播放。挂起的写循环随缓冲流动自然继续 */
  async resume(): Promise<void> {
    this.rendererPaused = false;
    const rd: audio.AudioRenderer | undefined = this.renderer;
    if (rd === undefined) {
      return;
    }
    try {
      const st: audio.AudioState = rd.state;
      if (st === audio.AudioState.STATE_PAUSED || st === audio.AudioState.STATE_STOPPED) {
        await rd.start();
        hilog.info(DOMAIN, TAG, 'renderer 已恢复');
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'renderer.start 失败: %{public}s', (e as Error).message);
    }
  }

  /**
   * 停止：打断合成与播放，在途 Promise 立刻结算为 false。
   *
   * ⚠️ 必须主动结算在途 Promise（实测漏过：await 永久挂起、后台任务不释放）。
   */
  stop(): void {
    this.token++;   // 让所有在途回调与写循环失效
    this.speaking = false;
    this.rendererPaused = false;
    const ut: Utterance | undefined = this.cur;
    this.cur = undefined;
    if (ut !== undefined) {
      ut.synthDone = true;
      ut.wake();
    }
    const pending: ((ok: boolean) => void) | undefined = this.pendingResolve;
    this.pendingResolve = undefined;
    if (this.engine !== undefined) {
      try {
        this.engine.stop();
      } catch (e) {
        // 没在播时停止会抛，忽略
      }
    }
    // 丢弃 renderer 缓冲里还没播的 PCM（flush 在 RUNNING/PAUSED/STOPPED 均可调）
    if (this.renderer !== undefined) {
      this.renderer.flush().catch((): void => { /* 已失效 */ });
    }
    if (pending !== undefined) {
      pending(false);   // 让调用方立刻从 await 里出来
    }
  }

  /** 释放引擎与渲染器（退出 App 时调用） */
  shutdown(): void {
    this.stop();
    if (this.engine !== undefined) {
      try {
        this.engine.shutdown();
      } catch (e) { /* 已关闭 */ }
      this.engine = undefined;
    }
    this.ready = false;
    this.releaseRenderer();
  }

  // ============================ 内部：引擎回调 ============================

  /**
   * 挂引擎 listener。onData 收 PCM 入队，完成/错误只置标志 + 唤醒写循环。
   *
   * 双重身份校验：token 防「跨请求」（stop/新 speak 后旧回调全失效）；
   * requestId 防「引擎排队」——实测引擎 busyStatus=true 时会把新 speak 排队、
   * 旧请求的合成还在跑，迟到回调走的是**新挂的 listener**，此时 token 是对的
   * 但数据是上一个请求的，必须按 requestId 拒掉（实测 15 秒的串段就是这么来的）。
   */
  private attachListener(myToken: number, ut: Utterance): void {
    const eng: textToSpeech.TextToSpeechEngine | undefined = this.engine;
    if (eng === undefined) {
      return;
    }
    const isMine = (id: string): boolean => myToken === this.token && id === ut.reqId;
    eng.setListener({
      onStart: (id: string, rsp: textToSpeech.StartResponse): void => {
        if (!isMine(id)) {
          return;
        }
        this.speaking = true;
        ut.sampleRate = rsp.sampleRate > 0 ? rsp.sampleRate : UT_DEF_RATE;
        ut.sampleBit = rsp.sampleBit > 0 ? rsp.sampleBit : UT_DEF_BIT;
        // audioChannel 实测返回 3，但 PCM 实为单声道（体积 32KB/s 对得上，
        // 见 p0-verification-log §4.2）——只记录，不用于建渲染器
        ut.channels = rsp.audioChannel;
        ut.started = true;
        ut.activityAt = Date.now();
        ut.wake();
        hilog.info(DOMAIN, TAG, '开始合成 %{public}s rate=%{public}d bit=%{public}d ch=%{public}d（ch 只记录）',
          id, ut.sampleRate, ut.sampleBit, ut.channels);
      },
      onComplete: (id: string, rsp: textToSpeech.CompleteResponse): void => {
        if (!isMine(id)) {
          return;
        }
        // playType=0 下 type=0=合成完成（所有 onData 已交付）；
        // 万一收到 type=1 也当合成完成处理（此时数据流早已结束）
        ut.synthDone = true;
        ut.wake();
        hilog.info(DOMAIN, TAG, '合成完成 %{public}s type=%{public}d 共 %{public}d 字节',
          id, rsp.type, ut.totalBytes);
      },
      onStop: (id: string, rsp: textToSpeech.StopResponse): void => {
        if (!isMine(id)) {
          return;   // 我们自己调的 stop（token 已换），或旧请求的迟到回调
        }
        // 到这里的都是引擎侧主动停：没有更多数据了，按失败结算
        ut.aborted = true;
        ut.synthDone = true;
        ut.wake();
        hilog.warn(DOMAIN, TAG, '引擎主动停止 %{public}s type=%{public}d', id, rsp.type);
      },
      onError: (id: string, code: number, msg: string): void => {
        if (!isMine(id)) {
          return;
        }
        ut.aborted = true;
        ut.synthDone = true;
        ut.wake();
        hilog.error(DOMAIN, TAG, '合成出错 %{public}s code=%{public}d msg=%{public}s', id, code, msg);
      },
      onData: (id: string, buf: ArrayBuffer, rsp: textToSpeech.SynthesisResponse): void => {
        if (!isMine(id)) {
          return;
        }
        ut.totalBytes += buf.byteLength;
        ut.activityAt = Date.now();
        ut.queue.push(buf);
        ut.wake();
      }
    });
  }

  // ============================ 内部：写循环 ============================

  /**
   * 写循环：把合成队列里的 PCM 写进 renderer，全部写完并排空后 settle(true)。
   *
   * - stop()/看门狗触发时由它们自己 settle(false)，本方法按 token 退出、不再结算；
   * - write() 有背压：缓冲满时挂起，正好承载「真暂停」（renderer 停了 write 就停）；
   * - drain() 等 renderer 缓冲里的最后一点播完，是「播放完成」的事实判定。
   */
  private async pump(ut: Utterance, settle: (ok: boolean) => void): Promise<void> {
    try {
      // 1. 等 onStart 拿 PCM 格式（探针 5/6 实证必到）
      while (!ut.started && !ut.synthDone && ut.token === this.token) {
        await ut.waitSignal();
      }
      if (ut.token !== this.token) {
        return;   // 已被 stop，stop 里结算过
      }
      if (ut.aborted || (!ut.started && ut.queue.length === 0)) {
        settle(false);
        return;
      }

      // 2. 懒建 renderer（采样率/位深以引擎报告为准，声道固定单声道）
      const err: string = await this.ensureRenderer(ut.sampleRate, ut.sampleBit);
      if (ut.token !== this.token) {
        return;
      }
      if (err.length > 0 || this.renderer === undefined) {
        hilog.error(DOMAIN, TAG, '渲染器不可用: %{public}s', err);
        this.abortEngineAndRender(ut);
        settle(false);
        return;
      }
      // 3. 持续把队列写进 renderer。
      //    合成约 18× 实时，队列常有积压——暂停（renderer 置 PAUSED）期间
      //    **不能发起新 write**（实测会被拒），等恢复后再写。
      //    实测模拟器上 renderer 会莫名失效（write 返回 0 且 state 为空串），
      //    死掉时重建一次从断点续写，听感一个小顿挫好过整段失败。
      let rd: audio.AudioRenderer = this.renderer;
      let rebuilt: boolean = false;
      while (ut.token === this.token) {
        if (ut.queue.length === 0) {
          if (ut.synthDone) {
            break;
          }
          await ut.waitSignal();
          continue;
        }
        const maybe: ArrayBuffer | undefined = ut.queue.shift();
        if (maybe === undefined) {
          continue;
        }
        const wrote: boolean = await this.writeAll(rd, maybe, ut);
        if (wrote) {
          continue;
        }
        if (ut.token !== this.token) {
          return;   // 已被 stop
        }
        if (rebuilt) {
          throw new Error('renderer.write 失败（已重建过一次）');
        }
        const recErr: string = await this.recreateRenderer(ut.sampleRate, ut.sampleBit);
        if (recErr.length > 0 || this.renderer === undefined) {
          throw new Error('renderer 重建失败: ' + recErr);
        }
        rd = this.renderer;
        rebuilt = true;
        hilog.warn(DOMAIN, TAG, 'renderer 已重建，从断点续写');
      }
      if (ut.token !== this.token) {
        return;
      }

      // 4. 完成/失败判定
      if (ut.aborted) {
        this.abortEngineAndRender(ut);
        settle(false);
        return;
      }
      if (ut.writtenBytes === 0) {
        // 引擎一个字节都没给：无声是确定性失败，不再需要「秒完成」启发式
        hilog.error(DOMAIN, TAG, '引擎没有返回任何 PCM（%{public}d 字）', ut.text.length);
        this.abortEngineAndRender(ut);
        settle(false);
        return;
      }
      // 排空：缓冲里的最后一点播完才算播放完成。暂停中不调（等恢复），
      // 被暂停打断的 drain 等恢复后重试一次。
      if (!(await this.waitResumed(ut))) {
        return;
      }
      try {
        await rd.drain();
      } catch (e) {
        if (!(await this.waitResumed(ut))) {
          return;
        }
        await rd.drain();
      }
      if (ut.token !== this.token) {
        return;
      }
      this.calibrateCps(ut);
      hilog.info(DOMAIN, TAG, '播放完成 %{public}d 字 %{public}d 字节 实测 %{public}s 字/秒',
        ut.text.length, ut.writtenBytes, this.cpsEma.toFixed(1));
      settle(true);
    } catch (e) {
      if (ut.token === this.token) {
        hilog.error(DOMAIN, TAG, '渲染失败: %{public}s', (e as Error).message);
        this.abortEngineAndRender(ut);
        settle(false);
      }
    }
  }

  /**
   * 把一个 PCM 包写完（write 可能部分写入，循环到写满）。
   * 暂停期间不发起新 write；被暂停打断的写等恢复后从断点续写；
   * 瞬时失败（write 返回 0 / reject 且非暂停）重试 3 次。
   * 真失败时把**未写部分塞回队头**并返回 false——调用方重建 renderer 后
   * 重取队头即可续写，不丢数据。
   */
  private async writeAll(rd: audio.AudioRenderer, buf: ArrayBuffer, ut: Utterance): Promise<boolean> {
    let off: number = 0;
    let retries: number = 0;
    while (off < buf.byteLength) {
      if (!(await this.waitResumed(ut))) {
        return false;
      }
      if (ut.token !== this.token) {
        return false;
      }
      try {
        // write() 自 API 11 起标记废弃，但探针 40 实证可用且语义正好是背压式；
        // 替代品 writeData 事件模式要求同步填缓冲，不适合「有数据才写」的队列结构
        const n: number = await rd.write(buf.slice(off));
        if (n <= 0) {
          hilog.error(DOMAIN, TAG, 'write 返回 %{public}d off=%{public}d/%{public}d state=%{public}s',
            n, off, buf.byteLength, rd.state);
          retries++;
        } else {
          off += n;
          ut.writtenBytes += n;
          ut.activityAt = Date.now();
          retries = 0;
        }
      } catch (e) {
        if (this.rendererPaused && ut.token === this.token) {
          continue;   // 暂停打断的写：等恢复后从当前 off 重写
        }
        hilog.error(DOMAIN, TAG, 'write 异常: %{public}s off=%{public}d/%{public}d state=%{public}s',
          (e as Error).message, off, buf.byteLength, rd.state);
        retries++;
      }
      if (retries >= 3) {
        if (off < buf.byteLength) {
          ut.queue.unshift(buf.slice(off));   // 断点塞回队头
        }
        return false;
      }
      if (retries > 0) {
        await TtsService.sleep(50);
      }
    }
    return true;
  }

  /** 释放现有 renderer 并按原格式重建。返回错误描述（空串 = 成功） */
  private async recreateRenderer(rate: number, bit: number): Promise<string> {
    await this.releaseRenderer();
    return this.ensureRenderer(rate, bit);
  }

  /**
   * renderer 暂停期间等恢复（100ms 轮询——暂停不是热路径，轮询最简单可靠）。
   * 返回 false = 期间请求已失效（stop/abort），调用方应直接退出。
   */
  private async waitResumed(ut: Utterance): Promise<boolean> {
    while (this.rendererPaused && ut.token === this.token) {
      await TtsService.sleep(100);
    }
    return ut.token === this.token;
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(resolve, ms);
    });
  }

  /**
   * 确保 renderer 存在、格式匹配且处于 RUNNING。
   * 返回错误描述（空串 = 成功）：格式不符重建，PAUSED/STOPPED 则 start() 拉起。
   *
   * ⚠️ 声道**固定单声道**：引擎 onStart 的 audioChannel 实测返回 3，但 PCM
   * 实为单声道（32KB/s 实证，p0-verification-log §4.2），不能按报告值映射。
   * rate/bit 按报告值映射，映射不了回退默认（16000/16）。
   */
  private async ensureRenderer(rate: number, bit: number): Promise<string> {
    const rateMaybe: audio.AudioSamplingRate | undefined = TtsService.rateToEnum(rate);
    const rateEnum: audio.AudioSamplingRate = rateMaybe !== undefined
      ? rateMaybe : audio.AudioSamplingRate.SAMPLE_RATE_16000;
    const fmtEnum: audio.AudioSampleFormat = audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE;
    if (this.renderer !== undefined &&
      (this.rendererRate !== rateEnum || this.rendererBit !== 16 || this.rendererCh !== UT_DEF_CH)) {
      // 本机引擎固定 16k/16/1，走到这里说明换了设备/引擎，重建兜底
      await this.releaseRenderer();
    }
    if (this.renderer === undefined) {
      const opts: audio.AudioRendererOptions = {
        streamInfo: {
          samplingRate: rateEnum,
          channels: audio.AudioChannel.CHANNEL_1,
          sampleFormat: fmtEnum,
          encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW
        },
        rendererInfo: {
          // 官方听书方案同款流类型；通知栏/锁屏媒体卡片由这个音频流触发
          usage: audio.StreamUsage.STREAM_USAGE_AUDIOBOOK,
          rendererFlags: 0
        }
      };
      try {
        const rd: audio.AudioRenderer = await audio.createAudioRenderer(opts);
        rd.on('audioInterrupt', (ev: audio.InterruptEvent): void => {
          this.onInterrupt(ev);
        });
        await rd.start();
        this.renderer = rd;
        this.rendererRate = rateEnum;
        this.rendererBit = 16;
        this.rendererCh = UT_DEF_CH;
        hilog.info(DOMAIN, TAG, 'AudioRenderer 已启动（AUDIOBOOK %{public}dHz/16bit/1ch）', rateEnum);
      } catch (e) {
        return 'createAudioRenderer: ' + (e as Error).message;
      }
      return '';
    }
    // 已有 renderer：保证 RUNNING（stop()/打断后可能停在 PAUSED/STOPPED）
    const st: audio.AudioState = this.renderer.state;
    if (st === audio.AudioState.STATE_PAUSED || st === audio.AudioState.STATE_STOPPED) {
      try {
        await this.renderer.start();
      } catch (e) {
        return 'renderer.start: ' + (e as Error).message;
      }
    }
    return '';
  }

  private static rateToEnum(rate: number): audio.AudioSamplingRate | undefined {
    switch (rate) {
      case 8000:
        return audio.AudioSamplingRate.SAMPLE_RATE_8000;
      case 11025:
        return audio.AudioSamplingRate.SAMPLE_RATE_11025;
      case 12000:
        return audio.AudioSamplingRate.SAMPLE_RATE_12000;
      case 16000:
        return audio.AudioSamplingRate.SAMPLE_RATE_16000;
      case 22050:
        return audio.AudioSamplingRate.SAMPLE_RATE_22050;
      case 24000:
        return audio.AudioSamplingRate.SAMPLE_RATE_24000;
      case 32000:
        return audio.AudioSamplingRate.SAMPLE_RATE_32000;
      case 44100:
        return audio.AudioSamplingRate.SAMPLE_RATE_44100;
      case 48000:
        return audio.AudioSamplingRate.SAMPLE_RATE_48000;
      default:
        return undefined;
    }
  }

  /**
   * 用「PCM 字节 ÷ 字节率」的真实播放时长校准实测语速（EMA）。
   *
   * ⚠️ 声道用 `rendererCh`（恒 1），**不能用引擎报告的 `ut.channels`**——
   * 那个值实测是 3（引擎怪癖，见 onStart），用它会把播放时长缩短 3 倍、
   * 语速高估 3 倍，看门狗与 AVSession duration 全跟着错。
   */
  private calibrateCps(ut: Utterance): void {
    const bytesPerSec: number = ut.sampleRate * this.rendererCh * (ut.sampleBit / 8);
    if (bytesPerSec <= 0 || ut.text.length === 0) {
      return;
    }
    const playSec: number = ut.writtenBytes / bytesPerSec;
    if (playSec > 1.5) {
      const cps: number = ut.text.length / playSec;
      if (cps > 1 && cps < 40) {
        this.cpsEma = this.cpsEma * 0.6 + cps * 0.4;
      }
    }
  }

  /**
   * 失败/打断时的收拾：切断引擎回调（token++）、停引擎、清渲染缓冲、唤醒写循环。
   *
   * ⚠️ 失败也必须走这里——实测引擎 busyStatus=true 时新 speak 会排队、旧请求
   * 继续合成，迟到的 onData 带着旧 requestId 打到新挂的 listener 上，把上一段
   * 的 PCM 灌进下一段（表现为「16 字播了 15 秒」）。
   * 不结算 Promise——由调用方（看门狗/失败分支）settle。
   */
  private abortEngineAndRender(ut: Utterance): void {
    this.token++;
    this.cur = undefined;
    ut.aborted = true;
    ut.synthDone = true;
    ut.wake();
    if (this.engine !== undefined) {
      try {
        this.engine.stop();
      } catch (e) { /* 没在播时停止会抛，忽略 */ }
    }
    if (this.renderer !== undefined) {
      this.renderer.flush().catch((): void => { /* 已失效 */ });
    }
  }

  private async releaseRenderer(): Promise<void> {
    const rd: audio.AudioRenderer | undefined = this.renderer;
    this.renderer = undefined;
    if (rd === undefined) {
      return;
    }
    try {
      await rd.stop();
    } catch (e) { /* 已停 */ }
    try {
      await rd.release();
    } catch (e) { /* 已释放 */ }
  }

  /**
   * 音频焦点事件。
   *
   * - BEGIN + PAUSE/STOP：来电/其它媒体抢焦点。FORCE 时系统已把 renderer 停了
   *   （记 rendererPaused，恢复要我们调 start()）；SHARE 时只是建议。
   *   两种都通知上层走「暂停」。
   * - END + RESUME：打断结束，通知上层（是否自动恢复由上层决定）。
   * - DUCK/UNDUCK/MUTE：系统自己处理音量，不响应。
   */
  private onInterrupt(ev: audio.InterruptEvent): void {
    if (ev.eventType === audio.InterruptType.INTERRUPT_TYPE_BEGIN) {
      if (ev.hintType === audio.InterruptHint.INTERRUPT_HINT_PAUSE
        || ev.hintType === audio.InterruptHint.INTERRUPT_HINT_STOP) {
        if (ev.forceType === audio.InterruptForceType.INTERRUPT_FORCE) {
          this.rendererPaused = true;
        }
        const h: TtsInterruptHandler | undefined = this.interruptHandler;
        if (h !== undefined) {
          h.onForciblyPaused();
        }
      }
      return;
    }
    if (ev.hintType === audio.InterruptHint.INTERRUPT_HINT_RESUME) {
      const h: TtsInterruptHandler | undefined = this.interruptHandler;
      if (h !== undefined) {
        h.onResumeSuggested();
      }
    }
  }
}
