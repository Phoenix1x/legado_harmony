/**
 * 系统能力验证：连续任务 / AVSession / 同步 HTTP。
 *
 * 为什么这三项必须一起验：
 * - 后台朗读要活下来，需要 audioPlayback 连续任务；
 * - 但 API 20+ 的 audioPlayback 任务若不同时持有 AVSession，会被系统判定
 *   SYSTEM_CANCEL_AUDIO_PLAYBACK_NOT_USE_AVSESSION 而取消（SDK 枚举里写着）；
 * - 书源规则是同步模型，legado 原实现用阻塞网络请求，
 *   移植后必须知道 requestSync 是否真的可用、以及它阻塞主线程的代价。
 */

import { common, wantAgent, WantAgent, Want } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { avSession } from '@kit.AVSessionKit';
import { http } from '@kit.NetworkKit';
import { deviceInfo as deviceInfoModule } from '@kit.BasicServicesKit';
import { LogBus, elapsed, fmtErr, BusinessErrorLike } from './ProbeCore';

export class SysBox {
  static taskRunning: boolean = false;
  static sessionReady: boolean = false;
  private static session: avSession.AVSession | undefined = undefined;

  /** 申请 audioPlayback 连续任务。成功只代表系统受理，不代表不会被业务校验取消。 */
  static async startContinuousTask(ctx: common.UIAbilityContext): Promise<string> {
    // 幂等：同一 UIAbility 只能有一个连续任务，重复申请会返回 9800005。
    if (SysBox.taskRunning) {
      return '连续任务已存在，复用（未重复申请）';
    }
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
    const t0: number = elapsed();
    try {
      const agent: WantAgent = await wantAgent.getWantAgent(info);
      await backgroundTaskManager.startBackgroundRunning(
        ctx, backgroundTaskManager.BackgroundMode.AUDIO_PLAYBACK, agent);
      SysBox.taskRunning = true;
      const cost: number = elapsed() - t0;
      LogBus.log('[task] startBackgroundRunning OK cost=' + cost + 'ms');
      return '连续任务申请成功 (AUDIO_PLAYBACK, ' + cost + 'ms)';
    } catch (e) {
      const be = e as BusinessErrorLike;
      const msg: string = fmtErr(e as Object);
      LogBus.log('[task] startBackgroundRunning FAILED ' + msg);
      // 9800005 = 已存在连续任务；视为"已持有"，不当作失败
      if (be.code === 9800005) {
        SysBox.taskRunning = true;
        return '连续任务已由系统确认存在 (9800005)，视为持有';
      }
      throw new Error('连续任务申请失败: ' + msg);
    }
  }

  static async stopContinuousTask(ctx: common.UIAbilityContext): Promise<string> {
    try {
      await backgroundTaskManager.stopBackgroundRunning(ctx);
      SysBox.taskRunning = false;
      LogBus.log('[task] stopBackgroundRunning OK');
      return '连续任务已停止';
    } catch (e) {
      const msg: string = fmtErr(e as Object);
      LogBus.log('[task] stopBackgroundRunning FAILED ' + msg);
      throw new Error('停止连续任务失败: ' + msg);
    }
  }

  /** 创建并激活 AVSession（audioPlayback 连续任务的配套要求）。 */
  static async createSession(ctx: common.UIAbilityContext): Promise<string> {
    // 幂等：一个进程只能有一个 AVSession，重复创建会返回 6600101 session is existed。
    if (SysBox.sessionReady) {
      return 'AVSession 已存在，复用（未重复创建）';
    }
    try {
      const s: avSession.AVSession = await avSession.createAVSession(ctx, 'legado-p0', 'audio');
      SysBox.session = s;
      const md: avSession.AVMetadata = {
        assetId: 'p0-asset-1',
        title: 'P0 后台朗读验证',
        artist: 'legado-harmony',
        album: 'probe'
      };
      await s.setAVMetadata(md);
      await s.activate();
      SysBox.sessionReady = true;
      LogBus.log('[avsession] create+setAVMetadata+activate OK');
      return 'AVSession 创建并激活成功 (tag=legado-p0, type=audio)';
    } catch (e) {
      const be = e as BusinessErrorLike;
      const msg: string = fmtErr(e as Object);
      LogBus.log('[avsession] FAILED ' + msg);
      if (be.code === 6600101) {
        SysBox.sessionReady = true;
        return 'AVSession 已由系统确认存在 (6600101)，视为持有';
      }
      throw new Error('AVSession 失败: ' + msg);
    }
  }

