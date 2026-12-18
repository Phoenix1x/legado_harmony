/**
 * 沉浸式（状态栏 / 导航栏）。
 *
 * ## 目标
 *
 * 上面那条灰带（状态栏）和下面的手势条（导航指示条）都**透明**，
 * 页面背景一直铺到屏幕边缘；内容（标题、正文、按钮）再往里缩，
 * 不被时间、电量、手势条压住。
 *
 * ## 单一职责：谁调谁
 *
 * 这里的 API 分成两半，调用方各只有一个：
 *
 * | 动作 | 唯一调用方 | 频率 |
 * |---|---|---|
 * | `setup(ctx, dark)` 铺满窗口 + 量避让区 + 首次配色 | `EntryAbility.onWindowStageCreate` | 进程生命周期一次 |
 * | `setBars(dark)` 只换系统栏图标颜色 | `ThemeSync.push()` | 主题真正变化时 |
 * | `reset()` 清掉窗口引用 | `EntryAbility.onWindowStageDestroy` | 窗口销毁时 |
 *
 * **页面（`pages/*`）一律不调**。原因：
 * - 铺满窗口只需要一次，页面里的调用 99% 是空转；
 * - 图标颜色的事实源只有一个（`darkSignal`），漏改说明链路坏了，
 *   页面兜底只会把坏链路藏起来；
 * - 探针台是**独立 Ability**，自己持窗口，不走这里（见 `probe/ProbeAbility.ets`）。
 *   这个类里的 `win / layoutDone / barsDone` 是**进程级静态**，
 *   两个 Ability 共调会互相覆盖窗口引用。
 *
 * ## 两步，缺一不可
 *
 * 1. `setWindowLayoutFullScreen(true)` —— 让窗口铺满整个屏幕。
 *    不调这个，ArkUI 会自动把内容区裁到系统栏以内，背景永远到不了边缘。
 * 2. `setWindowSystemBarProperties({ statusBarColor: '#00000000', ... })` ——
 *    把两条栏的背景刷成透明，并指定**图标颜色**。
 *
 * 代价：铺满之后没有任何东西替你避让，页面必须自己留出 inset。
 * 所以这里把两条栏的高度算好写进 `insetTopSignal / insetBottomSignal`，
 * 页面订阅后重排（`bind` 会立即回调当前值，不会出现"先按 0 排一次再跳"）。
 *
 * ## 三个坑
 *
 * - **图标颜色必须跟着背景走**。浅色主题用深色图标（`#000000`），
 *   深空主题必须切成浅色（`#FFFFFF`），否则白色背景上的白字直接看不见。
 * - `getWindowAvoidArea` 是**同步**的（API 26 实测），不用 await；
 *   但 `getLastWindow` 是异步的，所以整个初始化是 async。
 * - 只在**首次**调 `setWindowLayoutFullScreen`：它带一次窗口重排，
 *   每次进页面都调会闪一下。
 */

import { window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { insetBottomSignal, insetTopSignal } from './Signals';

const DOMAIN: number = 0x0F0F;
const TAG: string = 'Immersive';

export class Immersive {
  private static win: window.Window | undefined = undefined;
  private static layoutDone: boolean = false;
  private static barsDone: boolean = false;
  private static lastDark: boolean = false;

  /**
   * 初始化窗口并设置系统栏配色。
   *
   * 只在 `EntryAbility.onWindowStageCreate` 调用。幂等：重复调用只更新图标颜色，
   * 不再重设全屏布局——`loadContent` 之前调一次避免首帧闪灰带，
   * 回调里再调一次兜底（万一那一刻窗口还没就绪）。
   *
   * @param dark 当前主题是否偏暗。决定系统栏图标用白还是黑。
   */
  static async setup(ctx: common.UIAbilityContext, dark: boolean): Promise<void> {
    if (!Immersive.layoutDone) {
      try {
        const w: window.Window = await window.getLastWindow(ctx);
        await w.setWindowLayoutFullScreen(true);
        // 同步取避让区：状态栏给 topRect，手势条给 bottomRect
        const sys: window.AvoidArea = w.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
        const nav: window.AvoidArea =
          w.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
        const top: number = Math.round(px2vp(sys.topRect.height));
        const bottom: number = Math.round(px2vp(nav.bottomRect.height));
        insetTopSignal.set(top);
        insetBottomSignal.set(bottom);
        Immersive.win = w;
        Immersive.layoutDone = true;
        hilog.info(DOMAIN, TAG, '沉浸式就绪 insetTop=%{public}d insetBottom=%{public}d', top, bottom);
      } catch (e) {
        hilog.error(DOMAIN, TAG, '设置沉浸式失败: %{public}s', (e as Error).message);
      }
    }
    await Immersive.setBars(dark);
  }

  /** 只换系统栏配色。`ThemeSync.push()` 是唯一调用方 */
  static async setBars(dark: boolean): Promise<void> {
    const w: window.Window | undefined = Immersive.win;
    if (w === undefined) {
      return;
    }
    if (Immersive.barsDone && Immersive.lastDark === dark) {
      return;
    }
    const fg: string = dark ? '#FFFFFFFF' : '#FF000000';
    try {
      await w.setWindowSystemBarProperties({
        statusBarColor: '#00000000',
        statusBarContentColor: fg,
        navigationBarColor: '#00000000',
        navigationBarContentColor: fg
      });
      Immersive.barsDone = true;
      Immersive.lastDark = dark;
      hilog.info(DOMAIN, TAG, '系统栏配色 → %{public}s', dark ? '浅色图标' : '深色图标');
    } catch (e) {
      hilog.error(DOMAIN, TAG, '设置系统栏失败: %{public}s', (e as Error).message);
    }
  }

  /**
   * 清掉窗口引用。
   *
   * 窗口销毁后 `win` 就失效了，下次 `onWindowStageCreate` 必须重新走完整 setup。
   * 不重置的话，重建的窗口会一直在等一个永远为 true 的 `layoutDone`。
   */
  static reset(): void {
    Immersive.win = undefined;
    Immersive.layoutDone = false;
    Immersive.barsDone = false;
    Immersive.lastDark = false;
  }
}
