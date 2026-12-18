/**
 * 测试夹具 —— 造自己的测试书，**不拿用户的真实书当夹具**。
 *
 * ## 为什么需要
 *
 * AGENTS.md §5 记着两个真实的坑：
 *
 * - 探针 34 把**真实书源 URL** 当夹具 → `DELETE ... WHERE url=?` 把用户的真书源删了
 * - 探针 35 借用户书架上**真有的那本书** → 跑完把阅读进度抹成「第 1 章 · 偏移 0」
 *
 * 教训是「探针不能拿用户的真实数据当夹具」。但只写一句注意事项不够——
 * 每次测试都去翻用户的书、翻用户的缓存，既脏又不可重复。
 *
 * ## 怎么做
 *
 * 夹具书是**完全自己造的**：
 *
 * - 书源 URL 用假域名 `fixture.invalid`（绝不碰真实站点）
 * - 章节 URL 也是假域名下的路径
 * - 正文**预填进 `content_cache`** —— `BookService.fetchContent` 先查缓存、
 *   命中就直接返回，所以夹具书**不联网也能读**
 *
 * 好处有三：
 * 1. 不碰用户数据（假域名 + 可一键清理）
 * 2. **确定性**：正文是固定格式的，UI 自动化能按文字精确断言
 *    （「第01章-第01行 …」这种，一眼就知道是第几章第几行）
 * 3. **可配置**：章数、每章行数、每行字数都能调。
 *    测「跨章切换」就造**每章仅一行**的极短章；测「分页」就造多行长章。
 *
 * ## 幂等
 *
 * 书 URL 是 `https://fixture.invalid/book/<key>`，而 `book` 表对
 * `(source_id, book_url)` 有 UNIQUE 约束，所以同一个 key 重复造
 * 只会更新、不会多出一本书。
 */

import { relationalStore } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Db } from '../data/Db';
import { BookSource, Chapter } from '../data/Models';
import { ContentCache } from '../service/ContentCache';
import { BookService } from '../service/BookService';

const DOMAIN: number = 0x0F0F;
const TAG: string = 'Fixture';

/** 夹具专用假域名。**绝不能复用真实站点**（AGENTS.md §5 的坑） */
export const FIXTURE_HOST: string = 'https://fixture.invalid/';
/** 夹具书名的前缀。在书架上一眼能认出并删掉 */
export const FIXTURE_MARK: string = '[夹具]';

/** 造夹具的参数 */
export class FixtureOpts {
  /** 书名 */
  bookName: string = FIXTURE_MARK + ' 测试书';
  /** 章数 */
  chapters: number = 3;
  /** 每章正文行数。**1 = 内容仅一行**（测跨章切换就用这个） */
  linesPerChapter: number = 1;
  /** 每行正文的填充字数（不含行首标记） */
  charsPerLine: number = 20;
  /** 夹具的键。同一 key 重复造是幂等的（覆盖更新） */
  key: string = 'default';
  /**
   * 目录里插入卷名/公告（默认关，不影响现有探针）。
   *
   * 打开后目录变成：`第一卷` / 第1章 / `上架感言` / 第2章 / … / `第二卷`。
   * 用来验证「卷名不可读、阅读页自动跳过」「进度按实际章号」——
   * 这些行为在默认的纯正文章目录里根本触发不到。
   */
  withVolume: boolean = false;
}

/** 造好的夹具书 */
export class FixtureBook {
  sourceId: number = 0;
  bookId: number = 0;
  bookUrl: string = '';
  /** 每章的 URL，顺序与**正文章**一致（不含卷名/公告） */
  chapterUrls: string[] = [];
  /** 每章的标题，顺序与**正文章**一致（不含卷名/公告） */
  chapterNames: string[] = [];
  /** 每章的正文（整段，段间用 \n） */
  chapterBodies: string[] = [];
  /** 目录里的**全部**行（含卷名/公告），用来断言可读序列 */
  tocNames: string[] = [];
}

