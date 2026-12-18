/**
 * ContentCache —— 正文缓存。
 *
 * ## 为什么要它
 *
 * 没有缓存时，每翻一章都要联网：
 * - 弱网/限流时表现为「翻页白屏」，用户以为 Books 坏了
 * - 来回翻同一章会重复抓，站点侧也容易触发反爬
 * - 改字号触发重排不重新抓（这个本来就不抓），但重进 App 又要等一遍
 *
 * ## 为什么缓存在业务层而不是 Worker 里
 *
 * 更早的方案想在 `JsvmWorker` 里拦 `hostSyncHttp`，这样连搜索/目录的
 * 底层 HTTP 都能复用。但 **Worker 里没有 `common.Context`**，
 * 拿不到 Context 就打不开 RDB（`getRdbStore` 必须给 Context）。
 * 把 Context 传进 Worker 会破坏「Worker 只处理数据、不碰平台能力」的边界。
 *
 * 折中：在 `BookService.fetchContent` 这一层缓存**最终拼好的正文**。
 * 代价是搜索/目录的原始 HTTP 不复用；收益是：
 * - 缓存的就是「一章的完整文本」，多页正文（`nextContentUrl`）天然合并在一个 key 下
 * - 完全不需要改 Worker 协议，风险面最小
 *
 * ## 为什么存明文
 *
 * 原计划存 deflate+base64 省空间。查过 SDK：`@ohos.zlib` **只提供文件级**
 * 的 `compressFile/decompressFile`，没有内存态 `compress(byte[])`。
 * 为几 KB 的正文写临时文件再读回来，I/O 成本高于节省的空间。
 * 所以直接存明文，`enc` 列保留给将来可能的编码格式。
 *
 * ## 硬限制
 *
 * RDB 单行 2 MB。`MAX_ROW_CHARS` 取 150 万字符留余量，
 * 超了就直接不缓存（照常返回正文，只是下次还要再抓）。
 */

import { common } from '@kit.AbilityKit';
import { relationalStore } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Db, Row } from '../data/Db';

const DOMAIN: number = 0x0F0F;
const TAG: string = 'ContentCache';

/** 单行上限保护（RDB 硬限制 2 MB，留 25% 余量给编码膨胀） */
const MAX_ROW_CHARS: number = 1500000;

/**
 * 正文抓取 / 清洗逻辑的版本号。
 *
 * ## 为什么需要它
 *
 * 正文缓存是按章节 URL 永久保留的（上限 500 章，按最近使用淘汰），
 * 但**抓取逻辑本身会变**：修过分页漏抓（e68e100）、改过 htmlToText、
 * 换过规则引擎的替换语义……这些改动对「已经缓存的章节」完全不生效，
 * 用户升级后读旧章还是旧结果，表现就是「明明修了，怎么还是缺最后一段」。
 *
 * 所以版本号一变，启动时清一次正文缓存，让旧章按需重新抓。
 * 缓存清空不丢数据：正文随时能重新抓，清空只影响一次打开速度。
 *
 * ## 什么时候 +1
 *
 * 任何会改变「同一章 URL 抓出来的正文」的改动：
 * - rules.js 的 collectContent / 分页 / 替换 / 清洗
 * - BookService.htmlToText
 * - 书源规则的解析语义（##、@textNodes 之类）
 *
 * 纯 UI / 排版 / DB 结构改动不用动它。
 */
const CACHE_VERSION: number = 3;
/** 版本号在 settings 表里的 key（不用 Settings 类：那条路径有内存缓存，跨模块写容易时序不一致） */
const K_CACHE_VERSION: string = 'content.cache.version';
/** 最多保留多少章正文。601 章的书全缓存约 5 MB，可控 */
const MAX_ENTRIES: number = 500;
/** 每写这么多次触发一次淘汰，避免每次 put 都 COUNT 全表 */
const EVICT_EVERY: number = 20;

/** 一次缓存查询的结果，带命中标记便于打日志 */
export class CacheHit {
  hit: boolean = false;
  body: string = '';
}

export class ContentCache {
  private static putCount: number = 0;

  /** 确保库已打开。幂等。版本变化时清一次正文缓存。 */
  static async init(ctx: common.Context): Promise<void> {
    await Db.get().init(ctx);
    await ContentCache.invalidateIfVersionChanged();
  }

  /**
   * 抓取逻辑版本变了就清空正文缓存。
   *
   * 每次进阅读页都会调一次（ContentCache.init 的调用点只有 ReaderNavigator），
   * 一次 SELECT 的成本可以忽略；版本一致时什么都不做。
   *
   * 写版本号直接用 SQL，不走 Settings：Settings 有内存缓存，跨模块写会出现
   * 「库里已经 2、内存还是 1」的时序问题；这个 key 只有本类用。
   */
  static async invalidateIfVersionChanged(): Promise<void> {
    try {
      const rows: Row[] = await Db.get().query(
        'SELECT value FROM settings WHERE key = ?', [K_CACHE_VERSION]);
      const v = rows.length > 0 ? rows[0].get('value') : undefined;
      const cur: string = v === undefined || v === null ? '' : String(v);
      if (cur === String(CACHE_VERSION)) {
        return;
      }
      await Db.get().exec('DELETE FROM content_cache');
      await Db.get().exec(
        'INSERT OR REPLACE INTO settings (key, value) VALUES (?, ?)',
        [K_CACHE_VERSION, String(CACHE_VERSION)]);
      hilog.info(DOMAIN, TAG, '正文抓取逻辑版本 %{public}s → %{public}d，已清空正文缓存',
        cur.length > 0 ? cur : '(未记录)', CACHE_VERSION);
    } catch (e) {
      // 清缓存失败不能影响读书：下次进阅读页再试
      hilog.warn(DOMAIN, TAG, '检查正文缓存版本失败: %{public}s', (e as Error).message);
    }
  }

