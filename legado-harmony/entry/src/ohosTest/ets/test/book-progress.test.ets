/**
 * 单元测试：书架进度的章名补全（`BookService.listShelf`）。
 *
 * ## 为什么要有
 *
 * 书架不再显示「目录行号 + 1」，而是显示正文标题里的实际章号。
 * 章名由 `listShelf` 用两条批量 SQL 补（当前章名 + 最后 5 章里的可解析章号）。
 * 这段逻辑一旦错，表现是「书架进度和详情页/正文对不上」——**不会报错**，
 * 只会静默显示一个看起来合理的数字，所以必须用隔离库钉住：
 *
 * 1. 当前章名 = progress.chapter_index 对应的那一行；
 * 2. 末章是「番外」（无章号）时，分母要往前找到最近一个有号的章；
 * 3. 历史进度落在卷名上时，readChapterNo 是 -1（页面只显示章名，不编数字）。
 *
 * 用隔离库 `p0-test-progress.db`，跑完删掉，不碰用户数据（AGENTS §2.1b）。
 */

import { describe, it, expect, beforeAll, afterAll } from '@ohos/hypium';
import { abilityDelegatorRegistry } from '@kit.TestKit';
import { relationalStore } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { Db } from 'appcore';
import { BookService } from 'appcore';
import { ShelfBook } from 'appcore';

const TEST_DB: string = 'p0-test-progress.db';
const SOURCE_ID: number = 910001;
const BOOK_ID: number = 910101;

function ctx(): common.Context {
  return abilityDelegatorRegistry.getAbilityDelegator()
    .getAppContext().getApplicationContext().createModuleContext('entry');
}

async function clean(): Promise<void> {
  await Db.get().exec('DELETE FROM progress WHERE book_id = ?', [BOOK_ID]);
  await Db.get().exec('DELETE FROM chapter WHERE book_id = ?', [BOOK_ID]);
  await Db.get().exec('DELETE FROM book WHERE id = ?', [BOOK_ID]);
  await Db.get().exec('DELETE FROM book_source WHERE id = ?', [SOURCE_ID]);
}

async function seed(): Promise<void> {
  await clean();
  const src: relationalStore.ValuesBucket = {
    'id': SOURCE_ID,
    'name': '进度测试源',
    'url': 'https://progress.invalid',
    'search_url': '',
    'explore_url': '',
    'rule_search': '{}',
    'rule_book_info': '{}',
    'rule_toc': '{}',
    'rule_content': '{}',
    'header': '',
    'enabled': 1,
    'created_at': 1
  };
  await Db.get().insert('book_source', src);
  const book: relationalStore.ValuesBucket = {
    'id': BOOK_ID,
    'source_id': SOURCE_ID,
    'name': '进度测试书',
    'author': '测试',
    'cover_url': '',
    'book_url': 'https://progress.invalid/book/1',
    'toc_url': '',
    'total_chapter': 6,
    'created_at': 1,
    'kind': '',
    'intro': '',
    'last_chapter': '',
    'updated_at': 1
  };
  await Db.get().insert('book', book);
  const names: string[] = [
    '第一卷 风起',   // idx 0 卷名
    '第1章 陨落',    // idx 1
    '上架感言',      // idx 2 公告（有标题、无章号）
    '第2章 记忆',    // idx 3
    '第3章 宗门',    // idx 4
    '番外 一'        // idx 5 末章无号
  ];
  const rows: relationalStore.ValuesBucket[] = [];
  for (let i = 0; i < names.length; i++) {
    rows.push({
      'book_id': BOOK_ID,
      'idx': i,
      'name': names[i],
      'url': 'https://progress.invalid/c/' + i
    });
  }
  await Db.get().batchInsert('chapter', rows);
}

async function setProgress(idx: number): Promise<void> {
  await Db.get().exec('DELETE FROM progress WHERE book_id = ?', [BOOK_ID]);
  await Db.get().insert('progress', {
    'book_id': BOOK_ID,
    'chapter_index': idx,
    'char_offset': 0,
    'updated_at': Date.now()
  });
}

async function findBook(): Promise<ShelfBook | undefined> {
  const list: ShelfBook[] = await BookService.listShelf();
  for (let i = 0; i < list.length; i++) {
    if (list[i].id === BOOK_ID) {
      return list[i];
    }
  }
  return undefined;
}

export default function bookProgressTest() {
  describe('bookProgress', () => {
    beforeAll(async () => {
      await Db.get().init(ctx(), TEST_DB);
      await seed();
    });

    afterAll(async () => {
      await clean();
      await Db.get().close();
      await relationalStore.deleteRdbStore(ctx(), TEST_DB);
    });

    it('当前章名取 progress 指向的行，末章无号时往前找分母', 0, async () => {
      await setProgress(3); // 第2章
      const b: ShelfBook | undefined = await findBook();
      expect(b !== undefined).assertTrue();
      if (b === undefined) {
        return;
      }
      expect(b.readChapterName).assertEqual('第2章 记忆');
      expect(b.readChapterNo).assertEqual(2);
      // 末章「番外 一」没有章号 → 应往前找到第3章
      expect(b.lastChapterNo).assertEqual(3);
    });

    it('当前章无章号（上架感言）：readChapterNo = -1', 0, async () => {
      await setProgress(2);
      const b: ShelfBook | undefined = await findBook();
      expect(b !== undefined).assertTrue();
      if (b === undefined) {
        return;
      }
      expect(b.readChapterName).assertEqual('上架感言');
      expect(b.readChapterNo).assertEqual(-1);
      expect(b.lastChapterNo).assertEqual(3);
    });

    it('历史进度落在卷名上：章名为卷名、章号 -1', 0, async () => {
      await setProgress(0);
      const b: ShelfBook | undefined = await findBook();
      expect(b !== undefined).assertTrue();
      if (b === undefined) {
        return;
      }
      expect(b.readChapterName).assertEqual('第一卷 风起');
      expect(b.readChapterNo).assertEqual(-1);
    });

    it('没有进度：章名为空、章号 -1（页面显示「未开始」）', 0, async () => {
      await Db.get().exec('DELETE FROM progress WHERE book_id = ?', [BOOK_ID]);
      const b: ShelfBook | undefined = await findBook();
      expect(b !== undefined).assertTrue();
      if (b === undefined) {
        return;
      }
      expect(b.readChapterName).assertEqual('');
      expect(b.readChapterNo).assertEqual(-1);
    });
  });
}