export class Fixture {
  /**
   * 造一本夹具书。
   *
   * 幂等：同一个 `opts.key` 重复调用只更新数据，不会多出第二本书。
   */
  static async make(ctx: common.Context, opts: FixtureOpts): Promise<FixtureBook> {
    await Db.get().init(ctx);
    const db: Db = Db.get();
    const out: FixtureBook = new FixtureBook();

    // ---- 1. 假书源 ----
    const source: BookSource = new BookSource();
    source.name = FIXTURE_MARK + ' 书源';
    source.url = FIXTURE_HOST + 'source/' + opts.key;
    source.enabled = true;
    // 规则留空：夹具正文走缓存，根本不会去解析
    out.sourceId = await BookService.saveSource(source);

    // ---- 2. 书 ----
    out.bookUrl = FIXTURE_HOST + 'book/' + opts.key;
    const bookId: number = await Fixture.findBookId(out.sourceId, out.bookUrl);
    const now: number = Date.now();
    const bv: relationalStore.ValuesBucket = {
      'source_id': out.sourceId,
      'name': opts.bookName,
      'author': FIXTURE_MARK + ' 作者',
      'cover_url': '',
      'book_url': out.bookUrl,
      'toc_url': FIXTURE_HOST + 'toc/' + opts.key,
      'total_chapter': opts.chapters,
      'created_at': now,
      'kind': '夹具',
      'intro': FIXTURE_MARK + ' 自动生成，仅供测试',
      'last_chapter': '',
      'updated_at': now
    };
    if (bookId > 0) {
      await db.exec(
        'UPDATE book SET source_id = ?, name = ?, author = ?, book_url = ?, toc_url = ?, '
        + 'total_chapter = ?, kind = ?, intro = ?, updated_at = ? WHERE id = ?',
        [out.sourceId, opts.bookName, FIXTURE_MARK + ' 作者', out.bookUrl,
          FIXTURE_HOST + 'toc/' + opts.key, opts.chapters, '夹具',
          FIXTURE_MARK + ' 自动生成，仅供测试', now, bookId]);
      out.bookId = bookId;
    } else {
      out.bookId = await db.insert('book', bv);
    }

    // ---- 3. 章节 + 正文 ----
    // 章节表是 (book_id, idx) 主键，重建前先清干净，避免留下上次的残章
    await db.exec('DELETE FROM chapter WHERE book_id = ?', [out.bookId]);

    // 先算出目录行序列。默认就是纯正文章；withVolume 时插入卷名/公告，
    // 让「卷名不可读、阅读页跳过」这条路径也能拿夹具复现。
    const names: string[] = [];
    const urls: string[] = [];
    const bodies: string[] = [];
    const isBody: boolean[] = [];
    for (let i = 0; i < opts.chapters; i++) {
      const no: number = i + 1;
      if (opts.withVolume) {
        if (i === 0) {
          names.push('第一卷 风起');
          urls.push(FIXTURE_HOST + 'book/' + opts.key + '/vol-1.html');
          bodies.push('');
          isBody.push(false);
        }
        if (i === 1) {
          names.push('上架感言');
          urls.push(FIXTURE_HOST + 'book/' + opts.key + '/notice.html');
          bodies.push('');
          isBody.push(false);
        }
      }
      names.push(Fixture.chapterName(no));
      urls.push(FIXTURE_HOST + 'book/' + opts.key + '/ch-' + no + '.html');
      bodies.push(Fixture.chapterBody(no, opts.linesPerChapter, opts.charsPerLine));
      isBody.push(true);
    }
    if (opts.withVolume && opts.chapters > 0) {
      names.push('第二卷 帝都');
      urls.push(FIXTURE_HOST + 'book/' + opts.key + '/vol-2.html');
      bodies.push('');
      isBody.push(false);
    }

    // total_chapter 用目录行数（含卷名）：书架「未开始 · 共 N 章」按它显示
    await db.exec('UPDATE book SET total_chapter = ? WHERE id = ?', [names.length, out.bookId]);

    for (let i = 0; i < names.length; i++) {
      await db.insert('chapter', {
        'book_id': out.bookId,
        'idx': i,
        'name': names[i],
        'url': urls[i]
      });
      out.tocNames.push(names[i]);
      if (isBody[i]) {
        // 正文预填缓存 → fetchContent 命中缓存，不联网
        await ContentCache.put(urls[i], bodies[i], out.bookId);
        out.chapterUrls.push(urls[i]);
        out.chapterNames.push(names[i]);
        out.chapterBodies.push(bodies[i]);
      }
    }

    hilog.info(DOMAIN, TAG, '夹具书已就绪 id=%{public}d 目录行=%{public}d 正文章=%{public}d 行/章=%{public}d',
      out.bookId, names.length, out.chapterUrls.length, opts.linesPerChapter);
    return out;
  }