  /** 当前抓取逻辑版本（单测/探针用） */
  static cacheVersion(): number {
    return CACHE_VERSION;
  }

  /** 读缓存。命中会顺手更新 used_at（失败不影响读取）。 */
  static async get(url: string): Promise<CacheHit> {
    const out: CacheHit = new CacheHit();
    if (url.length === 0) {
      return out;
    }
    try {
      const rows: Row[] = await Db.get().query(
        'SELECT body FROM content_cache WHERE url = ?', [url]);
      if (rows.length === 0) {
        return out;
      }
      const v = rows[0].get('body');
      const body: string = v === undefined ? '' : String(v);
      if (body.length === 0) {
        return out;
      }
      out.hit = true;
      out.body = body;
      // 记录「最近用过」，淘汰时按它升序删。
      // 这是记账，不参与取值，所以失败可以吞掉。
      Db.get().exec('UPDATE content_cache SET used_at = ? WHERE url = ?', [Date.now(), url])
        .catch((): void => {});
      return out;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '读缓存失败: %{public}s', (e as Error).message);
      return out;
    }
  }

  /**
   * 写缓存。失败一律吞掉——缓存坏了不能影响读书。
   *
   * @param bookId 0 表示不属于某本书（例如探针里的临时抓取）
   */
  static async put(url: string, body: string, bookId: number): Promise<void> {
    if (url.length === 0 || body.length === 0) {
      return;
    }
    // 错误页/兜底串绝不入缓存，否则会把一次偶发失败固化下来
    if (body.indexOf('__ERR__') === 0 || body.indexOf('__UNSUPPORTED__') === 0) {
      return;
    }
    if (body.length > MAX_ROW_CHARS) {
      hilog.warn(DOMAIN, TAG, '正文过长跳过缓存: %{public}d 字', body.length);
      return;
    }
    const now: number = Date.now();
    try {
      const v: relationalStore.ValuesBucket = {
        'url': url,
        'book_id': bookId,
        'body': body,
        'enc': 'raw',
        'bytes': body.length,
        'created_at': now,
        'used_at': now
      };
      // 先删后插：走 INSERT OR REPLACE 会依赖 RDB 的冲突策略，
      // 显式删除语义更清楚，也顺带能在替换时刷新 created_at。
      await Db.get().exec('DELETE FROM content_cache WHERE url = ?', [url]);
      await Db.get().insert('content_cache', v);
      ContentCache.putCount++;
      if (ContentCache.putCount % EVICT_EVERY === 0) {
        await ContentCache.evict(MAX_ENTRIES);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '写缓存失败: %{public}s', (e as Error).message);
    }
  }

  /** 超出 keep 条就按 used_at 最旧开始删。 */
  static async evict(keep: number): Promise<number> {
    try {
      const total: relationalStore.ValueType | undefined =
        await Db.get().scalar('SELECT COUNT(*) FROM content_cache');
      const n: number = total === undefined ? 0 : Number(total);
      if (n <= keep) {
        return 0;
      }
      const drop: number = n - keep;
      // 子查询取最旧的 drop 条，按主键删
      await Db.get().exec(
        'DELETE FROM content_cache WHERE url IN ('
        + 'SELECT url FROM content_cache ORDER BY used_at ASC LIMIT ?)', [drop]);
      hilog.info(DOMAIN, TAG, '淘汰缓存 %{public}d 条（剩 %{public}d）', drop, keep);
      return drop;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '淘汰失败: %{public}s', (e as Error).message);
      return 0;
    }
  }

  /** 删一本书的全部正文缓存（删书 / 清书架时用） */
  static async clearBook(bookId: number): Promise<void> {
    try {
      await Db.get().exec('DELETE FROM content_cache WHERE book_id = ?', [bookId]);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '清书缓存失败: %{public}s', (e as Error).message);
    }
  }

  /** 清空全部缓存 */
  static async clearAll(): Promise<void> {
    try {
      await Db.get().exec('DELETE FROM content_cache');
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '清空缓存失败: %{public}s', (e as Error).message);
    }
  }

  /**
   * 列出缓存里所有的正文 key（章节 URL）。
   *
   * 用来在目录页标出「哪些章已经缓存、离线也能读」。
   *
   * ## 为什么按 URL 比对，而不是按 book_id
   *
   * 换源之后书的 id 不变，但章节 URL 全换了。
   * 按 `book_id` 查会把**旧源**的缓存也算进来（那些 URL 已经不是当前源的章节了），
   * 按 URL 比对才是「当前源这一章的正文在缓存里」。
   *
   * 缓存上限 500 条，一次全查很便宜。
   */
  static async cachedUrls(): Promise<string[]> {
    const out: string[] = [];
    try {
      const rows: Row[] = await Db.get().query('SELECT url FROM content_cache', []);
      for (let i = 0; i < rows.length; i++) {
        const v = rows[i].get('url');
        if (v !== undefined && v !== null) {
          out.push(String(v));
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '查缓存清单失败: %{public}s', (e as Error).message);
    }
    return out;
  }

  /** 缓存统计，给调试与探针用 */
  static async stats(): Promise<string> {
    try {
      const rows: Row[] = await Db.get().query(
        'SELECT COUNT(*) AS n, IFNULL(SUM(bytes),0) AS b FROM content_cache');
      if (rows.length === 0) {
        return '0 章 / 0 字';
      }
      const n = Number(rows[0].get('n'));
      const b = Number(rows[0].get('b'));
      return n + ' 章 / ' + b + ' 字';
    } catch (e) {
      return '统计失败';
    }
  }
}
