/**
 * BackupService —— 本地备份与恢复。
 *
 * ## 备份什么
 *
 * 五张表：`book_source`（书源）、`book`（书架）、`chapter`（目录）、
 * `progress`（阅读进度）、`settings`（字号/主题/语速这类偏好）。
 *
 * **`content_cache` 不进备份**：它是可再生的缓存，几十 MB 的正文塞进 JSON
 * 既慢又没意义，恢复后翻一章就自动补上了。
 *
 * ## 为什么存 id
 *
 * `book.source_id` 指向 `book_source.id`，`chapter.book_id` / `progress.book_id`
 * 指向 `book.id`。备份必须带上**原 id** 并在恢复时按原 id 写回，
 * 否则联查全断——书架上每本书都会变成「书源不存在」。
 * SQLite 允许 `INTEGER PRIMARY KEY` 显式赋值，插完自增序列会接着最大值往后走。
 *
 * ## 为什么整份恢复要包事务
 *
 * 恢复是「先清空再写入」。中途失败（文件缺字段、磁盘满）如果只清了一半，
 * 用户的书架和书源就一起没了。包在事务里，失败能整体回滚到恢复前。
 *
 * ## 文件读写
 *
 * 全部走 `DocumentViewPicker`：用户自己选目录/选文件，按需授权，
 * App 不声明任何存储权限，也不用关心沙箱路径。
 */

import { common } from '@kit.AbilityKit';
import { picker } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { relationalStore } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Db, Row } from '../data/Db';
import { Settings } from '../data/Settings';
import { FileUri } from '../common/FileUri';

const DOMAIN: number = 0x0F0F;
const TAG: string = 'Backup';

/** 备份格式版本。将来加字段靠它做兼容 */
export const BACKUP_VERSION: number = 1;
const APP_TAG: string = 'legado-harmony';

/** 书源（备份用，字段与 DB 列一一对应） */
class BkSource {
  id: number = 0;
  name: string = '';
  url: string = '';
  searchUrl: string = '';
  exploreUrl: string = '';
  ruleSearch: string = '';
  ruleBookInfo: string = '';
  ruleToc: string = '';
  ruleContent: string = '';
  header: string = '';
  enabled: boolean = true;
  createdAt: number = 0;
}

class BkBook {
  id: number = 0;
  sourceId: number = 0;
  name: string = '';
  author: string = '';
  coverUrl: string = '';
  bookUrl: string = '';
  tocUrl: string = '';
  totalChapter: number = 0;
  kind: string = '';
  intro: string = '';
  lastChapter: string = '';
  updatedAt: number = 0;
  createdAt: number = 0;
}

class BkChapter {
  bookId: number = 0;
  idx: number = 0;
  name: string = '';
  url: string = '';
}

class BkProgress {
  bookId: number = 0;
  chapterIndex: number = 0;
  charOffset: number = 0;
  updatedAt: number = 0;
}

class BkSetting {
  key: string = '';
  value: string = '';
}

class BackupDoc {
  app: string = APP_TAG;
  version: number = BACKUP_VERSION;
  exportedAt: number = 0;
  sources: BkSource[] = [];
  books: BkBook[] = [];
  chapters: BkChapter[] = [];
  progress: BkProgress[] = [];
  settings: BkSetting[] = [];
}

/** 恢复结果。字段给页面直接展示用 */
export class RestoreResult {
  ok: boolean = false;
  msg: string = '';
  sources: number = 0;
  books: number = 0;
  chapters: number = 0;
}

/** 备份内容规模，给页面显示「将备份什么」 */
export class BackupCounts {
  sources: number = 0;
  books: number = 0;
  chapters: number = 0;
  /** 预估 JSON 体积（字节）。按当前内容真算一次，不是拍脑袋估 */
  bytes: number = 0;
}

function num(v: relationalStore.ValueType | undefined): number {
  return v === undefined ? 0 : Number(v);
}

function str(v: relationalStore.ValueType | undefined): string {
  return v === undefined ? '' : String(v);
}

