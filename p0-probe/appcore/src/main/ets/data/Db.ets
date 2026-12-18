/**
 * Db —— RDB 封装。
 *
 * 设计要点：
 * - 单例，`getRdbStore` 同一进程内同名库只能创建一次
 * - 建表用 `CREATE TABLE IF NOT EXISTS`，启动时无条件执行（幂等）
 * - 查询返回 `Map<string, ValueType>`，避免 ArkTS 的 index signature 限制
 *
 * 表设计原则：书源规则存 **JSON 字符串**而不是拆成列——规则结构会随版本变，
 * 存字符串更灵活，也便于整份导入导出。
 */

import { relationalStore } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0F0F;
const TAG: string = 'Db';
const DB_NAME: string = 'legado.db';

/** 一行数据：列名 → 值 */
export type Row = Map<string, relationalStore.ValueType>;

const DDL: string[] = [
  `CREATE TABLE IF NOT EXISTS book_source (
     id INTEGER PRIMARY KEY AUTOINCREMENT,
     name TEXT NOT NULL,
     url TEXT NOT NULL UNIQUE,
     search_url TEXT NOT NULL DEFAULT '',
     explore_url TEXT NOT NULL DEFAULT '',
     rule_search TEXT,
     rule_book_info TEXT,
     rule_toc TEXT,
     rule_content TEXT,
     header TEXT NOT NULL DEFAULT '',
     enabled INTEGER NOT NULL DEFAULT 1,
     created_at INTEGER NOT NULL DEFAULT 0
   )`,
  `CREATE TABLE IF NOT EXISTS book (
     id INTEGER PRIMARY KEY AUTOINCREMENT,
     source_id INTEGER NOT NULL,
     name TEXT NOT NULL,
     author TEXT NOT NULL DEFAULT '',
     cover_url TEXT NOT NULL DEFAULT '',
     book_url TEXT NOT NULL,
     toc_url TEXT NOT NULL DEFAULT '',
     total_chapter INTEGER NOT NULL DEFAULT 0,
     created_at INTEGER NOT NULL DEFAULT 0,
     kind TEXT NOT NULL DEFAULT '',
     intro TEXT NOT NULL DEFAULT '',
     last_chapter TEXT NOT NULL DEFAULT '',
     updated_at INTEGER NOT NULL DEFAULT 0,
     UNIQUE(source_id, book_url)
   )`,
  `CREATE TABLE IF NOT EXISTS chapter (
     book_id INTEGER NOT NULL,
     idx INTEGER NOT NULL,
     name TEXT NOT NULL DEFAULT '',
     url TEXT NOT NULL,
     PRIMARY KEY (book_id, idx)
   )`,
  `CREATE TABLE IF NOT EXISTS progress (
     book_id INTEGER PRIMARY KEY,
     chapter_index INTEGER NOT NULL DEFAULT 0,
     char_offset INTEGER NOT NULL DEFAULT 0,
     updated_at INTEGER NOT NULL DEFAULT 0
   )`,
  // 键值设置表：字号、主题这类全局偏好，不值得为每个都加一列
  `CREATE TABLE IF NOT EXISTS settings (
     key TEXT PRIMARY KEY,
     value TEXT NOT NULL DEFAULT ''
   )`,
  // 正文缓存。**不是可有可无的优化**：不缓存时每翻一章都要联网，
  // 弱网或站点限流直接表现为「翻页白屏」，重进同一章又要等一遍。
  //
  // body 存的是**压缩后**的内容（enc='gz' 时是 deflate-raw 的 base64），
  // 原因：RDB 对 TEXT 的支持最稳，而正文明文体积大；
  // 2,900 字正文压完约 3~4 KB。
  // enc='raw' 是压缩失败时的退化形态，保证任何情况下都能存。
  //
  // 单行硬限制：RDB 单行上限 2 MB，所以 put 时会拒收压缩后 > 1.5 MB 的内容。
  `CREATE TABLE IF NOT EXISTS content_cache (
     url TEXT PRIMARY KEY,
     book_id INTEGER NOT NULL DEFAULT 0,
     body TEXT NOT NULL,
     enc TEXT NOT NULL DEFAULT 'gz',
     bytes INTEGER NOT NULL DEFAULT 0,
     created_at INTEGER NOT NULL DEFAULT 0,
     used_at INTEGER NOT NULL DEFAULT 0
   )`
];

