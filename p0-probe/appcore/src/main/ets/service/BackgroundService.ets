/**
 * BackgroundService —— 后台继续运行（长时任务 / 连续任务）。
 *
 * ## 为什么需要长时任务
 *
 * 音频播放类应用切到后台后，系统默认会挂起进程。
 * 要「锁屏也能听」，必须申请 AUDIO_PLAYBACK 类型的长时任务。
 *
 * ## 为什么必须监听「取消 / 挂起」
 *
 * 官方《长时任务约束与限制》写得很死：
 *
 * > 若运行长时任务的进程后台负载持续高于所申请类型的典型负载，
 * > 系统会对应用进行管控，即应用退至后台会被挂起或终止。
 *
 * > 若音频在后台播放时被打断，系统会自行检测和停止长时任务，
 * > 音频重启播放时，需要再次申请长时任务。
 *
 * 也就是说**长时任务随时可能被系统收走**。不注册回调的话应用完全不知情，
 * 表现就是「后台读着读着停了，界面上一点提示都没有」——真机上最常见的投诉。
 *
 * 注册了才知道：① 能重新申请；② 能明确告诉用户发生了什么；
 * ③ 能把原因码记进日志用于定位。
 *
 * P0 已验证的事实（p0-verification-log §2）：
 * - `startBackgroundRunning` 重复调用返回 9800005（已存在），要当成功处理
 * - `createAVSession` 重复调用返回 6600101（session 已存在），同理
 * - 两者都必须在 UIAbilityContext 上操作
 */

import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { wantAgent, Want, WantAgent } from '@kit.AbilityKit';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0F0F;
const TAG: string = 'BgTask';

/**
 * 系统对长时任务的一次干预。
 *
 * 原因码的完整定义见 SDK `ContinuousTaskCancelReason` /
 * `ContinuousTaskSuspendReason`；这里只带出**能直接读的**信息。
 */
export interface BgEvent {
  /** `cancel` = 被取消（长时任务没了）；`suspend` = 被挂起（暂时冻结） */
  kind: string;
  /** 原因码。取消时是 `ContinuousTaskCancelReason`，挂起时是 `ContinuousTaskSuspendReason` */
  reason: number;
  /** 原因的中文名。自己映射，不依赖枚举的英文标识 */
  reasonName: string;
  /** 补充说明。API 26 起有 `detailedReason` / `suspendMessage` */
  detail: string;
}

export class BackgroundService {
  private static running: boolean = false;
  /** 系统干预事件的回调。没人关心时是 undefined */
  private static listener: ((e: BgEvent) => void) | undefined = undefined;
  /** 已注册的回调引用。注销时要传**同一个**函数引用 */
  private static cancelCb: ((info: backgroundTaskManager.ContinuousTaskCancelInfo) => void) | undefined = undefined;
  private static suspendCb: ((info: backgroundTaskManager.ContinuousTaskSuspendInfo) => void) | undefined = undefined;
  /** 申请时用的上下文。系统取消后要能自己重新申请 */
  private static lastCtx: common.UIAbilityContext | undefined = undefined;

  static get isRunning(): boolean {
    return BackgroundService.running;
  }

  /**
   * 挂一个系统干预事件的监听。
   *
   * 传 undefined 取消监听。**只能有一个**——长时任务是全局资源，
   * 多个监听者会互相覆盖。
   */
  static setListener(cb: ((e: BgEvent) => void) | undefined): void {
    BackgroundService.listener = cb;
  }

  /** 申请后台运行。幂等：已持有就复用，不重复申请。 */
  static async start(ctx: common.UIAbilityContext): Promise<boolean> {
    BackgroundService.lastCtx = ctx;
    if (BackgroundService.running) {
      return true;
    }
    try {
      const target: Want = {
        bundleName: ctx.abilityInfo.bundleName,
        abilityName: ctx.abilityInfo.name
      };
      const info: wantAgent.WantAgentInfo = {
        wants: [target],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      };
      const agent: WantAgent = await wantAgent.getWantAgent(info);
      await backgroundTaskManager.startBackgroundRunning(
        ctx, backgroundTaskManager.BackgroundMode.AUDIO_PLAYBACK, agent);
      BackgroundService.running = true;
      BackgroundService.registerListeners();
      hilog.info(DOMAIN, TAG, '连续任务已申请');
      return true;
    } catch (e) {
      const be = e as BusinessError;
      // 9800005 = 已存在连续任务，视为持有
      if (be !== undefined && be.code === 9800005) {
        BackgroundService.running = true;
        BackgroundService.registerListeners();
        hilog.info(DOMAIN, TAG, '连续任务已存在(9800005)，复用');
        return true;
      }
      hilog.error(DOMAIN, TAG, '连续任务申请失败: %{public}s', (e as Error).message);
      return false;
    }
  }

