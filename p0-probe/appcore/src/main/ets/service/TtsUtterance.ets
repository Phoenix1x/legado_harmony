/**
 * TtsUtterance —— 一次 speak 的在途状态（合成队列 + 进度 + 唤醒信号）。
 *
 * 从 `TtsService.ets` 拆出（文件行数上限 800）：它是纯数据结构 + 唤醒原语，
 * 没有引擎/renderer 依赖，单独成文件方便对照字段语义。
 *
 * 写循环（TtsService.pump）和引擎回调（onData/onComplete…）靠它衔接：
 * 回调侧 push 数据/置标志后 `wake()`，写循环 `waitSignal()` 挂起等数据。
 */

/** PCM 默认格式（探针 6 实证：引擎 onStart 报 16000 / 16bit；声道恒按单声道渲染） */
export const UT_DEF_RATE: number = 16000;
export const UT_DEF_BIT: number = 16;
export const UT_DEF_CH: number = 1;

export class Utterance {
  /** 归属的 token。stop() 后 token 变了，写循环按它退出 */
  token: number = 0;
  /** 引擎侧请求身份。回调必须比对它——token 只防跨请求，requestId 防引擎排队时旧请求的迟到回调 */
  reqId: string = '';
  /** 本次要念的文本（校准语速用） */
  text: string = '';
  /** onStart 已到（PCM 格式已知） */
  started: boolean = false;
  /** 合成完成（onComplete type=0）或引擎侧不再有数据 */
  synthDone: boolean = false;
  /** 引擎异常终止（onError/onStop）：写完已收数据后按失败结算 */
  aborted: boolean = false;
  /** 引擎报告的 PCM 格式（onStart 填）。⚠️ channels 是引擎原始报告（实测 3），渲染按单声道 */
  sampleRate: number = UT_DEF_RATE;
  sampleBit: number = UT_DEF_BIT;
  channels: number = UT_DEF_CH;
  /** onData 累计字节 */
  totalBytes: number = 0;
  /** 已写入 renderer 的字节 */
  writtenBytes: number = 0;
  /** 最近一次进展（写成功/收数据）的时刻，看门狗活动续命用 */
  activityAt: number = Date.now();
  /** 待写入的 PCM 队列 */
  queue: ArrayBuffer[] = [];
  /** 挂起中的唤醒回调 */
  wakeups: Array<() => void> = [];

  waitSignal(): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      this.wakeups.push(resolve);
    });
  }

  wake(): void {
    const ws: Array<() => void> = this.wakeups;
    this.wakeups = [];
    for (let i = 0; i < ws.length; i++) {
      ws[i]();
    }
  }
}