export class BackupService {
  /** 读一行书源 */
  private static rowToSource(r: Row): BkSource {
    const s = new BkSource();
    s.id = num(r.get('id'));
    s.name = str(r.get('name'));
    s.url = str(r.get('url'));
    s.searchUrl = str(r.get('search_url'));
    s.exploreUrl = str(r.get('explore_url'));
    s.ruleSearch = str(r.get('rule_search'));
    s.ruleBookInfo = str(r.get('rule_book_info'));
    s.ruleToc = str(r.get('rule_toc'));
    s.ruleContent = str(r.get('rule_content'));
    s.header = str(r.get('header'));
    s.enabled = num(r.get('enabled')) !== 0;
    s.createdAt = num(r.get('created_at'));
    return s;
  }

  private static rowToBook(r: Row): BkBook {
    const b = new BkBook();
    b.id = num(r.get('id'));
    b.sourceId = num(r.get('source_id'));
    b.name = str(r.get('name'));
    b.author = str(r.get('author'));
    b.coverUrl = str(r.get('cover_url'));
    b.bookUrl = str(r.get('book_url'));
    b.tocUrl = str(r.get('toc_url'));
    b.totalChapter = num(r.get('total_chapter'));
    b.kind = str(r.get('kind'));
    b.intro = str(r.get('intro'));
    b.lastChapter = str(r.get('last_chapter'));
    b.updatedAt = num(r.get('updated_at'));
    b.createdAt = num(r.get('created_at'));
    return b;
  }

  /** 生成整份备份 JSON 文本 */
  static async exportJson(): Promise<string> {
    // 偏好写在内存、异步落库，先等落盘再读表——否则导出的可能是几毫秒前的旧值
    await Settings.flush();
    const db: Db = Db.get();
    const doc = new BackupDoc();
    doc.exportedAt = Date.now();

    const sRows: Row[] = await db.query('SELECT * FROM book_source ORDER BY id');
    for (let i = 0; i < sRows.length; i++) {
      doc.sources.push(BackupService.rowToSource(sRows[i]));
    }

    const bRows: Row[] = await db.query('SELECT * FROM book ORDER BY id');
    for (let i = 0; i < bRows.length; i++) {
      doc.books.push(BackupService.rowToBook(bRows[i]));
    }

    const cRows: Row[] = await db.query('SELECT book_id, idx, name, url FROM chapter ORDER BY book_id, idx');
    for (let i = 0; i < cRows.length; i++) {
      const c = new BkChapter();
      c.bookId = num(cRows[i].get('book_id'));
      c.idx = num(cRows[i].get('idx'));
      c.name = str(cRows[i].get('name'));
      c.url = str(cRows[i].get('url'));
      doc.chapters.push(c);
    }

    const pRows: Row[] = await db.query('SELECT * FROM progress ORDER BY book_id');
    for (let i = 0; i < pRows.length; i++) {
      const p = new BkProgress();
      p.bookId = num(pRows[i].get('book_id'));
      p.chapterIndex = num(pRows[i].get('chapter_index'));
      p.charOffset = num(pRows[i].get('char_offset'));
      p.updatedAt = num(pRows[i].get('updated_at'));
      doc.progress.push(p);
    }

    const tRows: Row[] = await db.query('SELECT key, value FROM settings ORDER BY key');
    for (let i = 0; i < tRows.length; i++) {
      const t = new BkSetting();
      t.key = str(tRows[i].get('key'));
      t.value = str(tRows[i].get('value'));
      doc.settings.push(t);
    }

    hilog.info(DOMAIN, TAG, '导出 %{public}d 源 / %{public}d 书 / %{public}d 章',
      doc.sources.length, doc.books.length, doc.chapters.length);
    return JSON.stringify(doc);
  }

