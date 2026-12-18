/**
 * 单元测试：主题切换的「广播 / 落盘」顺序（`common/ThemeSync.ets`）。
 *
 * ## 为什么要有
 *
 * 真 bug：点阅读菜单里的「深空」要点两遍才生效，切回浅色也一样。
 *
 * 根因是顺序：`applyTheme` 先 `await Settings.set(K_LAST_LIGHT)` 再
 * `push()`，而 `push()` 里的 `darkSignal.set()` 会**同步**通知 `Reader`；
 * 那个回调回读 DB 里的 `reader.themeIdx` —— 此刻 `ReaderPrefs.saveTheme`
 * 那条异步写还没落库，读到旧值，把刚选的主题冲回去。只有进出深空才会翻
 * `darkSignal`，所以只有那一颗按钮需要点两遍。
 *
 * ## 测什么
 *
 * 页面侧的 `@Watch` 无法在单测里跑，但它的**前提**可以钉死：
 * `applyTheme` 必须在任何 `await` 之前，就把「当前主题」和「全局深浅色」
 * 放进内存态。谁要是把 `push()` 挪回落盘之后，下面第一条断言立刻失败。
 *
 * 单测环境里 DB 未初始化，`Settings.set` 自己吞异常（`Settings` 内部两层
 * try/catch），所以这些用例不依赖设备存储。
 */

import { describe, it, expect } from '@ohos/hypium';
import { ThemeSync } from 'appcore';
import { AppTheme } from 'appcore';

export default function themeSyncTest() {
  describe('themeSync', () => {
    it('applyTheme 在任何 await 之前就落地内存态与深浅色', 0, async () => {
      await ThemeSync.applyTheme(0);
      // 故意不 await：push 若被挪到落盘之后，这两条当场失败
      const p: Promise<void> = ThemeSync.applyTheme(2);
      expect(ThemeSync.currentTheme()).assertEqual(2);
      expect(AppTheme.isDark()).assertTrue();
      await p;
    });

    it('从深空切回浅色同样即时，不需要点第二遍', 0, async () => {
      await ThemeSync.applyTheme(2);
      const p: Promise<void> = ThemeSync.applyTheme(1);
      expect(ThemeSync.currentTheme()).assertEqual(1);
      expect(AppTheme.isDark()).assertFalse();
      await p;
    });

    it('currentTheme 读内存态，不依赖 DB 是否已落库', 0, async () => {
      // 页面 @Watch 若回读 settings，在这个环境里只会拿到默认值 0
      await ThemeSync.applyTheme(3);
      expect(ThemeSync.currentTheme()).assertEqual(3);
    });
  });
}
