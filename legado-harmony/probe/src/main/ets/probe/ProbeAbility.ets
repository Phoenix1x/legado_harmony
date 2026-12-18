/**
 * 探针台 Ability（独立窗口）。
 *
 * ## 为什么单独一个 Ability
 *
 * 探针台是开发期回归工具，整页固定浅色，和主 App 的主题体系无关。
 * 放在 EntryAbility 里会带来两个麻烦：
 * 1. 深色模式下它的浅底需要黑图标，成了主链路唯一的例外分支；
 * 2. `Immersive` 的窗口引用是**进程级静态**，两个 Ability 共调会互相覆盖
 *    （探针台退出后，主窗口的 `setBars` 会打到已销毁的窗口上）。
 *
 * 所以这里自持窗口，完全不 import `Immersive` / `ThemeSync`：
 * - 全屏布局让状态栏/手势条透明，页面沿用主 App 量好的 `insetTop/BottomSignal` 做内边距；
 * - 系统栏图标恒为深色（探针台永远是浅色底）。
 *
 * 退出（`terminateSelf` / 系统返回键）不影响主 App：主窗口的系统栏属性从未被改过。
 */

import { UIAbility } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BackgroundService } from 'appcore';
import { TtsService } from 'appcore';

const DOMAIN: number = 0x0F0F;
const TAG: string = 'ProbeAbility';

export default class ProbeAbility extends UIAbility {
  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('probe/ProbePage', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, '加载探针台失败: %{public}s', JSON.stringify(err));
        return;
      }
      this.applyChrome();
    });
  }

  /** 探针台自己的窗口外观。不碰 `Immersive` 的进程级单例 */
  private async applyChrome(): Promise<void> {
    try {
      const w: window.Window = await window.getLastWindow(this.context);
      await w.setWindowLayoutFullScreen(true);
      await w.setWindowSystemBarProperties({
        statusBarColor: '#00000000',
        statusBarContentColor: '#FF000000',
        navigationBarColor: '#00000000',
        navigationBarContentColor: '#FF000000'
      });
    } catch (e) {
      hilog.error(DOMAIN, TAG, '设置探针台窗口失败: %{public}s', (e as Error).message);
    }
  }

  onDestroy(): void {
    // 探针可能留下长时任务或正在朗读，退出时收干净，别让主 App 背锅
    BackgroundService.stop(this.context).catch((): void => {});
    TtsService.get().stop();
    hilog.info(DOMAIN, TAG, '探针台已退出');
  }
}
