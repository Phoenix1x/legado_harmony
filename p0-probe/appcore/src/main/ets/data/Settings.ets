/**
 * Settings —— 全局偏好读写（键值表）。
 *
 * 为什么用键值表而不是给每个设置加一列：
 *   设置项会持续增加（字号、主题、行距、翻页动画…），
 *   每加一个就 ALTER TABLE 一次太重。键值表一次建好，之后随便加。
 *
 * 代价是没法用 SQL 直接查询/约束值类型，但设置项都是「读出来自己解析」，
 * 不需要数据库帮我们校验。
 *
 * ## 内存做事实源，DB 只做持久化
 *
 * 偏好是**高频读、低频写**：进一次阅读页要读 9~11 个键，每次都查库就是
 * 9~11 次 IPC。更要紧的是「写完立刻读」在异步 RDB 上本来就不成立——
 * 写和读是两条独立的异步任务，完成顺序不保证（曾经因此出现
 * 「切深空要点两遍」）。所以这里让内存做唯一事实源：
 *
 * - `init(ctx)` 一次性把整张表读进内存（只有几十行，代价可忽略）
 * - `get*` 命中内存直接返回；没命中（未 init / 键不存在）再查库并回填
 * - `set` 先写内存，再异步落库；落库失败只记日志，**不回滚内存**
 *
 * `flush()` 等所有在途写入落盘（备份导出前、App 退后台时用）；
 * `invalidate()` 清缓存（恢复备份整表覆盖后必须调）。
 */

import { relationalStore } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Db, Row } from './Db';

const DOMAIN: number = 0x0F0F;
const TAG: string = 'Settings';

export class Settings {
  /** key → value 全量缓存。undefined = 还没加载过 */
  private static mem: Map<string, string> | undefined = undefined;
  /** 在途落库任务。flush() 等它 */
  private static pending: Promise<void> = Promise.resolve();

  /**
   * 预载整张 settings 表。启动时调一次；不调也能用（首次读会懒加载回填）。
   * @param ctx 用于打开数据库
   */
  static async init(ctx: common.Context): Promise<void> {
    await Db.get().init(ctx);
    const rows: Row[] = await Db.get().query('SELECT key, value FROM settings');
    const m: Map<string, string> = new Map<string, string>();
    for (let i = 0; i < rows.length; i++) {
      const k = rows[i].get('key');
      const v = rows[i].get('value');
      m.set(k === undefined ? '' : String(k), v === undefined ? '' : String(v));
    }
    Settings.mem = m;
  }

  /** 清空缓存。下次读会回源并逐键回填（恢复备份覆盖整表后必须调） */
  static invalidate(): void {
    if (Settings.mem !== undefined) {
      Settings.mem.clear();
    }
  }

  /** 等所有在途写入落盘 */
  static async flush(): Promise<void> {
    await Settings.pending;
  }

  /** 读字符串，没有就用默认值 */
  static async getStr(key: string, def: string): Promise<string> {
    const cached: string | undefined = Settings.mem === undefined ? undefined : Settings.mem.get(key);
    if (cached !== undefined) {
      return cached;
    }
    const fromDb: string | undefined = await Settings.readBack(key);
    return fromDb === undefined ? def : fromDb;
  }

  /** 读整数，解析失败用默认值 */
  static async getInt(key: string, def: number): Promise<number> {
    const s: string = await Settings.getStr(key, '');
    if (s.length === 0) {
      return def;
    }
    const n: number = parseInt(s, 10);
    return isNaN(n) ? def : n;
  }

  /**
   * 写（存在就覆盖）。
   *
   * 先更内存再落库：调用方拿到返回时内存已是新值，读者不会看到旧值。
   * 落库用 `ON_CONFLICT_REPLACE` 一条语句完成 upsert——旧实现是
   * 「insert 撞主键 → catch 里再 UPDATE」，两次往返，且真正生效的那次
   * 排在其它异步操作后面。
   */
  static async set(key: string, value: string): Promise<void> {
    if (Settings.mem === undefined) {
      Settings.mem = new Map<string, string>();
    }
    Settings.mem.set(key, value);
    const p: Promise<void> = Settings.persist(key, value);
    Settings.pending = Settings.pending.then((): Promise<void> => p);
    await p;
  }

  private static async persist(key: string, value: string): Promise<void> {
    const v: relationalStore.ValuesBucket = { 'key': key, 'value': value };
    try {
      await Db.get().insert('settings', v, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
    } catch (e) {
      hilog.error(DOMAIN, TAG, '写设置失败 %{public}s: %{public}s', key, (e as Error).message);
    }
  }

  /** 缓存未命中时回源，并顺手回填 */
  private static async readBack(key: string): Promise<string | undefined> {
    try {
      const rows: Row[] = await Db.get().query('SELECT value FROM settings WHERE key = ?', [key]);
      if (rows.length === 0) {
        return undefined;
      }
      const v = rows[0].get('value');
      if (v === undefined) {
        return undefined;
      }
      const s: string = String(v);
      if (Settings.mem === undefined) {
        Settings.mem = new Map<string, string>();
      }
      Settings.mem.set(key, s);
      return s;
    } catch (e) {
      return undefined;
    }
  }
}