export class Db {
  private static inst: Db | undefined = undefined;
  private store: relationalStore.RdbStore | undefined = undefined;

  static get(): Db {
    if (Db.inst === undefined) {
      Db.inst = new Db();
    }
    return Db.inst;
  }

  /**
   * 打开数据库并建表。重复调用是幂等的。
   *
   * @param name 库名。默认生产库 `legado.db`；单测传独立名字（如 `p0-test.db`），
   *             避免测试写进用户的真实数据。清理用 `relationalStore.deleteRdbStore`。
   */
  async init(ctx: common.Context, name: string = DB_NAME): Promise<void> {
    if (this.store !== undefined) {
      return;
    }
    const cfg: relationalStore.StoreConfig = {
      name: name,
      securityLevel: relationalStore.SecurityLevel.S1
    };
    this.store = await relationalStore.getRdbStore(ctx, cfg);
    for (let i = 0; i < DDL.length; i++) {
      await this.store.executeSql(DDL[i]);
    }
    // 轻量迁移：老库补列。加不上（已存在）就忽略。
    const migrations: string[] = [
      `ALTER TABLE book_source ADD COLUMN search_url TEXT NOT NULL DEFAULT ''`,
      `ALTER TABLE book_source ADD COLUMN explore_url TEXT NOT NULL DEFAULT ''`,
      // 书源自定义请求头（Referer/UA/Cookie…）。真实书源里约 1/3 需要它。
      `ALTER TABLE book_source ADD COLUMN header TEXT NOT NULL DEFAULT ''`,
      // 详情页需要的字段。老库是 5 列，这里补齐；新库建表时已经带上，
      // ALTER 会失败并被忽略——两种情况都收敛到同一结构。
      `ALTER TABLE book ADD COLUMN kind TEXT NOT NULL DEFAULT ''`,
      `ALTER TABLE book ADD COLUMN intro TEXT NOT NULL DEFAULT ''`,
      `ALTER TABLE book ADD COLUMN last_chapter TEXT NOT NULL DEFAULT ''`,
      `ALTER TABLE book ADD COLUMN updated_at INTEGER NOT NULL DEFAULT 0`
    ];
    for (let i = 0; i < migrations.length; i++) {
      try {
        await this.store.executeSql(migrations[i]);
      } catch (e) {
        // 列已存在，正常
      }
    }
    // 索引单独建：淘汰策略按 used_at 升序，没有索引在全表扫描时会明显变慢
    try {
      await this.store.executeSql(
        'CREATE INDEX IF NOT EXISTS idx_content_cache_used ON content_cache(used_at)');
    } catch (e) {
      // 索引已存在
    }
    hilog.info(DOMAIN, TAG, '数据库就绪, %{public}d 张表', DDL.length);
  }

  private need(): relationalStore.RdbStore {
    if (this.store === undefined) {
      throw new Error('Db 未初始化，先调 init()');
    }
    return this.store;
  }

  /**
   * 插入，返回 rowId。
   * @param conflict 冲突策略。键值表这类 upsert 传 `ON_CONFLICT_REPLACE`，
   *                 比「先 insert 撞主键、再 catch 里 UPDATE」少一次往返。
   */
  async insert(table: string, values: relationalStore.ValuesBucket,
    conflict?: relationalStore.ConflictResolution): Promise<number> {
    const s: relationalStore.RdbStore = this.need();
    if (conflict === undefined) {
      return await s.insert(table, values);
    }
    return await s.insert(table, values, conflict);
  }