  /** 备份规模（表格里的「N 个书源 / N 本书」） */
  static async counts(): Promise<BackupCounts> {
    const out = new BackupCounts();
    try {
      const db: Db = Db.get();
      const s: relationalStore.ValueType | undefined =
        await db.scalar('SELECT COUNT(*) FROM book_source');
      const b: relationalStore.ValueType | undefined =
        await db.scalar('SELECT COUNT(*) FROM book');
      const c: relationalStore.ValueType | undefined =
        await db.scalar('SELECT COUNT(*) FROM chapter');
      out.sources = s === undefined ? 0 : Number(s);
      out.books = b === undefined ? 0 : Number(b);
      out.chapters = c === undefined ? 0 : Number(c);
      // 体积按 **UTF-8 字节**算，不能用 `text.length`：
      // 后者是 UTF-16 码元数，中文一个字算 1，落盘是 3 字节——
      // 实测 72,595 字符的文件有 92,012 字节，差 27%。
      const text: string = await BackupService.exportJson();
      const enc: util.TextEncoder = new util.TextEncoder();
      out.bytes = enc.encodeInto(text).length;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '统计失败: %{public}s', (e as Error).message);
    }
    return out;
  }

  /**
   * 恢复：清空五张表后按原 id 写回。
   *
   * 解析失败/字段缺失都当失败处理，事务回滚，不会留下半份数据。
   */
  static async importJson(text: string): Promise<RestoreResult> {
    const out = new RestoreResult();
    let doc: BackupDoc;
    try {
      doc = JSON.parse(text) as BackupDoc;
    } catch (e) {
      out.msg = '不是合法的 JSON';
      return out;
    }
    // 兼容：没有 app 标记但结构对的也认（用户可能手工拼过）
    if (doc === undefined || doc === null || doc.books === undefined || doc.sources === undefined) {
      out.msg = '缺少 sources / books 字段';
      return out;
    }
    const sources: BkSource[] = doc.sources === undefined ? [] : doc.sources;
    const books: BkBook[] = doc.books === undefined ? [] : doc.books;
    const chapters: BkChapter[] = doc.chapters === undefined ? [] : doc.chapters;
    const progress: BkProgress[] = doc.progress === undefined ? [] : doc.progress;
    const settings: BkSetting[] = doc.settings === undefined ? [] : doc.settings;
    if (sources.length === 0 && books.length === 0) {
      out.msg = '备份里没有书源，也没有书';
      return out;
    }

    const db: Db = Db.get();
    await db.begin();
    try {
      await db.exec('DELETE FROM progress');
      await db.exec('DELETE FROM chapter');
      await db.exec('DELETE FROM book');
      await db.exec('DELETE FROM book_source');
      await db.exec('DELETE FROM settings');

      for (let i = 0; i < sources.length; i++) {
        const s: BkSource = sources[i];
        const v: relationalStore.ValuesBucket = {
          'id': s.id === undefined ? 0 : s.id,
          'name': s.name === undefined ? '' : s.name,
          'url': s.url === undefined ? '' : s.url,
          'search_url': s.searchUrl === undefined ? '' : s.searchUrl,
          'explore_url': s.exploreUrl === undefined ? '' : s.exploreUrl,
          'rule_search': s.ruleSearch === undefined ? '' : s.ruleSearch,
          'rule_book_info': s.ruleBookInfo === undefined ? '' : s.ruleBookInfo,
          'rule_toc': s.ruleToc === undefined ? '' : s.ruleToc,
          'rule_content': s.ruleContent === undefined ? '' : s.ruleContent,
          'header': s.header === undefined ? '' : s.header,
          'enabled': s.enabled === false ? 0 : 1,
          'created_at': s.createdAt === undefined ? 0 : s.createdAt
        };
        await db.insert('book_source', v);
      }

      for (let i = 0; i < books.length; i++) {
        const b: BkBook = books[i];
        const v: relationalStore.ValuesBucket = {
          'id': b.id === undefined ? 0 : b.id,
          'source_id': b.sourceId === undefined ? 0 : b.sourceId,
          'name': b.name === undefined ? '' : b.name,
          'author': b.author === undefined ? '' : b.author,
          'cover_url': b.coverUrl === undefined ? '' : b.coverUrl,
          'book_url': b.bookUrl === undefined ? '' : b.bookUrl,
          'toc_url': b.tocUrl === undefined ? '' : b.tocUrl,
          'total_chapter': b.totalChapter === undefined ? 0 : b.totalChapter,
          'created_at': b.createdAt === undefined ? 0 : b.createdAt,
          'kind': b.kind === undefined ? '' : b.kind,
          'intro': b.intro === undefined ? '' : b.intro,
          'last_chapter': b.lastChapter === undefined ? '' : b.lastChapter,
          'updated_at': b.updatedAt === undefined ? 0 : b.updatedAt
        };
        await db.insert('book', v);
      }

      for (let i = 0; i < chapters.length; i++) {
        const c: BkChapter = chapters[i];
        const v: relationalStore.ValuesBucket = {
          'book_id': c.bookId === undefined ? 0 : c.bookId,
          'idx': c.idx === undefined ? 0 : c.idx,
          'name': c.name === undefined ? '' : c.name,
          'url': c.url === undefined ? '' : c.url
        };
        await db.insert('chapter', v);
      }

      for (let i = 0; i < progress.length; i++) {
        const p: BkProgress = progress[i];
        const v: relationalStore.ValuesBucket = {
          'book_id': p.bookId === undefined ? 0 : p.bookId,
          'chapter_index': p.chapterIndex === undefined ? 0 : p.chapterIndex,
          'char_offset': p.charOffset === undefined ? 0 : p.charOffset,
          'updated_at': p.updatedAt === undefined ? 0 : p.updatedAt
        };
        await db.insert('progress', v);
      }

      for (let i = 0; i < settings.length; i++) {
        const t: BkSetting = settings[i];
        const v: relationalStore.ValuesBucket = {
          'key': t.key === undefined ? '' : t.key,
          'value': t.value === undefined ? '' : t.value
        };
        await db.insert('settings', v);
      }

      await db.commit();
    } catch (e) {
      await db.rollback();
      out.msg = '写入失败（已回滚）: ' + (e as Error).message;
      hilog.error(DOMAIN, TAG, '恢复失败: %{public}s', (e as Error).message);
      return out;
    }

    out.ok = true;
    // settings 表被整表覆盖过，内存缓存必须作废，否则读到的是恢复前的偏好
    Settings.invalidate();
    out.sources = sources.length;
    out.books = books.length;
    out.chapters = chapters.length;
    out.msg = out.sources + ' 个书源 / ' + out.books + ' 本书 / ' + out.chapters + ' 章';
    hilog.info(DOMAIN, TAG, '恢复完成：%{public}s', out.msg);
    return out;
  }

  /**
   * 备份到文件：先导出 JSON，再让用户选保存位置。
   * @returns 用户取消返回空串
   */
  static async saveToFile(ctx: common.UIAbilityContext): Promise<string> {
    const text: string = await BackupService.exportJson();
    const p: picker.DocumentViewPicker = new picker.DocumentViewPicker(ctx);
    const opt: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
    opt.newFileNames = [BackupService.fileName()];
    const uris: string[] = await p.save(opt);
    if (uris.length === 0) {
      return '';
    }
    const uri: string = uris[0];
    // 不能直接 writeSync(uri)：picker 给的是 URI，fs 的路径 API 不认
    FileUri.writeText(uri, text);
    hilog.info(DOMAIN, TAG, '备份写入 %{public}d 字节', text.length);
    return uri;
  }

  /**
   * 从文件恢复。
   * @returns 空串 = 用户取消；其余是文件内容
   */
  static async pickFileText(ctx: common.UIAbilityContext): Promise<string> {
    const p: picker.DocumentViewPicker = new picker.DocumentViewPicker(ctx);
    const opt: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
    opt.maxSelectNumber = 1;
    const uris: string[] = await p.select(opt);
    if (uris.length === 0) {
      return '';
    }
    return FileUri.readText(uris[0]);
  }

  /** 文件名带日期，方便一周多次备份互相不覆盖 */
  static fileName(): string {
    const d: Date = new Date();
    const p2 = (n: number): string => (n < 10 ? '0' : '') + n;
    return 'legado-backup-' + d.getFullYear() + p2(d.getMonth() + 1) + p2(d.getDate())
      + '-' + p2(d.getHours()) + p2(d.getMinutes()) + '.json';
  }

  /** 人类可读体积 */
  static sizeText(bytes: number): string {
    if (bytes < 1024) {
      return bytes + ' B';
    }
    if (bytes < 1024 * 1024) {
      return (bytes / 1024).toFixed(1) + ' KB';
    }
    return (bytes / 1024 / 1024).toFixed(2) + ' MB';
  }
}
