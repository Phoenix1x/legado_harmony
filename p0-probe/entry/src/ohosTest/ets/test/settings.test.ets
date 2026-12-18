/**
 * 单元测试：偏好读写的内存缓存（`data/Settings.ets`）。
 *
 * ## 为什么要有
 *
 * 偏好是「高频读、低频写」：进一次阅读页要读 9~11 个键。走 DB 就是 9~11 次 IPC，
 * 而且异步 RDB 上「写完立刻读」本来就不成立——曾经因此出现「切深空要点两遍」。
 * 现在内存是唯一事实源，DB 只负责持久化，这里把这条契约钉死：
 *
 * - 写：先更内存，读者立刻能拿到新值（不等落库）
 * - 读：命中内存就不碰库；未命中才回源并回填
 * - 落盘：`flush()` 之后关库重开，值还在（等价于重启进程）
 * - 失效：`invalidate()` 之后回源，能读到绕过 Settings 直接改库的值
 *
 * ## 为什么不碰用户数据
 *
 * `Db.init(ctx, name)` 用独立库名 `p0-test-settings.db`，
 * 测试结束 `deleteRdbStore` 删掉。生产库 `legado.db` 全程不打开。
 */

import { describe, it, expect, beforeAll, afterAll, beforeEach } from '@ohos/hypium';
import { abilityDelegatorRegistry } from '@kit.TestKit';
import { relationalStore } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { Db } from 'appcore';
import { Settings } from 'appcore';

const TEST_DB: string = 'p0-test-settings.db';

/**
 * 测试用 context。
 *
 * 不能直接用 `getAppContext()`——它不是模块级 Context，交给
 * `relationalStore.getRdbStore` 会报 `Parameter error.Illegal context`。
 * 照 `OpenHarmonyTestRunner` 的取法：ApplicationContext → createModuleContext。
 */
function appContext(): common.Context {
  return abilityDelegatorRegistry.getAbilityDelegator()
    .getAppContext().getApplicationContext().createModuleContext('entry');
}

/** 清空测试库并丢弃缓存；`Db` 可能被上一个用例关过，重新打开 */
async function resetStore(): Promise<void> {
  await Db.get().init(appContext(), TEST_DB);
  await Db.get().exec('DELETE FROM settings');
  Settings.invalidate();
}

export default function settingsTest() {
  describe('settings', () => {
    beforeAll(async () => {
      await resetStore();
    });

    afterAll(async () => {
      await Db.get().close();
      await relationalStore.deleteRdbStore(appContext(), TEST_DB);
    });

    beforeEach(async () => {
      await resetStore();
    });

    it('新键写入后能读回，且确实落了库', 0, async () => {
      await Settings.set('t.new', 'v1');
      expect(await Settings.getStr('t.new', '')).assertEqual('v1');
      // 丢掉缓存再读一次，证明 DB 里也有（不是只改了内存）
      Settings.invalidate();
      expect(await Settings.getStr('t.new', '')).assertEqual('v1');
    });

    it('同一个键覆盖写，缓存与库都是最后一个值', 0, async () => {
      await Settings.set('t.dup', 'a');
      await Settings.set('t.dup', 'b');
      expect(await Settings.getStr('t.dup', '')).assertEqual('b');
      // upsert 若失效（比如退回普通 insert），库里会留着 a
      Settings.invalidate();
      expect(await Settings.getStr('t.dup', '')).assertEqual('b');
    });

    it('未预载时从库回填（懒加载）', 0, async () => {
      // 绕过 Settings 直接写库，确保缓存里没有这个键
      await Db.get().exec(`INSERT OR REPLACE INTO settings (key, value) VALUES ('t.lazy', 'from-db')`);
      Settings.invalidate();
      expect(await Settings.getStr('t.lazy', '')).assertEqual('from-db');
    });

    it('写后不等落库就能读到新值', 0, async () => {
      const p: Promise<void> = Settings.set('t.race', 'new');
      expect(await Settings.getStr('t.race', '')).assertEqual('new');
      await p;
    });

    it('命中内存后不再查库；invalidate 之后回源', 0, async () => {
      await Settings.set('t.hit', 'old');
      // 绕过 Settings 改库：缓存还在，所以读到的仍是 old
      await Db.get().exec(`UPDATE settings SET value = 'new' WHERE key = 't.hit'`);
      expect(await Settings.getStr('t.hit', '')).assertEqual('old');
      Settings.invalidate();
      expect(await Settings.getStr('t.hit', '')).assertEqual('new');
    });

    it('flush 后关库重开，值仍在（等价于重启进程）', 0, async () => {
      await Settings.set('t.persist', 'v9');
      await Settings.flush();
      await Db.get().close();
      Settings.invalidate();
      await Db.get().init(appContext(), TEST_DB);
      expect(await Settings.getStr('t.persist', '')).assertEqual('v9');
    });
  });
}
