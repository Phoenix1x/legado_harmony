/**
 * 单元测试：批量写库（`data/Db.ets` 的 `batchInsert` / 事务）。
 *
 * ## 为什么必须有
 *
 * 「点搜索结果加入书架要等好几秒」的根因之一，是一本 2,500 章的书
 * `await insert()` 逐条写 2,500 次。改成 `batchInsert` + 事务之后，
 * 这条路径的正确性必须钉住——**写快了但写漏了**是最难发现的回归：
 * 书在书架上、目录却少一半，用户翻到中间才发现。
 *
 * 覆盖：
 * 1. 一千行整批插入，行数与 idx 范围都正确（含 200 行分片边界）。
 * 2. 空数组是合法的（零行、不抛错）。
 * 3. 事务里插入后回滚，数据不落库（刷新目录/换源失败必须整份回滚）。
 * 4. 事务里插入后提交，数据落库。
 *
 * 用隔离库 `p0-test-batch.db`，跑完删掉，不碰用户数据（AGENTS §2.1b）。
 */

import { describe, it, expect, beforeAll, afterAll } from '@ohos/hypium';
import { abilityDelegatorRegistry } from '@kit.TestKit';
import { relationalStore } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { Db, Row } from 'appcore';

const TEST_DB: string = 'p0-test-batch.db';
const BOOK_ID: number = 900001;

function ctx(): common.Context {
  return abilityDelegatorRegistry.getAbilityDelegator()
    .getAppContext().getApplicationContext().createModuleContext('entry');
}

/** 造 n 行 chapter 的 ValuesBucket */
function chapterRows(n: number, bookId: number): relationalStore.ValuesBucket[] {
  const rows: relationalStore.ValuesBucket[] = [];
  for (let i = 0; i < n; i++) {
    const v: relationalStore.ValuesBucket = {
      'book_id': bookId,
      'idx': i,
      'name': '第 ' + (i + 1) + ' 章',
      'url': 'https://batch.invalid/c/' + i
    };
    rows.push(v);
  }
  return rows;
}

async function countChapters(bookId: number): Promise<number> {
  const v: relationalStore.ValueType | undefined = await Db.get().scalar(
    'SELECT COUNT(*) FROM chapter WHERE book_id = ?', [bookId]);
  return v === undefined ? 0 : Number(v);
}

export default function dbBatchTest() {
  describe('dbBatch', () => {
    beforeAll(async () => {
      await Db.get().init(ctx(), TEST_DB);
      await Db.get().exec('DELETE FROM chapter WHERE book_id = ?', [BOOK_ID]);
    });

    afterAll(async () => {
      await Db.get().exec('DELETE FROM chapter WHERE book_id = ?', [BOOK_ID]);
      await Db.get().close();
      await relationalStore.deleteRdbStore(ctx(), TEST_DB);
    });

    it('整批插入 1000 行，行数与 idx 范围正确（跨 200 行分片）', 0, async () => {
      await Db.get().exec('DELETE FROM chapter WHERE book_id = ?', [BOOK_ID]);
      const n: number = await Db.get().batchInsert('chapter', chapterRows(1000, BOOK_ID));
      expect(n).assertEqual(1000);
      expect(await countChapters(BOOK_ID)).assertEqual(1000);
      const rows: Row[] = await Db.get().query(
        'SELECT MIN(idx) AS lo, MAX(idx) AS hi FROM chapter WHERE book_id = ?', [BOOK_ID]);
      expect(Number(rows[0].get('lo'))).assertEqual(0);
      expect(Number(rows[0].get('hi'))).assertEqual(999);
    });

    it('空数组返回 0，不抛错', 0, async () => {
      const n: number = await Db.get().batchInsert('chapter', []);
      expect(n).assertEqual(0);
    });

    it('事务回滚后数据不落库', 0, async () => {
      await Db.get().exec('DELETE FROM chapter WHERE book_id = ?', [BOOK_ID]);
      await Db.get().begin();
      try {
        await Db.get().batchInsert('chapter', chapterRows(300, BOOK_ID));
        throw new Error('模拟抓取失败');
      } catch (e) {
        await Db.get().rollback();
      }
      expect(await countChapters(BOOK_ID)).assertEqual(0);
    });

    it('事务提交后数据落库', 0, async () => {
      await Db.get().exec('DELETE FROM chapter WHERE book_id = ?', [BOOK_ID]);
      await Db.get().begin();
      await Db.get().batchInsert('chapter', chapterRows(250, BOOK_ID));
      await Db.get().commit();
      expect(await countChapters(BOOK_ID)).assertEqual(250);
    });

    it('空书名命中的空串不进入 chapter（batchInsert 不做业务校验）', 0, async () => {
      // 这条只是钉住「batchInsert 原样写」的语义：业务校验必须在调用方做，
      // 别指望底层过滤。留作对照，避免以后有人往 Db 层塞业务规则。
      await Db.get().exec('DELETE FROM chapter WHERE book_id = ?', [BOOK_ID]);
      const rows: relationalStore.ValuesBucket[] = [{
        'book_id': BOOK_ID, 'idx': 0, 'name': '', 'url': 'https://batch.invalid/empty'
      }];
      const n: number = await Db.get().batchInsert('chapter', rows);
      expect(n).assertEqual(1);
      expect(await countChapters(BOOK_ID)).assertEqual(1);
    });
  });
}
