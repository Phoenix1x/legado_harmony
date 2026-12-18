/**
 * BookService —— 业务编排层。
 *
 * 这一层是 P1 的「产品核心」：把 engine（规则引擎）和 data（RDB）串成业务动作。
 * 页面只调这里，不直接碰引擎或数据库。
 *
 * 关键设计：
 * - **加了书就一定有目录**：`addToShelf` 里详情和目录一起抓，避免"书架上点进去没目录"
 * - **正文不进库**：正文体积大、时效性强，先直连（缓存策略是 P2 的事）
 * - **进度独立于正文**：读到哪一章哪一偏移单独存，退出再进能恢复
 */

import { common } from '@kit.AbilityKit';
import { relationalStore } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Db, Row } from '../data/Db';
import { BookSource, SearchItem, BookInfo, Chapter, ShelfBook, Progress, SourceBrief } from '../data/Models';
import { JsEngine } from '../engine/JsEngine';
import { ContentCache, CacheHit } from './ContentCache';
import { ChapterNo } from '../common/ChapterNo';

const DOMAIN: number = 0x0F0F;
const TAG: string = 'BookService';

/** 引擎返回的搜索结构 */
interface SearchPayload {
  items: SearchItem[];
}

interface InfoPayload {
  info: BookInfo;
}

interface TocPayload {
  chapters: Chapter[];
  pages: number;
}

interface ContentPayload {
  parts: string[];
  pages: number;
  text: string;
}

/** 换源结果（阅读页/详情页用它给提示） */
export class SwitchResult {
  /** 换源前读到第几章（0 基） */
  oldIndex: number = 0;
  /** 换源后落到第几章（0 基） */
  newIndex: number = 0;
  newTotal: number = 0;
  /** 是否按章节名匹配上了（false = 按原索引截断） */
  matched: boolean = false;
  sourceName: string = '';
  /** 换源前的章节名，便于提示 */
  oldChapter: string = '';
}

export class BookService {
  /**
   * 搜索：一个书源搜一次。
   * 多书源并发由调用方决定（可以 Promise.all），但引擎内部会串行排队。
   */
  static async search(source: BookSource, key: string): Promise<SearchItem[]> {
    const engine: JsEngine = JsEngine.get();
    let raw: string = '';
    try {
      raw = await engine.search(BookService.sourceToJson(source), key, source.header);
    } catch (e) {
      hilog.error(DOMAIN, TAG, '搜索失败: %{public}s', (e as Error).message);
      throw new Error('搜索失败: ' + (e as Error).message);
    }
    const payload: SearchPayload = JSON.parse(raw) as SearchPayload;
    const items: SearchItem[] = payload.items === undefined ? [] : payload.items;
    for (let i = 0; i < items.length; i++) {
      BookService.normalizeItem(items[i]);
      items[i].sourceUrl = source.url;
      items[i].sourceName = source.name;
    }
    return items;
  }

  /** 详情 */
  static async bookInfo(source: BookSource, bookUrl: string): Promise<BookInfo> {
    const engine: JsEngine = JsEngine.get();
    const raw: string = await engine.bookInfo(BookService.sourceToJson(source), bookUrl, source.header);
    const payload: InfoPayload = JSON.parse(raw) as InfoPayload;
    return payload.info;
  }

  /** 目录（引擎内部会合并多页） */
  static async fetchToc(source: BookSource, tocUrl: string): Promise<Chapter[]> {
    const engine: JsEngine = JsEngine.get();
    const raw: string = await engine.toc(BookService.sourceToJson(source), tocUrl, source.header);
    const payload: TocPayload = JSON.parse(raw) as TocPayload;
    return payload.chapters === undefined ? [] : payload.chapters;
  }

  /**
   * 正文（引擎内部会合并单章多页）。
   *
   * 缓存就设在这一层，而不是 Worker 的 HTTP 层：
   * Worker 里没有 `common.Context`，打不开 RDB（详见 ContentCache 的注释）。
   * 缓存的 key 是章节 URL，所以「单章多页」抓回来的合一文本天然对应一个 key。
   *
   * @param force true = 跳过缓存直连（用户点「刷新本章」时用）
   */
  static async fetchContent(source: BookSource, chapterUrl: string,
                            bookId: number = 0, force: boolean = false): Promise<string> {
    if (!force) {
      const hit: CacheHit = await ContentCache.get(chapterUrl);
      if (hit.hit) {
        hilog.info(DOMAIN, TAG, '正文命中缓存 %{public}d 字', hit.body.length);
        return hit.body;
      }
    }
    const engine: JsEngine = JsEngine.get();
    const raw: string = await engine.content(BookService.sourceToJson(source), chapterUrl, source.header);
    const payload: ContentPayload = JSON.parse(raw) as ContentPayload;
    const text: string = payload.text === undefined ? '' : payload.text;
    // 书源常写 `@html`（如 #clickeye_content@html），拿到的是带标签的 HTML。
    // 阅读页要控制字号行距，用不了 RichText，所以这里统一转成纯文本。
    const plain: string = BookService.htmlToText(text);
    // 缓存转换后的纯文本：htmlToText 是确定性的，没必要每次重算，
    // 而且这样缓存命中后连字符串替换的成本都省了。
    await ContentCache.put(chapterUrl, plain, bookId);
    return plain;
  }