  /**
   * 批量插入，返回成功行数。
   *
   * ## 为什么必须有这个
   *
   * 一本 2,500 章的书，用 `await insert()` 逐条写要 2,500 次「ArkTS ↔ native」
   * 往返。实测这本就是「点搜索结果后要等好几秒」的主因——UI 线程虽然没阻塞，
   * 但一直有微任务在跑，列表/骨架屏的帧就被挤掉了。
   *
   * `batchInsert` 一次跨层，内部拼多值 INSERT。分片是为了避免单条 SQL
   * 参数过多（RDB 文档明确说 values 过大会被拆成多条语句，自己拆更可控）。
   *
   * 注意：**不自动开事务**。要「要么全成、要么全不成」请在外面包 begin/commit
   * （刷新目录、换源都这么用）。这里只负责快。
   */
  async batchInsert(table: string, rows: relationalStore.ValuesBucket[]): Promise<number> {
    if (rows.length === 0) {
      return 0;
    }
    const s: relationalStore.RdbStore = this.need();
    // 每片 200 行：章节表一行 3 列，200 行 = 600 个参数，远低于 SQLite 上限
    const CHUNK: number = 200;
    let inserted: number = 0;
    for (let from = 0; from < rows.length; from += CHUNK) {
      const to: number = Math.min(from + CHUNK, rows.length);
      const slice: relationalStore.ValuesBucket[] = rows.slice(from, to);
      inserted += await s.batchInsert(table, slice);
    }
    return inserted;
  }

  /**
   * 开事务。刷新目录是「先清空再写入」，
   * 中途失败会让书失去整份目录——必须包在事务里。
   *
   * 调用方负责在 finally 里 commit 或 rollback（二选一）。
   */
  async begin(): Promise<void> {
    await this.need().beginTransaction();
  }

  async commit(): Promise<void> {
    await this.need().commit();
  }

  async rollback(): Promise<void> {
    try {
      await this.need().rollBack();
    } catch (e) {
      // 事务可能已因错误自动结束，回滚失败不该覆盖原始错误
    }
  }

  /** 执行 SQL（DDL 或 DML） */
  async exec(sql: string, args?: Array<relationalStore.ValueType>): Promise<void> {
    const s: relationalStore.RdbStore = this.need();
    if (args === undefined) {
      await s.executeSql(sql);
    } else {
      await s.executeSql(sql, args);
    }
  }

  /** 查询，返回行数组 */
  async query(sql: string, args?: Array<relationalStore.ValueType>): Promise<Row[]> {
    const s: relationalStore.RdbStore = this.need();
    const rs: relationalStore.ResultSet = args === undefined
      ? await s.querySql(sql)
      : await s.querySql(sql, args);
    const out: Row[] = [];
    try {
      const names: Array<string> = rs.columnNames;
      while (rs.goToNextRow()) {
        const row: Row = new Map<string, relationalStore.ValueType>();
        for (let i = 0; i < names.length; i++) {
          row.set(names[i], rs.getValue(i));
        }
        out.push(row);
      }
    } finally {
      rs.close();
    }
    return out;
  }

  /** 查单个值，没有则返回 undefined */
  async scalar(sql: string, args?: Array<relationalStore.ValueType>): Promise<relationalStore.ValueType | undefined> {
    const rows: Row[] = await this.query(sql, args);
    if (rows.length === 0) {
      return undefined;
    }
    const first: Row = rows[0];
    const it = first.values();
    const n = it.next();
    return n.done ? undefined : n.value;
  }

  /**
   * 关闭库并释放句柄。
   *
   * 只清 `store`、不换实例：`Db.get()` 的引用一直有效，下次 `init()` 重新打开。
   * 单测用它模拟「进程退出」，也可让 `deleteRdbStore` 能删掉测试库。
   */
  async close(): Promise<void> {
    const s: relationalStore.RdbStore | undefined = this.store;
    this.store = undefined;
    if (s !== undefined) {
      try {
        await s.close();
      } catch (e) {
        hilog.warn(DOMAIN, TAG, '关库失败: %{public}s', (e as Error).message);
      }
    }
  }

  /** 清空所有表（仅调试用） */
  async wipe(): Promise<void> {
    await this.exec('DELETE FROM progress');
    await this.exec('DELETE FROM chapter');
    await this.exec('DELETE FROM book');
    await this.exec('DELETE FROM book_source');
  }
}