  /** 释放后台运行。失败不抛——释放失败不影响用户当前操作。 */
  static async stop(ctx: common.UIAbilityContext): Promise<void> {
    BackgroundService.unregisterListeners();
    if (!BackgroundService.running) {
      return;
    }
    try {
      await backgroundTaskManager.stopBackgroundRunning(ctx);
      hilog.info(DOMAIN, TAG, '连续任务已释放');
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '释放连续任务失败: %{public}s', (e as Error).message);
    }
    BackgroundService.running = false;
  }

  /**
   * 系统把长时任务收走之后，自己再申请一次。
   *
   * 官方要求：「音频重启播放时，需要再次申请长时任务」。
   * 音频焦点被打断（来电、别的 App 播媒体）时系统会这么干，
   * 不重申请的话，音频恢复了但进程没有保活资格，一会又被挂起。
   *
   * @return 是否重新拿到
   */
  static async reacquire(): Promise<boolean> {
    const ctx: common.UIAbilityContext | undefined = BackgroundService.lastCtx;
    if (ctx === undefined) {
      return false;
    }
    // 先把本地状态清掉，否则 start() 会因为 running=true 直接返回 true
    BackgroundService.running = false;
    BackgroundService.unregisterListeners();
    const ok: boolean = await BackgroundService.start(ctx);
    hilog.info(DOMAIN, TAG, '重新申请长时任务 %{public}s', ok ? '成功' : '失败');
    return ok;
  }

  // ============================ 系统干预回调 ============================

  /**
   * 注册系统的取消 / 挂起回调。
   *
   * 幂等：重复调用只更新回调，不重复注册（`on` 重复注册会收到多次事件）。
   */
  private static registerListeners(): void {
    if (BackgroundService.cancelCb !== undefined) {
      return;
    }
    const cancelCb = (info: backgroundTaskManager.ContinuousTaskCancelInfo): void => {
      const name: string = BackgroundService.cancelReasonName(info.reason);
      const detail: string = info.detailedReason === undefined
        ? '' : ('详细原因码 ' + info.detailedReason);
      hilog.error(DOMAIN, TAG, '长时任务被取消 reason=%{public}d(%{public}s) %{public}s',
        info.reason, name, detail);
      BackgroundService.running = false;
      BackgroundService.emit('cancel', info.reason, name, detail);
    };
    const suspendCb = (info: backgroundTaskManager.ContinuousTaskSuspendInfo): void => {
      const name: string = BackgroundService.suspendReasonName(info.suspendReason);
      const msg: string = info.suspendMessage === undefined ? '' : info.suspendMessage.message;
      hilog.warn(DOMAIN, TAG, '长时任务被挂起 reason=%{public}d(%{public}s) %{public}s',
        info.suspendReason, name, msg);
      BackgroundService.emit('suspend', info.suspendReason, name, msg);
    };
    try {
      backgroundTaskManager.on('continuousTaskCancel', cancelCb);
      backgroundTaskManager.on('continuousTaskSuspend', suspendCb);
      BackgroundService.cancelCb = cancelCb;
      BackgroundService.suspendCb = suspendCb;
      hilog.info(DOMAIN, TAG, '长时任务取消/挂起回调已注册');
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '注册取消/挂起回调失败: %{public}s', (e as Error).message);
    }
  }

  /** 注销回调。`off` 在没注册过时会抛 401，忽略即可 */
  private static unregisterListeners(): void {
    const cancelCb = BackgroundService.cancelCb;
    if (cancelCb !== undefined) {
      try {
        backgroundTaskManager.off('continuousTaskCancel', cancelCb);
      } catch (e) { /* 没注册过，忽略 */ }
      BackgroundService.cancelCb = undefined;
    }
    const suspendCb = BackgroundService.suspendCb;
    if (suspendCb !== undefined) {
      try {
        backgroundTaskManager.off('continuousTaskSuspend', suspendCb);
      } catch (e) { /* 没注册过，忽略 */ }
      BackgroundService.suspendCb = undefined;
    }
  }

  /** 把系统事件转给上层（谁关心谁监听） */
  private static emit(kind: string, reason: number, name: string, detail: string): void {
    const cb = BackgroundService.listener;
    if (cb === undefined) {
      return;
    }
    const e: BgEvent = { kind: kind, reason: reason, reasonName: name, detail: detail };
    try {
      cb(e);
    } catch (err) {
      hilog.error(DOMAIN, TAG, '长时任务事件回调抛错: %{public}s', (err as Error).message);
    }
  }

  /** 取消原因码 → 中文名。自己映射，不依赖枚举的英文标识 */
  private static cancelReasonName(r: number): string {
    if (r === backgroundTaskManager.ContinuousTaskCancelReason.USER_CANCEL) {
      return '用户取消';
    }
    if (r === backgroundTaskManager.ContinuousTaskCancelReason.SYSTEM_CANCEL) {
      return '系统取消';
    }
    if (r === backgroundTaskManager.ContinuousTaskCancelReason.USER_CANCEL_REMOVE_NOTIFICATION) {
      return '用户移除通知';
    }
    if (r === backgroundTaskManager.ContinuousTaskCancelReason.SYSTEM_CANCEL_DATA_TRANSFER_LOW_SPEED) {
      return '数据传输速率过低';
    }
    if (r === backgroundTaskManager.ContinuousTaskCancelReason.SYSTEM_CANCEL_AUDIO_PLAYBACK_NOT_USE_AVSESSION) {
      return '未接入 AVSession';
    }
    if (r === backgroundTaskManager.ContinuousTaskCancelReason.SYSTEM_CANCEL_AUDIO_PLAYBACK_NOT_RUNNING) {
      return '音视频未在播放';
    }
    if (r === backgroundTaskManager.ContinuousTaskCancelReason.SYSTEM_CANCEL_AUDIO_RECORDING_NOT_RUNNING) {
      return '音频录制未在进行';
    }
    if (r === backgroundTaskManager.ContinuousTaskCancelReason.SYSTEM_CANCEL_NOT_USE_LOCATION) {
      return '未使用定位服务';
    }
    if (r === backgroundTaskManager.ContinuousTaskCancelReason.SYSTEM_CANCEL_NOT_USE_BLUETOOTH) {
      return '未使用蓝牙';
    }
    if (r === backgroundTaskManager.ContinuousTaskCancelReason.SYSTEM_CANCEL_USE_ILLEGALLY) {
      return '使用方式不符合长时任务约束';
    }
    return '未知原因';
  }

  /** 挂起原因码 → 中文名 */
  private static suspendReasonName(r: number): string {
    if (r === backgroundTaskManager.ContinuousTaskSuspendReason.SYSTEM_SUSPEND_DATA_TRANSFER_LOW_SPEED) {
      return '数据传输速率过低';
    }
    if (r === backgroundTaskManager.ContinuousTaskSuspendReason.SYSTEM_SUSPEND_AUDIO_PLAYBACK_NOT_USE_AVSESSION) {
      return '未接入 AVSession';
    }
    if (r === backgroundTaskManager.ContinuousTaskSuspendReason.SYSTEM_SUSPEND_AUDIO_PLAYBACK_NOT_RUNNING) {
      return '音视频未在播放';
    }
    if (r === backgroundTaskManager.ContinuousTaskSuspendReason.SYSTEM_SUSPEND_AUDIO_RECORDING_NOT_RUNNING) {
      return '音频录制未在进行';
    }
    if (r === backgroundTaskManager.ContinuousTaskSuspendReason.SYSTEM_SUSPEND_LOCATION_NOT_USED) {
      return '未使用定位服务';
    }
    if (r === backgroundTaskManager.ContinuousTaskSuspendReason.SYSTEM_SUSPEND_SYSTEM_LOAD_WARNING) {
      return '系统负载告警';
    }
    if (r === backgroundTaskManager.ContinuousTaskSuspendReason.SYSTEM_SUSPEND_AUDIO_PLAYBACK_MUTE) {
      return '音频播放被静音';
    }
    if (r === backgroundTaskManager.ContinuousTaskSuspendReason.SYSTEM_SUSPEND_USED_ILLEGALLY) {
      return '使用方式不符合长时任务约束';
    }
    return '未知原因';
  }
}
