/**
 * AvSessionService —— 媒体会话（锁屏控件 / 耳机线控 / 通知栏）。
 *
 * 为什么需要：
 *   只申请后台连续任务，切后台能继续播，但**锁屏上什么都没有**——
 *   用户看不到在播什么，也没法暂停/切章，耳机线控也不响应。
 *   AVSession 就是补这一块。
 *
 * P0 已验证（p0-verification-log §2）：
 * - `createAVSession` 需要 UIAbilityContext
 * - 重复创建返回 6600101（session 已存在），要当成功处理
 */

import { avSession } from '@kit.AVSessionKit';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { notificationManager } from '@kit.NotificationKit';

const DOMAIN: number = 0x0F0F;
const TAG: string = 'AvSession';

/** 锁屏/线控的控制指令回调 */
export interface AvSessionCallbacks {
  onPlay: () => void;
  onPause: () => void;
  onStop: () => void;
  onNext: () => void;
  onPrevious: () => void;
}

export class AvSessionService {
  private static inst: AvSessionService | undefined = undefined;
  private session: avSession.AVSession | undefined = undefined;
  private active: boolean = false;
  private cb: AvSessionCallbacks | undefined = undefined;
  /**
   * 本次会话生命周期里是否已请求过通知授权。
   *
   * `requestEnableNotification` 用户拒绝（1600004）后再调不会再弹窗、直接报错，
   * 没必要每轮朗读都调一遍；授权成功的调用也是幂等的。
   */
  private askedNotification: boolean = false;

  static get(): AvSessionService {
    if (AvSessionService.inst === undefined) {
      AvSessionService.inst = new AvSessionService();
    }
    return AvSessionService.inst;
  }

  get isActive(): boolean {
    return this.active;
  }

  /** 创建并激活会话。幂等：已激活就只更新回调。 */
  async start(ctx: common.UIAbilityContext, cb: AvSessionCallbacks): Promise<boolean> {
    this.cb = cb;
    if (this.active && this.session !== undefined) {
      return true;
    }
    try {
      this.session = await avSession.createAVSession(ctx, 'legado-harmony', 'audio');
      this.registerListeners();
      await this.session.activate();
      this.active = true;
      hilog.info(DOMAIN, TAG, '会话已激活');
      this.ensureNotification(ctx);
      return true;
    } catch (e) {
      const be = e as BusinessError;
      if (be !== undefined && be.code === 6600101) {
        // session 已存在：拿现有实例即可
        this.active = true;
        hilog.info(DOMAIN, TAG, '会话已存在(6600101)，复用');
        return true;
      }
      hilog.error(DOMAIN, TAG, '创建会话失败: %{public}s', (e as Error).message);
      return false;
    }
  }

  /**
   * 请求通知授权（不阻塞朗读）。
   *
   * API 20 起：接入 AVSession 后，长时任务模块**不再发通知栏通知**，
   * 媒体卡片由 AVSession 驱动——但前提是应用的通知开关是开的。
   * 全程 try-catch 静默：用户拒绝（1600004）或已拒绝后再调报错，
   * 都不影响朗读本身，只是通知栏/锁屏出不来卡片。
   */
  private ensureNotification(ctx: common.UIAbilityContext): void {
    if (this.askedNotification) {
      return;
    }
    this.askedNotification = true;
    notificationManager.requestEnableNotification(ctx).then((): void => {
      hilog.info(DOMAIN, TAG, '通知授权已开启');
    }).catch((e: BusinessError): void => {
      // 1600004 = 用户拒绝/曾拒绝；不弹错、不打断，hilog 留痕即可
      hilog.warn(DOMAIN, TAG, '通知授权未开启（%{public}d），锁屏/通知栏卡片可能不显示',
        e.code);
    });
  }

