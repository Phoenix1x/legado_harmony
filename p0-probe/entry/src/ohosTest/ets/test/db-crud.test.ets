/**
 * 单元测试：Db 层 CRUD / 联查 / 持久化（从探针 `DbProbe` 迁入）。
 *
 * 探针原来要「跑一次、看屏幕、再跑一次，比较运行前的 count」才能证明持久化；
 * 这里用**隔离库**做等价验证：
 *   写入 → `Db.close()`（等价进程退出）→ `init()` 同库名重开 → 数据还在。
 * 库名固定 `p0-test-crud.db`，跑完 `deleteRdbStore` 删除，全程不碰用户库 `legado.db`。
 *
 * 为什么文件里的 URL 用 `crudtest.invalid`：真实域名会被探针曾经的
 * `DELETE FROM book_source WHERE url=?` 误删用户真实书源；假域名不可能撞上真实站点
 * （AGENTS.md §5「跑完探针 34 书架变空」）。
 */

import { describe, it, expect, beforeAll, afterAll } from '@ohos/hypium';
import { abilityDelegatorRegistry } from '@kit.TestKit';
import { relationalStore } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { Db, Row } from 'appcore';

const TEST_DB: string = 'p0-test-crud.db';
const TEST_SOURCE_URL: string = 'http://crudtest.invalid/test-source';
const SOURCE_NAME: string = '测试书源';
const TEST_BOOK_URL: string = 'http://crudtest.invalid/book/1';
const BOOK_NAME: string = '[单测] 测试书';

/** 测试用到的自增 id，由前面的用例写入、后面的用例复用（与探针的先后顺序一致） */
let sourceId: number = 0;
let bookId: number = 0;

/** 碰 DB 必须用模块级 Context（直接用 getAppContext() 会报 Illegal context） */
function ctx(): common.Context {
  return abilityDelegatorRegistry.getAbilityDelegator()
    .getAppContext().getApplicationContext().createModuleContext('entry');
}

/** 清空四张业务表（隔离库，随便清） */
async function clearTables(): Promise<void> {
  await Db.get().exec('DELETE FROM progress');
  await Db.get().exec('DELETE FROM chapter');
  await Db.get().exec('DELETE FROM book');
  await Db.get().exec('DELETE FROM book_source');
}