  /**
   * HTML → 纯文本。
   *
   * 为什么不用 RichText 渲染：
   *   阅读器需要精确控制字号、行距、字色、翻页——RichText 这些都给不了。
   *   而正文的格式需求其实只有「换行」，所以剥标签 + br/p 转换就够。
   */
  static htmlToText(s: string): string {
    if (s.length === 0) {
      return s;
    }
    // 没有标签就原样返回（`@text` 规则的书源走这条路）
    if (s.indexOf('<') < 0) {
      return s;
    }
    let t: string = s;
    // 块级换行先处理，避免被后续剥标签吃掉
    t = t.replace(/<br\s*\/?>/gi, '\n');
    t = t.replace(/<\/p\s*>/gi, '\n\n');
    t = t.replace(/<\/div\s*>/gi, '\n');
    t = t.replace(/<p[^>]*>/gi, '');
    // script/style 整段丢弃（有的站点把广告塞在这里）
    t = t.replace(/<script[\s\S]*?<\/script>/gi, '');
    t = t.replace(/<style[\s\S]*?<\/style>/gi, '');
    // 其余标签剥掉
    t = t.replace(/<[^>]+>/g, '');
    // 常见实体
    t = t.replace(/&nbsp;/gi, ' ');
    t = t.replace(/&lt;/gi, '<');
    t = t.replace(/&gt;/gi, '>');
    t = t.replace(/&amp;/gi, '&');
    t = t.replace(/&quot;/gi, '"');
    t = t.replace(/&#39;/gi, '\'');
    // 规整空白：连续空行压成一个，行尾空格去掉
    t = t.replace(/\r/g, '');
    t = t.replace(/[ \t]+\n/g, '\n');
    t = t.replace(/\n{3,}/g, '\n\n');
    return t.trim();
  }

  /**
   * 加入书架：详情 + 目录 + 落库，一次做完。
   *
   * 返回 bookId。重复加入同一本书返回已有 id（幂等）。
   */
  static async addToShelf(source: BookSource, item: SearchItem): Promise<number> {
    const db: Db = Db.get();

    // 已有就返回
    const exist: number = await BookService.findBookId(source.id, item.bookUrl);
    if (exist > 0) {
      hilog.info(DOMAIN, TAG, '书已在书架, id=%{public}d', exist);
      return exist;
    }

    // 先抓详情（要 tocUrl）。网络阶段放事务外：抓失败就整本不加，别开事务。
    const info: BookInfo = await BookService.bookInfo(source, item.bookUrl);
    const tocUrl: string = info.tocUrl.length > 0 ? info.tocUrl : item.bookUrl;

    // 目录也先抓：失败不该让整本加书失败（书已入库，用户可以后续刷新），
    // 但成功时和 book 行放在**同一个事务**里写，避免「书在、目录空」的半成品。
    let chapters: Chapter[] = [];
    try {
      chapters = await BookService.fetchToc(source, tocUrl);
    } catch (e) {
      hilog.error(DOMAIN, TAG, '目录抓取失败（书仍然入库）: %{public}s', (e as Error).message);
    }

    const values: relationalStore.ValuesBucket = {
      'source_id': source.id,
      'name': info.name.length > 0 ? info.name : item.name,
      'author': info.author.length > 0 ? info.author : item.author,
      'cover_url': info.coverUrl.length > 0 ? info.coverUrl : item.coverUrl,
      'book_url': item.bookUrl,
      'toc_url': tocUrl,
      'total_chapter': chapters.length,
      'created_at': Date.now(),
      'kind': info.kind.length > 0 ? info.kind : item.kind,
      'intro': info.intro.length > 0 ? info.intro : item.intro,
      'last_chapter': info.lastChapter.length > 0 ? info.lastChapter : item.lastChapter,
      'updated_at': Date.now()
    };

    // 一个事务：book + 全部 chapter 一次落库。
    // 为什么不能逐条 insert：2,500 章的书写 2,500 次，实测就是「点搜索结果后
    // 卡住好几秒」的主因（每次都是一趟 ArkTS ↔ native）。
    let bookId: number = 0;
    await db.begin();
    try {
      bookId = await db.insert('book', values);
      if (bookId <= 0) {
        throw new Error('入库失败: bookId=' + bookId);
      }
      if (chapters.length > 0) {
        await db.batchInsert('chapter', BookService.chapterRows(bookId, chapters));
      }
      await db.commit();
    } catch (e) {
      await db.rollback();
      throw new Error('入库失败: ' + (e as Error).message);
    }
    hilog.info(DOMAIN, TAG, '入库完成: id=%{public}d, %{public}d 章', bookId, chapters.length);
    return bookId;
  }

  /** 章节 → ValuesBucket 列表（落库与批量替换共用，避免两处写出不同列） */
  private static chapterRows(bookId: number, chapters: Chapter[]): relationalStore.ValuesBucket[] {
    const rows: relationalStore.ValuesBucket[] = [];
    for (let i = 0; i < chapters.length; i++) {
      const cv: relationalStore.ValuesBucket = {
        'book_id': bookId,
        'idx': i,
        'name': chapters[i].name,
        'url': chapters[i].url
      };
      rows.push(cv);
    }
    return rows;
  }

  /**
   * 搜索结果是 `JSON.parse` 的产物，书源里某个字段的规则没命中时该键**不存在**，
   * 取出来就是 undefined。ArkTS 的类默认值不会补到 `JSON.parse` 的对象上，
   * 下游任何 `.length` 都会崩（换源页就因此整页 JS_ERROR）。
   * 所以结果一进 ArkTS 就补一遍默认值。
   */
  static normalizeItem(it: SearchItem): SearchItem {
    it.name = it.name === undefined ? '' : String(it.name);
    it.author = it.author === undefined ? '' : String(it.author);
    it.bookUrl = it.bookUrl === undefined ? '' : String(it.bookUrl);
    it.coverUrl = it.coverUrl === undefined ? '' : String(it.coverUrl);
    it.intro = it.intro === undefined ? '' : String(it.intro);
    it.kind = it.kind === undefined ? '' : String(it.kind);
    it.lastChapter = it.lastChapter === undefined ? '' : String(it.lastChapter);
    it.wordCount = it.wordCount === undefined ? '' : String(it.wordCount);
    return it;
  }

  static normalizeItems(items: SearchItem[]): SearchItem[] {
    for (let i = 0; i < items.length; i++) {
      BookService.normalizeItem(items[i]);
    }
    return items;
  }

  /** 书架列表（带进度） */
  static async listShelf(): Promise<ShelfBook[]> {
    const db: Db = Db.get();
    // 过滤掉书源已不存在的书：用户删了书源，这本书就打不开了，
    // 显示出来只会在点击时报"书源不存在"。
    const rows: Row[] = await db.query(
      'SELECT b.id, b.source_id, b.name, b.author, b.cover_url, b.book_url, b.toc_url, '
      + 'b.total_chapter, b.kind, b.intro, b.last_chapter, b.updated_at, '
      + 'IFNULL(p.chapter_index,0) AS chapter_index, '
      + 'IFNULL(p.char_offset,0) AS char_offset '
      + 'FROM book b LEFT JOIN progress p ON p.book_id = b.id '
      + 'WHERE EXISTS (SELECT 1 FROM book_source s WHERE s.id = b.source_id) '
      + 'ORDER BY b.created_at DESC');
    const out: ShelfBook[] = [];
    for (let i = 0; i < rows.length; i++) {
      const b = new ShelfBook();
      b.id = Number(rows[i].get('id'));
      b.sourceId = Number(rows[i].get('source_id'));
      b.name = String(rows[i].get('name'));
      b.author = String(rows[i].get('author'));
      b.coverUrl = String(rows[i].get('cover_url'));
      b.bookUrl = String(rows[i].get('book_url'));
      b.tocUrl = String(rows[i].get('toc_url'));
      b.totalChapter = Number(rows[i].get('total_chapter'));
      b.chapterIndex = Number(rows[i].get('chapter_index'));
      b.charOffset = Number(rows[i].get('char_offset'));
      b.kind = String(rows[i].get('kind'));
      b.intro = String(rows[i].get('intro'));
      b.lastChapter = String(rows[i].get('last_chapter'));
      b.updatedAt = Number(rows[i].get('updated_at'));
      out.push(b);
    }
    // 书架卡片要按「正文标题里的实际章号」显示进度，批量补当前章名与末章名。
    // 不能逐本查：书架 30 本就 30 次跨层；放在这里两条 SQL 一次拿完。
    await BookService.fillShelfProgress(out);
    return out;
  }

  /**
   * 给书架条目补「当前章名 / 末章名」，供 `ChapterProgress` 拼进度文案。
   *
   * 两条 SQL：
   * 1. 当前章名：`chapter JOIN progress`，每本最多一行；
   * 2. 末章名：`chapter JOIN (SELECT book_id, MAX(idx) ... GROUP BY book_id)`，
   *    每本一行（用主键 (book_id, idx) 索引，不扫全书）。
   *
   * 失败一律吞掉：书架不能因为补章名失败就空白。
   */
  private static async fillShelfProgress(books: ShelfBook[]): Promise<void> {
    if (books.length === 0) {
      return;
    }
    const marks: string[] = [];
    const args: Array<relationalStore.ValueType> = [];
    for (let i = 0; i < books.length; i++) {
      marks.push('?');
      args.push(books[i].id);
    }
    const inClause: string = marks.join(',');
    try {
      const curRows: Row[] = await Db.get().query(
        'SELECT c.book_id AS book_id, c.name AS name FROM chapter c '
          + 'JOIN progress p ON p.book_id = c.book_id AND p.chapter_index = c.idx '
          + 'WHERE c.book_id IN (' + inClause + ')', args);
      const curName: Map<number, string> = new Map<number, string>();
      for (let i = 0; i < curRows.length; i++) {
        curName.set(Number(curRows[i].get('book_id')), String(curRows[i].get('name')));
      }
      const lastRows: Row[] = await Db.get().query(
        'SELECT c.book_id AS book_id, c.name AS name FROM chapter c '
          + 'JOIN (SELECT book_id, MAX(idx) AS mi FROM chapter WHERE book_id IN (' + inClause + ') '
          + 'GROUP BY book_id) m ON c.book_id = m.book_id AND c.idx > m.mi - 5 '
          + 'ORDER BY c.book_id ASC, c.idx DESC', args);
      // 末章可能是「番外/后记」这种没有章号的条目，和详情页一样从后往前找
      // 最近一个可解析章号（这里只看最后 5 章，避免为书架扫整份目录）
      const lastNo: Map<number, number> = new Map<number, number>();
      for (let i = 0; i < lastRows.length; i++) {
        const bid: number = Number(lastRows[i].get('book_id'));
        if (lastNo.has(bid)) {
          continue;
        }
        const no: number = ChapterNo.parse(String(lastRows[i].get('name')));
        if (no > 0) {
          lastNo.set(bid, no);
        }
      }
      for (let i = 0; i < books.length; i++) {
        const b: ShelfBook = books[i];
        const cur: string | undefined = curName.get(b.id);
        const ln: number | undefined = lastNo.get(b.id);
        b.readChapterName = cur === undefined ? '' : cur;
        b.readChapterNo = ChapterNo.parse(b.readChapterName);
        b.lastChapterNo = ln === undefined ? -1 : ln;
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '书架补章名失败: %{public}s', (e as Error).message);
    }
  }

  /**
   * 取一本书（详情页/换源用）。不存在返回 undefined。
   *
   * ## 为什么是「先主键直查」
   *
   * 旧实现先 `listShelf()` 全表扫（带 JOIN + EXISTS 子查询，书架大了明显慢），
   * 命中才返回、没命中也常常白扫一遍。详情页/换源页只关心**一本书**，
   * 主键查询一次就够；书源被删也要能显示，直查不依赖 book_source 存在。
   */
  static async getBook(bookId: number): Promise<ShelfBook | undefined> {
    try {
      const rows: Row[] = await Db.get().query(
        'SELECT b.id, b.source_id, b.name, b.author, b.cover_url, b.book_url, b.toc_url, '
        + 'b.total_chapter, b.kind, b.intro, b.last_chapter, b.updated_at, '
        + 'IFNULL(p.chapter_index,0) AS chapter_index, IFNULL(p.char_offset,0) AS char_offset '
        + 'FROM book b LEFT JOIN progress p ON p.book_id = b.id WHERE b.id = ?', [bookId]);
      if (rows.length === 0) {
        return undefined;
      }
      const b = new ShelfBook();
      b.id = Number(rows[0].get('id'));
      b.sourceId = Number(rows[0].get('source_id'));
      b.name = String(rows[0].get('name'));
      b.author = String(rows[0].get('author'));
      b.coverUrl = String(rows[0].get('cover_url'));
      b.bookUrl = String(rows[0].get('book_url'));
      b.tocUrl = String(rows[0].get('toc_url'));
      b.totalChapter = Number(rows[0].get('total_chapter'));
      b.chapterIndex = Number(rows[0].get('chapter_index'));
      b.charOffset = Number(rows[0].get('char_offset'));
      b.kind = String(rows[0].get('kind'));
      b.intro = String(rows[0].get('intro'));
      b.lastChapter = String(rows[0].get('last_chapter'));
      b.updatedAt = Number(rows[0].get('updated_at'));
      return b;
    } catch (e) {
      return undefined;
    }
  }

  /** 从库里读目录（不联网） */
  static async loadChapters(bookId: number): Promise<Chapter[]> {    const db: Db = Db.get();
    const rows: Row[] = await db.query(
      'SELECT idx, name, url FROM chapter WHERE book_id = ? ORDER BY idx', [bookId]);
    const out: Chapter[] = [];
    for (let i = 0; i < rows.length; i++) {
      const c = new Chapter();
      c.index = Number(rows[i].get('idx'));
      c.name = String(rows[i].get('name'));
      c.url = String(rows[i].get('url'));
      out.push(c);
    }
    return out;
  }

  /**
   * 只取某一章的章名。
   *
   * 换源要按「章节名」映射进度，旧实现为此把**整份目录**读进 ArkTS
   * （2,500 章的书就是 2,500 行），只为拿其中一行。这里按主键直接取。
   */
  static async chapterNameAt(bookId: number, index: number): Promise<string> {
    const rows: Row[] = await Db.get().query(
      'SELECT name FROM chapter WHERE book_id = ? AND idx = ?', [bookId, index]);
    return rows.length > 0 ? String(rows[0].get('name')) : '';
  }

  /** 库里这本书实际有多少章（不信 `book.total_chapter`，那列可能没跟上） */
  static async chapterCount(bookId: number): Promise<number> {
    const v: relationalStore.ValueType | undefined = await Db.get().scalar(
      'SELECT COUNT(*) FROM chapter WHERE book_id = ?', [bookId]);
    return v === undefined ? 0 : Number(v);
  }

  /** 读某一章正文（走缓存）+ 自动记进度 */
  static async readChapter(source: BookSource, bookId: number, chapterIndex: number,
                           force: boolean = false): Promise<string> {
    const chapters: Chapter[] = await BookService.loadChapters(bookId);
    if (chapterIndex < 0 || chapterIndex >= chapters.length) {
      throw new Error('章节越界: ' + chapterIndex + ' / ' + chapters.length);
    }
    const text: string = await BookService.fetchContent(
      source, chapters[chapterIndex].url, bookId, force);
    await BookService.saveProgress(bookId, chapterIndex, 0);
    return text;
  }

  /** 存进度 */
  static async saveProgress(bookId: number, chapterIndex: number, charOffset: number): Promise<void> {
    const db: Db = Db.get();
    await db.exec('DELETE FROM progress WHERE book_id = ?', [bookId]);
    const v: relationalStore.ValuesBucket = {
      'book_id': bookId,
      'chapter_index': chapterIndex,
      'char_offset': charOffset,
      'updated_at': Date.now()
    };
    await db.insert('progress', v);
  }

  /** 读进度 */
  static async loadProgress(bookId: number): Promise<Progress> {
    const db: Db = Db.get();
    const rows: Row[] = await db.query(
      'SELECT book_id, chapter_index, char_offset, updated_at FROM progress WHERE book_id = ?',
      [bookId]);
    const p = new Progress();
    p.bookId = bookId;
    if (rows.length > 0) {
      p.chapterIndex = Number(rows[0].get('chapter_index'));
      p.charOffset = Number(rows[0].get('char_offset'));
      p.updatedAt = Number(rows[0].get('updated_at'));
    }
    return p;
  }

  /** 清掉某本书的进度（探针借了用户的书、跑完要还回去时用） */
  static async clearProgress(bookId: number): Promise<void> {
    const db: Db = Db.get();
    await db.exec('DELETE FROM progress WHERE book_id = ?', [bookId]);
  }

  /** 所有启用的书源 */
  static async listSources(): Promise<BookSource[]> {
    const db: Db = Db.get();
    const rows: Row[] = await db.query(
      'SELECT * FROM book_source WHERE enabled = 1 ORDER BY created_at ASC');
    const out: BookSource[] = [];
    for (let i = 0; i < rows.length; i++) {
      out.push(BookService.mapSource(rows[i]));
    }
    return out;
  }

  /**
   * 书源列表的**轻量版**（书源管理页首屏用）。
   *
   * 只查 id/name/url/enabled 与「有没有搜索/发现规则」两个布尔，
   * 不碰 4 个 rule_* 大字段——458 个源从「读 1~3 MB」变成「几 KB」。
   * 规则正文在用户点「体检」或真正搜索时再按需读全量。
   */
  static async listSourcesBrief(): Promise<SourceBrief[]> {
    const rows: Row[] = await Db.get().query(
      'SELECT id, name, url, enabled, '
      + "CASE WHEN search_url IS NOT NULL AND length(search_url) > 0 THEN 1 ELSE 0 END AS searchable, "
      + "CASE WHEN explore_url IS NOT NULL AND length(explore_url) > 0 THEN 1 ELSE 0 END AS has_explore "
      + 'FROM book_source ORDER BY created_at ASC');
    const out: SourceBrief[] = [];
    for (let i = 0; i < rows.length; i++) {
      const b = new SourceBrief();
      b.id = Number(rows[i].get('id'));
      b.name = String(rows[i].get('name'));
      b.url = String(rows[i].get('url'));
      b.enabled = Number(rows[i].get('enabled')) === 1;
      b.searchable = Number(rows[i].get('searchable')) === 1;
      b.hasExplore = Number(rows[i].get('has_explore')) === 1;
      out.push(b);
    }
    return out;
  }

  /**
   * 书源落库（同 URL 覆盖）。
   *
   * ⚠️ **必须原地 UPDATE，不能 DELETE + INSERT**。
   * `book.source_id` 存的是书源行的 id，删了重插会得到新 id，
   * 书架上所有书的 `source_id` 立刻变成孤儿——表现是「重新导入一次书源，
   * 书架突然空了」。这个坑在实测里踩到过一次（导入示例源后 2 本书全消失）。
   */
  static async saveSource(source: BookSource): Promise<number> {
    const db: Db = Db.get();
    const rows: Row[] = await db.query(
      'SELECT id FROM book_source WHERE url = ?', [source.url]);
    const v: relationalStore.ValuesBucket = {
      'name': source.name,
      'url': source.url,
      'search_url': source.searchUrl,
      'explore_url': source.exploreUrl,
      'rule_search': source.ruleSearch,
      'rule_book_info': source.ruleBookInfo,
      'rule_toc': source.ruleToc,
      'rule_content': source.ruleContent,
      'header': source.header,
      'enabled': source.enabled ? 1 : 0
    };
    if (rows.length > 0) {
      const id: number = Number(rows[0].get('id'));
      await db.exec(
        'UPDATE book_source SET name = ?, search_url = ?, explore_url = ?, '
          + 'rule_search = ?, rule_book_info = ?, rule_toc = ?, rule_content = ?, '
          + 'header = ?, enabled = ? WHERE id = ?',
        [source.name, source.searchUrl, source.exploreUrl, source.ruleSearch,
          source.ruleBookInfo, source.ruleToc, source.ruleContent,
          source.header, source.enabled ? 1 : 0, id]);
      source.id = id;
      hilog.info(DOMAIN, TAG, '书源已更新 id=%{public}d name=%{public}s', id, source.name);
      return id;
    }
    v['created_at'] = Date.now();
    const newId: number = await db.insert('book_source', v);
    source.id = newId;
    hilog.info(DOMAIN, TAG, '书源已新增 id=%{public}d name=%{public}s', newId, source.name);
    return newId;
  }

  /** 按 id 取书源 */
  static async getSource(id: number): Promise<BookSource | undefined> {
    const db: Db = Db.get();
    const rows: Row[] = await db.query('SELECT * FROM book_source WHERE id = ?', [id]);
    if (rows.length === 0) {
      return undefined;
    }
    return BookService.mapSource(rows[0]);
  }

  /** 库里的一行 → BookSource。三个查询入口共用，避免字段漏读（§5「缺字段」坑） */
  private static mapSource(row: Row): BookSource {
    const s = new BookSource();
    s.id = Number(row.get('id'));
    s.name = String(row.get('name'));
    s.url = String(row.get('url'));
    s.searchUrl = String(row.get('search_url'));
    s.exploreUrl = String(row.get('explore_url'));
    s.ruleSearch = String(row.get('rule_search'));
    s.ruleBookInfo = String(row.get('rule_book_info'));
    s.ruleToc = String(row.get('rule_toc'));
    s.ruleContent = String(row.get('rule_content'));
    s.header = String(row.get('header'));
    s.enabled = Number(row.get('enabled')) === 1;
    return s;
  }

  /** 把书源对象拼成引擎要的 JSON（字段名对齐 legado 书源格式） */
  static sourceToJson(s: BookSource): string {
    return '{'
      + '"bookSourceName":' + JSON.stringify(s.name) + ','
      + '"bookSourceUrl":' + JSON.stringify(s.url) + ','
      + '"searchUrl":' + JSON.stringify(s.searchUrl) + ','
      + '"exploreUrl":' + JSON.stringify(s.exploreUrl) + ','
      + '"ruleSearch":' + (s.ruleSearch.length > 0 ? s.ruleSearch : '{}') + ','
      + '"ruleBookInfo":' + (s.ruleBookInfo.length > 0 ? s.ruleBookInfo : '{}') + ','
      + '"ruleToc":' + (s.ruleToc.length > 0 ? s.ruleToc : '{}') + ','
      + '"ruleContent":' + (s.ruleContent.length > 0 ? s.ruleContent : '{}') + ','
      + '"header":' + JSON.stringify(s.header)
      + '}';
  }

  // ======================= 生命周期操作 =======================
  // 刷新目录 / 刷新详情 / 删书。都在「详情页」和「目录页」的菜单里暴露。

  /**
   * 重抓目录并整体替换。
   *
   * 「先清空再写入」中间失败会让书丢掉整份目录，所以包在事务里：
   * 任何一步抛错都回滚，老目录原样保留。
   *
   * @returns 新的章节数；抓不到（返回 0 章）时不动库，返回旧章数
   */
  static async refreshToc(source: BookSource, bookId: number): Promise<number> {
    const book: ShelfBook | undefined = await BookService.getBook(bookId);
    if (book === undefined) {
      throw new Error('书不存在 (id=' + bookId + ')');
    }
    const tocUrl: string = book.tocUrl.length > 0 ? book.tocUrl : book.bookUrl;
    const chapters: Chapter[] = await BookService.fetchToc(source, tocUrl);
    if (chapters.length === 0) {
      hilog.warn(DOMAIN, TAG, '刷新目录拿到 0 章，保留原目录');
      return book.totalChapter;
    }

    const db: Db = Db.get();
    await db.begin();
    try {
      await db.exec('DELETE FROM chapter WHERE book_id = ?', [bookId]);
      await db.batchInsert('chapter', BookService.chapterRows(bookId, chapters));
      await db.exec('UPDATE book SET total_chapter = ?, updated_at = ? WHERE id = ?',
        [chapters.length, Date.now(), bookId]);
      await db.commit();
    } catch (e) {
      await db.rollback();
      throw new Error('刷新目录失败（已回滚）: ' + (e as Error).message);
    }
    hilog.info(DOMAIN, TAG, '目录已刷新: %{public}d 章', chapters.length);
    return chapters.length;
  }

  /**
   * 重抓详情并更新库里那几列。
   *
   * 空值不覆盖：书源某条规则失效时不该把已有的书名/作者清空。
   */
  static async refreshBookInfo(source: BookSource, bookId: number): Promise<BookInfo> {
    const book: ShelfBook | undefined = await BookService.getBook(bookId);
    if (book === undefined) {
      throw new Error('书不存在 (id=' + bookId + ')');
    }
    const info: BookInfo = await BookService.bookInfo(source, book.bookUrl);
    const db: Db = Db.get();
    const sets: string[] = [];
    const args: Array<relationalStore.ValueType> = [];
    if (info.name.length > 0) { sets.push('name = ?'); args.push(info.name); }
    if (info.author.length > 0) { sets.push('author = ?'); args.push(info.author); }
    if (info.coverUrl.length > 0) { sets.push('cover_url = ?'); args.push(info.coverUrl); }
    if (info.kind.length > 0) { sets.push('kind = ?'); args.push(info.kind); }
    if (info.intro.length > 0) { sets.push('intro = ?'); args.push(info.intro); }
    if (info.lastChapter.length > 0) { sets.push('last_chapter = ?'); args.push(info.lastChapter); }
    if (info.tocUrl.length > 0) { sets.push('toc_url = ?'); args.push(info.tocUrl); }
    sets.push('updated_at = ?');
    args.push(Date.now());
    args.push(bookId);
    if (sets.length > 1) {
      await db.exec('UPDATE book SET ' + sets.join(', ') + ' WHERE id = ?', args);
    }
    hilog.info(DOMAIN, TAG, '详情已刷新: %{public}s', info.name);
    return info;
  }

  /**
   * 换源：把一本书切到另一个书源，尽量保留阅读进度。
   *
   * 步骤与 legado 的「换源」一致：
   * 1. 用新源抓详情拿 `tocUrl`，再抓整份目录；
   * 2. 事务里替换 chapter 表、更新 book 的 source_id/book_url/toc_url 等；
   * 3. 进度按**章节名**重定位：先精确匹配，再互相包含，都失败才退回原索引（截断到新目录长度）；
   * 4. 清掉这本书的正文缓存（旧源 URL 的缓存不能给新源用）。
   *
   * 任何一步失败都整体回滚，老书源、老目录、老进度原样保留。
   */
  static async switchSource(bookId: number, source: BookSource,
                            candidate: SearchItem): Promise<SwitchResult> {
    const book: ShelfBook | undefined = await BookService.getBook(bookId);
    if (book === undefined) {
      throw new Error('书不存在 (id=' + bookId + ')');
    }
    // 进度与「当前章名」分开取：
    // - `getBook` 已经带出 chapterIndex / charOffset（不用再查一次 progress 表）
    // - 章名只取一行，**不再把整份目录读进 ArkTS**（2,500 章就是 2,500 行）
    // - 章数用 chapter 表的实际行数，不信 `book.total_chapter`：
    //   那列在历史数据里可能没跟上（目录抓取失败过、或老版本没回写），
    //   clamp 错就会把「当前章」落到不存在的行上 → 章名取空 → 进度只能按索引猜
    const prog: Progress = await BookService.loadProgress(bookId);
    const realTotal: number = await BookService.chapterCount(bookId);
    const oldIndex: number = Math.max(0, Math.min(prog.chapterIndex, Math.max(0, realTotal - 1)));
    const oldName: string = await BookService.chapterNameAt(bookId, oldIndex);
    const info: BookInfo = await BookService.bookInfo(source, candidate.bookUrl);
    const tocUrl: string = info.tocUrl.length > 0 ? info.tocUrl : candidate.bookUrl;
    const chapters: Chapter[] = await BookService.fetchToc(source, tocUrl);
    if (chapters.length === 0) {
      throw new Error('新书源目录为空，未切换');
    }

    // ---- 进度重定位 ----
    let idx: number = -1;
    let matched: boolean = false;
    if (oldName.length > 0) {
      for (let i = 0; i < chapters.length; i++) {
        if (chapters[i].name === oldName) {
          idx = i;
          matched = true;
          break;
        }
      }
      if (idx < 0) {
        const core: string = oldName.replace(/\s/g, '');
        for (let i = 0; i < chapters.length; i++) {
          if (chapters[i].name.replace(/\s/g, '') === core) {
            idx = i;
            matched = true;
            break;
          }
        }
      }
      if (idx < 0) {
        for (let i = 0; i < chapters.length; i++) {
          const n: string = chapters[i].name;
          if (n.length > 0 && (n.indexOf(oldName) >= 0 || oldName.indexOf(n) >= 0)) {
            idx = i;
            matched = true;
            break;
          }
        }
      }
    }
    if (idx < 0) {
      idx = Math.min(oldIndex, chapters.length - 1);
    }

    const db: Db = Db.get();
    await db.begin();
    try {
      await db.exec('DELETE FROM chapter WHERE book_id = ?', [bookId]);
      await db.batchInsert('chapter', BookService.chapterRows(bookId, chapters));
      // 空值不覆盖：新源某条规则失效时别把已有信息清空
      await db.exec(
        'UPDATE book SET source_id = ?, book_url = ?, toc_url = ?, cover_url = ?, '
          + 'kind = ?, intro = ?, last_chapter = ?, total_chapter = ?, updated_at = ? WHERE id = ?',
        [source.id, candidate.bookUrl, tocUrl,
          info.coverUrl.length > 0 ? info.coverUrl : book.coverUrl,
          info.kind.length > 0 ? info.kind : book.kind,
          info.intro.length > 0 ? info.intro : book.intro,
          info.lastChapter.length > 0 ? info.lastChapter
            : (candidate.lastChapter.length > 0 ? candidate.lastChapter : book.lastChapter),
          chapters.length, Date.now(), bookId]);
      // 进度按新章号落库；char_offset 归零，避免新源分页不同导致落在半页
      await db.exec('UPDATE progress SET chapter_index = ?, char_offset = 0, updated_at = ? WHERE book_id = ?',
        [idx, Date.now(), bookId]);
      if (prog.updatedAt === 0) {
        await db.exec('INSERT OR REPLACE INTO progress (book_id, chapter_index, char_offset, updated_at) '
          + 'VALUES (?, ?, 0, ?)', [bookId, idx, Date.now()]);
      }
      await db.commit();
    } catch (e) {
      await db.rollback();
      throw new Error('换源失败（已回滚）: ' + (e as Error).message);
    }

    // 旧源 URL 的正文缓存对新源无意义，整本清掉
    try {
      await ContentCache.clearBook(bookId);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '换源后清缓存失败: %{public}s', (e as Error).message);
    }

    const result: SwitchResult = new SwitchResult();
    result.oldIndex = oldIndex;
    result.newIndex = idx;
    result.newTotal = chapters.length;
    result.matched = matched;
    result.sourceName = source.name;
    result.oldChapter = oldName;
    hilog.info(DOMAIN, TAG, '换源完成: %{public}s → %{public}s，第 %{public}d/%{public}d 章（匹配=%{public}s）',
      oldName, source.name, idx + 1, chapters.length, matched ? '是' : '否');
    return result;
  }