  static async destroySession(): Promise<string> {
    const s = SysBox.session;
    if (s === undefined) {
      return '无 session';
    }
    try {
      await s.destroy();
      SysBox.session = undefined;
      SysBox.sessionReady = false;
      LogBus.log('[avsession] destroy OK');
      return 'AVSession 已销毁';
    } catch (e) {
      const msg: string = fmtErr(e as Object);
      LogBus.log('[avsession] destroy FAILED ' + msg);
      throw new Error('销毁 AVSession 失败: ' + msg);
    }
  }

  /**
   * 同步 HTTP（API 26 新增的 HttpRequest.requestSync）。
   * 注意：这是 HttpRequest 的实例方法，不是 http.requestSync()。
   * 会阻塞调用线程，因此必须量出耗时。
   */
  static httpSync(url: string, timeoutMs: number): string {
    const client: http.HttpRequest = http.createHttp();
    const t0: number = elapsed();
    try {
      const resp: http.HttpResponse = client.requestSync(url, {
        method: http.RequestMethod.GET,
        connectTimeout: timeoutMs,
        readTimeout: timeoutMs,
        expectDataType: http.HttpDataType.STRING
      });
      const cost: number = elapsed() - t0;
      const body: string = resp.result as string;
      const info: string = 'requestSync OK url=' + url
        + ' code=' + resp.responseCode
        + ' cost=' + cost + 'ms'
        + ' bodyLen=' + body.length;
      LogBus.log('[http-sync] ' + info);
      LogBus.log('[http-sync] body[0..120]=' + body.substring(0, 120));
      return info;
    } catch (e) {
      const cost: number = elapsed() - t0;
      const msg: string = fmtErr(e as Object);
      LogBus.log('[http-sync] FAILED after ' + cost + 'ms ' + msg);
      throw new Error('requestSync 失败 (' + cost + 'ms): ' + msg);
    } finally {
      client.destroy();
    }
  }

  /** 异步 HTTP 对照（证明网络本身通，同步接口失败不是网络问题）。 */
  static async httpAsync(url: string, timeoutMs: number): Promise<string> {
    const client: http.HttpRequest = http.createHttp();
    const t0: number = elapsed();
    try {
      const resp: http.HttpResponse = await client.request(url, {
        method: http.RequestMethod.GET,
        connectTimeout: timeoutMs,
        readTimeout: timeoutMs,
        expectDataType: http.HttpDataType.STRING
      });
      const cost: number = elapsed() - t0;
      const body: string = resp.result as string;
      const info: string = 'request(异步) OK code=' + resp.responseCode
        + ' cost=' + cost + 'ms bodyLen=' + body.length;
      LogBus.log('[http-async] ' + info);
      return info;
    } catch (e) {
      const cost: number = elapsed() - t0;
      const msg: string = fmtErr(e as Object);
      LogBus.log('[http-async] FAILED after ' + cost + 'ms ' + msg);
      throw new Error('异步 request 失败 (' + cost + 'ms): ' + msg);
    } finally {
      client.destroy();
    }
  }

  static async goBackground(ctx: common.UIAbilityContext): Promise<string> {
    const t0: number = elapsed();
    try {
      await ctx.moveAbilityToBackground();
      LogBus.log('[life] moveAbilityToBackground OK at +' + (elapsed() - t0) + 'ms');
      return '已切到后台';
    } catch (e) {
      const msg: string = fmtErr(e as Object);
      LogBus.log('[life] moveAbilityToBackground FAILED ' + msg);
      throw new Error('切后台失败: ' + msg);
    }
  }

  /**
   * 回前台。
   * 实测 SDK 只提供 moveAbilityToBackground()，没有对应的 moveAbilityToForeground()，
   * 且后台应用自启受限，所以回前台只能手动操作（桌面图标 / 最近任务）。
   * 这里不做假实现，只返回提示，避免把"没这个 API"写成"已验证"。
   */
  static foregroundHint(): string {
    return 'SDK 无 moveAbilityToForeground()，回前台请手动点击桌面图标';
  }
  /** 设备信息（判断是否模拟器、系统版本）。 */
  static deviceInfo(): string {
    const parts: string[] = [];
    try {
      parts.push('model=' + deviceInfoModule.productModel);
      parts.push('brand=' + deviceInfoModule.brand);
      parts.push('osFull=' + deviceInfoModule.osFullName);
      parts.push('sdkApi=' + deviceInfoModule.sdkApiVersion);
      parts.push('deviceType=' + deviceInfoModule.deviceType);
      parts.push('marketName=' + deviceInfoModule.marketName);
    } catch (e) {
      parts.push('deviceInfo 读取异常: ' + fmtErr(e as Object));
    }
    return parts.join(' ');
  }
}