  /**
   * 更新锁屏/通知栏媒体卡片上显示的信息。
   *
   * `duration`（毫秒）不设的话卡片进度条一直是 `--:--`；
   * `mediaImage` 传封面 URL，渲染不出也不影响卡片出现（duration 才是关键）。
   */
  async updateMetadata(title: string, artist: string, subtitle: string,
    durationMs?: number, coverUri?: string): Promise<void> {
    if (this.session === undefined) {
      return;
    }
    try {
      const meta: avSession.AVMetadata = {
        assetId: 'legado-' + title,
        title: title,
        artist: artist,
        subtitle: subtitle
      };
      if (durationMs !== undefined && durationMs > 0) {
        meta.duration = durationMs;
      }
      if (coverUri !== undefined && coverUri.length > 0) {
        meta.mediaImage = coverUri;
      }
      await this.session.setAVMetadata(meta);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '更新元数据失败: %{public}s', (e as Error).message);
    }
  }

  /**
   * 更新播放状态**并带上播放进度**。
   *
   * 官方《音视频后台播放和长时任务的使用流程》明确要求：
   * 「应用播放状态（播放进度、状态、倍速等）也需**及时**通过 setAVPlaybackState
   * 更新播放相关的状态」。
   *
   * 只在开始时设一次 PLAY 不够——系统要靠这个状态判断「你是不是真的在播」，
   * 状态长期不更新会被判成 `SYSTEM_CANCEL_AUDIO_PLAYBACK_NOT_RUNNING`
   * （音视频未在播放）而收走长时任务。
   *
   * @param elapsedMs 播放位置（毫秒）。传 −1 表示这次不更新位置
   */
  async setPlaybackState(playing: boolean, elapsedMs: number): Promise<void> {
    if (this.session === undefined) {
      return;
    }
    try {
      const state: avSession.AVPlaybackState = {
        state: playing
          ? avSession.PlaybackState.PLAYBACK_STATE_PLAY
          : avSession.PlaybackState.PLAYBACK_STATE_PAUSE
      };
      if (elapsedMs >= 0) {
        state.position = { elapsedTime: elapsedMs, updateTime: Date.now() };
      }
      await this.session.setAVPlaybackState(state);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '更新播放状态失败: %{public}s', (e as Error).message);
    }
  }

  /**
   * 暂停：只把播放状态置 PAUSE，**会话保留**——
   * 播控中心/通知卡片显示暂停态但不消失，用户随时能点播放续读。
   */
  async pause(): Promise<void> {
    if (this.session === undefined) {
      return;
    }
    try {
      await this.session.setAVPlaybackState({
        state: avSession.PlaybackState.PLAYBACK_STATE_PAUSE
      });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '置暂停态失败: %{public}s', (e as Error).message);
    }
  }

  /** 释放会话 */
  async stop(): Promise<void> {
    if (this.session === undefined) {
      return;
    }
    try {
      await this.session.setAVPlaybackState({
        state: avSession.PlaybackState.PLAYBACK_STATE_STOP
      });
      await this.session.deactivate();
      await this.session.destroy();
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '释放会话失败: %{public}s', (e as Error).message);
    }
    this.session = undefined;
    this.active = false;
    this.askedNotification = false;
    this.cb = undefined;
  }

  /** 把锁屏/线控的指令转给业务层 */
  private registerListeners(): void {
    if (this.session === undefined) {
      return;
    }
    const s: avSession.AVSession = this.session;
    s.on('play', (): void => {
      const c = this.cb;
      if (c !== undefined) { c.onPlay(); }
    });
    s.on('pause', (): void => {
      const c = this.cb;
      if (c !== undefined) { c.onPause(); }
    });
    s.on('stop', (): void => {
      const c = this.cb;
      if (c !== undefined) { c.onStop(); }
    });
    s.on('playNext', (): void => {
      const c = this.cb;
      if (c !== undefined) { c.onNext(); }
    });
    s.on('playPrevious', (): void => {
      const c = this.cb;
      if (c !== undefined) { c.onPrevious(); }
    });
  }
}