  /**
   * 从书架移除一本书。
   *
   * 顺序：先删子表再删主表。没有外键约束，所以任何一步失败都要能继续，
   * 最终以 book 行删掉为准（书架只看 book）。
   */
  static async deleteBook(bookId: number): Promise<void> {
    const db: Db = Db.get();
    try {
      await db.exec('DELETE FROM progress WHERE book_id = ?', [bookId]);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '删进度失败: %{public}s', (e as Error).message);
    }
    try {
      await db.exec('DELETE FROM chapter WHERE book_id = ?', [bookId]);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '删目录失败: %{public}s', (e as Error).message);
    }
    await ContentCache.clearBook(bookId);
    await db.exec('DELETE FROM book WHERE id = ?', [bookId]);
    hilog.info(DOMAIN, TAG, '已删除书 id=%{public}d', bookId);
  }

  /**
   * 启用 / 停用书源。
   *
   * 停用不动数据，只改 `enabled`：`listSources()`（搜索、详情、目录用的那个）
   * 只返回启用项，所以停用后所有入口都看不见它，但重新启用时规则还在。
   */
  static async setSourceEnabled(id: number, enabled: boolean): Promise<void> {
    await Db.get().exec(
      'UPDATE book_source SET enabled = ? WHERE id = ?', [enabled ? 1 : 0, id]);
    hilog.info(DOMAIN, TAG, '书源 %{public}d 已%s', id, enabled ? '启用' : '停用');
  }

  /**
   * 批量启用 / 停用。
   *
   * 书源体检后「停用垃圾源」可能一次动几百个源，逐条 UPDATE 就是几百次
   * ArkTS ↔ native 往返（实测能明显感觉到按钮按下去后没反应）。
   * 这里拼一条 `IN (...)`，按 500 个一片（SQLite 参数上限远大于此）。
   *
   * @returns 实际执行的分片数（0 表示 ids 为空）
   */
  static async setSourcesEnabled(ids: number[], enabled: boolean): Promise<number> {
    if (ids.length === 0) {
      return 0;
    }
    const db: Db = Db.get();
    const CHUNK: number = 500;
    let chunks: number = 0;
    for (let from = 0; from < ids.length; from += CHUNK) {
      const to: number = Math.min(from + CHUNK, ids.length);
      const marks: string[] = [];
      const args: Array<relationalStore.ValueType> = [enabled ? 1 : 0];
      for (let i = from; i < to; i++) {
        marks.push('?');
        args.push(ids[i]);
      }
      await db.exec(
        'UPDATE book_source SET enabled = ? WHERE id IN (' + marks.join(',') + ')', args);
      chunks++;
    }
    hilog.info(DOMAIN, TAG, '批量设置书源启用=%{public}s: %{public}d 个',
      enabled ? '是' : '否', ids.length);
    return chunks;
  }

  /** 某书源名下的书数（删源确认框里报数量用） */
  static async countBooksBySource(sourceId: number): Promise<number> {
    const v: relationalStore.ValueType | undefined = await Db.get().scalar(
      'SELECT COUNT(*) FROM book WHERE source_id = ?', [sourceId]);
    return v === undefined ? 0 : Number(v);
  }

  /**
   * 删除书源，**连带删掉它名下的书**。
   *
   * 为什么不只删源：书表的 `source_id` 没有外键，源一删这些书就成孤儿——
   * 书架会过滤掉它们（`listShelf`），但章节目录、进度、缓存还留在库里，
   * 用户看不到也删不掉，纯占空间。既然删源是显式操作，就连带清干净。
   *
   * @returns 连带删掉的书数
   */
  static async deleteSource(sourceId: number): Promise<number> {
    const db: Db = Db.get();
    const rows: Row[] = await db.query(
      'SELECT id FROM book WHERE source_id = ?', [sourceId]);
    for (let i = 0; i < rows.length; i++) {
      await BookService.deleteBook(Number(rows[i].get('id')));
    }
    await db.exec('DELETE FROM book_source WHERE id = ?', [sourceId]);
    hilog.info(DOMAIN, TAG, '已删除书源 %{public}d，连带 %{public}d 本书',
      sourceId, rows.length);
    return rows.length;
  }

  /** 全部书源（含未启用的），搜索页的源选择器用 */
  static async listSourcesAll(): Promise<BookSource[]> {
    const rows: Row[] = await Db.get().query(
      'SELECT * FROM book_source ORDER BY created_at ASC');
    const out: BookSource[] = [];
    for (let i = 0; i < rows.length; i++) {
      out.push(BookService.mapSource(rows[i]));
    }
    return out;
  }

  private static async findBookId(sourceId: number, bookUrl: string): Promise<number> {
    const db: Db = Db.get();
    const rows: Row[] = await db.query(
      'SELECT id FROM book WHERE source_id = ? AND book_url = ?', [sourceId, bookUrl]);
    return rows.length > 0 ? Number(rows[0].get('id')) : 0;
  }
}
