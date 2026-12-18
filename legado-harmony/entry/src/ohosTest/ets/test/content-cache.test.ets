/**
 * 单元测试：正文缓存的「抓取逻辑版本」失效机制。
 *
 * ## 为什么必须有这条
 *
 * 回归 bug：某本连载书第 376 章最后一句话在用户手机上一直不显示。
 * 排查结论：站点把这一章拆成 3 页，抓取逻辑修好之后**新抓**的正文是完整的
 * （模拟器实测 3 页都抓到、末句在库；完整正文在阅读页 9/9 页也能显示末句）；
 * 用户手机上不显示，是因为这一章是修复前缓存的旧正文——正文缓存按 URL 永久保留，
 * 抓取逻辑改了也不会重新抓。
 *
 * 修法：给正文缓存加一个「抓取逻辑版本」。版本号变化时，下次进阅读页清一次缓存，
 * 旧章按需重抓。这条单测钉住三件事：老库（无版本记录）要清、旧版本要清、
 * 版本一致时不能误清。
 *
 * 用隔离库 `p0-test-cache.db`，跑完删掉，不碰用户库。
 */

import { describe, it, expect, beforeAll, afterAll } from '@ohos/hypium';
import { abilityDelegatorRegistry } from '@kit.TestKit';
import { relationalStore } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { Db, Row, ContentCache } from 'appcore';

const TEST_DB: string = 'p0-test-cache.db';
const URL_A: string = 'http://cachetest.invalid/a';
const URL_B: string = 'http://cachetest.invalid/b';

/** 碰 DB 必须用模块级 Context（直接用 getAppContext() 会报 Illegal context） */
function ctx(): common.Context {
  return abilityDelegatorRegistry.getAbilityDelegator()
    .getAppContext().getApplicationContext().createModuleContext('entry');
}

/** 造一条缓存正文 */
async function seed(url: string): Promise<void> {
  const values: relationalStore.ValuesBucket = {
    'url': url,
    'book_id': 0,
    'body': '测试正文：最后一句话在这里。',
    'enc': 'raw',
    'bytes': 18,
    'created_at': 0,
    'used_at': 0
  };
  await Db.get().insert('content_cache', values);
}

async function cacheCount(): Promise<number> {
  const v: relationalStore.ValueType | undefined =
    await Db.get().scalar('SELECT COUNT(*) FROM content_cache');
  return v === undefined ? 0 : Number(v);
}

async function versionOf(): Promise<string> {
  const rows: Row[] = await Db.get().query('SELECT value FROM settings WHERE key = ?',
    ['content.cache.version']);
  if (rows.length === 0) { return ''; }
  const v = rows[0].get('value');
  return v === undefined || v === null ? '' : String(v);
}

async function setVersion(v: string): Promise<void> {
  await Db.get().exec('INSERT OR REPLACE INTO settings (key, value) VALUES (?, ?)',
    ['content.cache.version', v]);
}

async function reset(): Promise<void> {
  await Db.get().exec('DELETE FROM content_cache');
  await Db.get().exec('DELETE FROM settings WHERE key = ?', ['content.cache.version']);
}

export default function contentCacheTest() {
  describe('contentCacheVersion', () => {
    beforeAll(async () => {
      // 上一个测试类可能在另一个隔离库上留着句柄；先关掉再开本库
      await Db.get().close();
      await Db.get().init(ctx(), TEST_DB);
      await reset();
    });

    afterAll(async () => {
      await Db.get().close();
      await relationalStore.deleteRdbStore(ctx(), TEST_DB);
    });

    it('老库没有版本记录：清空正文缓存并写入当前版本', 0, async () => {
      await reset();
      await seed(URL_A);
      expect(await cacheCount()).assertEqual(1);

      await ContentCache.invalidateIfVersionChanged();

      expect(await cacheCount()).assertEqual(0);
      expect(await versionOf()).assertEqual(String(ContentCache.cacheVersion()));
    });

    it('版本号落后（抓取逻辑改过）：清空缓存并升级版本号', 0, async () => {
      await reset();
      await setVersion('1');
      await seed(URL_A);
      await seed(URL_B);
      expect(await cacheCount()).assertEqual(2);

      await ContentCache.invalidateIfVersionChanged();

      expect(await cacheCount()).assertEqual(0);
      expect(await versionOf()).assertEqual(String(ContentCache.cacheVersion()));
    });

    it('版本号一致：保留缓存，不重复清空', 0, async () => {
      await reset();
      await setVersion(String(ContentCache.cacheVersion()));
      await seed(URL_A);
      await seed(URL_B);

      await ContentCache.invalidateIfVersionChanged();

      expect(await cacheCount()).assertEqual(2);
    });
  });
}