  /**
   * 清掉所有夹具书（书 + 章节 + 正文缓存）。
   *
   * 测试跑完调一下，用户的书架就不会被夹具污染。
   *
   * @return 删掉了几本书
   */
  static async cleanup(ctx: common.Context): Promise<number> {
    await Db.get().init(ctx);
    const db: Db = Db.get();
    let n: number = 0;
    try {
      const rows = await db.query(
        'SELECT id FROM book WHERE name LIKE ?', ['%' + FIXTURE_MARK + '%']);
      for (let i = 0; i < rows.length; i++) {
        const id: number = Number(rows[i].get('id'));
        await ContentCache.clearBook(id);
        await db.exec('DELETE FROM chapter WHERE book_id = ?', [id]);
        await db.exec('DELETE FROM progress WHERE book_id = ?', [id]);
        await db.exec('DELETE FROM book WHERE id = ?', [id]);
        n++;
      }
      // 书源也清掉
      await db.exec('DELETE FROM book_source WHERE url LIKE ?', ['%fixture.invalid%']);
      if (n > 0) {
        hilog.info(DOMAIN, TAG, '已清理 %{public}d 本夹具书', n);
      }
      return n;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '清理夹具失败: %{public}s', (e as Error).message);
      return n;
    }
  }

  /** 章名。带 [夹具] 标记，UI 自动化能精确定位到它 */
  static chapterName(no: number): string {
    return '第' + Fixture.pad(no) + '章 ' + FIXTURE_MARK;
  }

  /**
   * 一整章的正文。
   *
   * 每行的格式是 `第NN章-第NN行 <填充>`：
   * 行首带章号行号，所以**看一眼就知道读到哪儿了**，
   * UI 自动化也能按这个文字精确断言。
   */
  static chapterBody(chapterNo: number, lines: number, charsPerLine: number): string {
    const rows: string[] = [];
    for (let i = 1; i <= lines; i++) {
      rows.push(Fixture.lineText(chapterNo, i, charsPerLine));
    }
    return rows.join('\n');
  }

  /** 单行正文。格式固定，方便断言 */
  static lineText(chapterNo: number, lineNo: number, chars: number): string {
    const head: string = '第' + Fixture.pad(chapterNo) + '章-第' + Fixture.pad(lineNo) + '行 ';
    return head + Fixture.fill(chars);
  }

  /**
   * 填充正文。
   *
   * 用固定字母表循环，长度严格等于 `chars`。
   * 固定长度很重要：分页测试要能算出每页放得下几行。
   */
  static fill(chars: number): string {
    const alphabet: string = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ';
    let s: string = '';
    for (let i = 0; i < chars; i++) {
      s += alphabet.charAt(i % alphabet.length);
    }
    return s;
  }

  /** 两位补零 */
  static pad(n: number): string {
    return n < 10 ? ('0' + n) : String(n);
  }

  /** 按 (source_id, book_url) 找已有的书 */
  private static async findBookId(sourceId: number, bookUrl: string): Promise<number> {
    const rows = await Db.get().query(
      'SELECT id FROM book WHERE source_id = ? AND book_url = ?', [sourceId, bookUrl]);
    if (rows.length === 0) {
      return 0;
    }
    const v = rows[0].get('id');
    return v === undefined ? 0 : Number(v);
  }
}