export default function dbCrudTest() {
  describe('dbCrud', () => {
    beforeAll(async () => {
      // 上一个测试类可能在另一个隔离库上留着句柄；先关掉，确保下面 init 真的打开本库
      await Db.get().close();
      await Db.get().init(ctx(), TEST_DB);
      await clearTables();
    });

    afterAll(async () => {
      await Db.get().close();
      await relationalStore.deleteRdbStore(ctx(), TEST_DB);
    });

    it('插入书源：id > 0，name / url / rule_search / enabled 读回一致', 0, async () => {
      const values: relationalStore.ValuesBucket = {
        'name': SOURCE_NAME,
        'url': TEST_SOURCE_URL,
        'rule_search': '{"bookList":".c_row"}',
        'rule_book_info': '{}',
        'rule_toc': '{}',
        'rule_content': '{}',
        'enabled': 1,
        'created_at': Date.now()
      };
      sourceId = await Db.get().insert('book_source', values);
      expect(sourceId).assertLarger(0);

      const rows: Row[] = await Db.get().query(
        'SELECT id, name, url, rule_search, enabled FROM book_source WHERE url = ?',
        [TEST_SOURCE_URL]);
      expect(rows.length).assertEqual(1);
      expect(Number(rows[0].get('id'))).assertEqual(sourceId);
      expect(String(rows[0].get('name'))).assertEqual(SOURCE_NAME);
      expect(String(rows[0].get('url'))).assertEqual(TEST_SOURCE_URL);
      expect(String(rows[0].get('rule_search'))).assertEqual('{"bookList":".c_row"}');
      expect(Number(rows[0].get('enabled'))).assertEqual(1);
    });

    it('插入书籍：id > 0，source_id / 书名 / 作者 / 总章数读回一致', 0, async () => {
      const values: relationalStore.ValuesBucket = {
        'source_id': sourceId,
        'name': BOOK_NAME,
        'author': '测试作者',
        'cover_url': 'http://crudtest.invalid/cover.jpg',
        'book_url': TEST_BOOK_URL,
        'toc_url': 'http://crudtest.invalid/toc/1',
        'total_chapter': 3,
        'created_at': Date.now()
      };
      bookId = await Db.get().insert('book', values);
      expect(bookId).assertLarger(0);

      const rows: Row[] = await Db.get().query(
        'SELECT id, source_id, name, author, total_chapter FROM book WHERE book_url = ?',
        [TEST_BOOK_URL]);
      expect(rows.length).assertEqual(1);
      expect(Number(rows[0].get('id'))).assertEqual(bookId);
      expect(Number(rows[0].get('source_id'))).assertEqual(sourceId);
      expect(String(rows[0].get('name'))).assertEqual(BOOK_NAME);
      expect(String(rows[0].get('author'))).assertEqual('测试作者');
      expect(Number(rows[0].get('total_chapter'))).assertEqual(3);
    });

    it('插入 3 章：数量正确，idx 与章名顺序一致', 0, async () => {
      const names: string[] = ['第1章', '第2章', '第3章'];
      for (let i = 0; i < names.length; i++) {
        const values: relationalStore.ValuesBucket = {
          'book_id': bookId,
          'idx': i,
          'name': names[i],
          'url': 'http://crudtest.invalid/c/' + i
        };
        await Db.get().insert('chapter', values);
      }
      const count: relationalStore.ValueType | undefined = await Db.get().scalar(
        'SELECT COUNT(*) FROM chapter WHERE book_id = ?', [bookId]);
      expect(Number(count)).assertEqual(3);

      const rows: Row[] = await Db.get().query(
        'SELECT idx, name FROM chapter WHERE book_id = ? ORDER BY idx', [bookId]);
      expect(rows.length).assertEqual(3);
      expect(Number(rows[0].get('idx'))).assertEqual(0);
      expect(String(rows[0].get('name'))).assertEqual('第1章');
      expect(Number(rows[2].get('idx'))).assertEqual(2);
      expect(String(rows[2].get('name'))).assertEqual('第3章');
    });

    it('阅读进度：先插入再 UPDATE，chapter_index / char_offset 读回一致', 0, async () => {
      const values: relationalStore.ValuesBucket = {
        'book_id': bookId,
        'chapter_index': 0,
        'char_offset': 0,
        'updated_at': Date.now()
      };
      await Db.get().insert('progress', values);
      await Db.get().exec(
        'UPDATE progress SET chapter_index = ?, char_offset = ? WHERE book_id = ?',
        [2, 1500, bookId]);

      const ci: relationalStore.ValueType | undefined = await Db.get().scalar(
        'SELECT chapter_index FROM progress WHERE book_id = ?', [bookId]);
      const off: relationalStore.ValueType | undefined = await Db.get().scalar(
        'SELECT char_offset FROM progress WHERE book_id = ?', [bookId]);
      expect(Number(ci)).assertEqual(2);
      expect(Number(off)).assertEqual(1500);
    });

    it('联查：book + book_source 字段正确，book + progress 进度正确', 0, async () => {
      // 书架列表的典型查询：书名 + 书源名 + 来源 id
      const joinSource: Row[] = await Db.get().query(
        'SELECT b.name AS bn, s.name AS sn, b.source_id AS sid FROM book b '
        + 'LEFT JOIN book_source s ON s.id = b.source_id WHERE b.id = ?', [bookId]);
      expect(joinSource.length).assertEqual(1);
      expect(String(joinSource[0].get('bn'))).assertEqual(BOOK_NAME);
      expect(String(joinSource[0].get('sn'))).assertEqual(SOURCE_NAME);
      expect(Number(joinSource[0].get('sid'))).assertEqual(sourceId);

      // 探针原来的联查口径：书名 + 阅读进度
      const joinProgress: Row[] = await Db.get().query(
        'SELECT b.name AS bn, p.chapter_index AS ci FROM book b '
        + 'LEFT JOIN progress p ON p.book_id = b.id WHERE b.id = ?', [bookId]);
      expect(joinProgress.length).assertEqual(1);
      expect(String(joinProgress[0].get('bn'))).assertEqual(BOOK_NAME);
      expect(Number(joinProgress[0].get('ci'))).assertEqual(2);
    });

    it('持久化：close 后重新 init 同库名，书源/书/章/进度都能读回（证明落盘）', 0, async () => {
      await Db.get().close();
      await Db.get().init(ctx(), TEST_DB);

      const srcCount: relationalStore.ValueType | undefined = await Db.get().scalar(
        'SELECT COUNT(*) FROM book_source WHERE url = ?', [TEST_SOURCE_URL]);
      expect(Number(srcCount)).assertEqual(1);

      const books: Row[] = await Db.get().query(
        'SELECT name FROM book WHERE book_url = ?', [TEST_BOOK_URL]);
      expect(books.length).assertEqual(1);
      expect(String(books[0].get('name'))).assertEqual(BOOK_NAME);

      const chCount: relationalStore.ValueType | undefined = await Db.get().scalar(
        'SELECT COUNT(*) FROM chapter WHERE book_id = ?', [bookId]);
      expect(Number(chCount)).assertEqual(3);

      const ci: relationalStore.ValueType | undefined = await Db.get().scalar(
        'SELECT chapter_index FROM progress WHERE book_id = ?', [bookId]);
      const off: relationalStore.ValueType | undefined = await Db.get().scalar(
        'SELECT char_offset FROM progress WHERE book_id = ?', [bookId]);
      expect(Number(ci)).assertEqual(2);
      expect(Number(off)).assertEqual(1500);
    });
  });
}
