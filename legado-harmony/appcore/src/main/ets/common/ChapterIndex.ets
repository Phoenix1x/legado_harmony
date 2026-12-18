/**
 * 目录的「可读序列」视图（纯函数）。
 *
 * ## 为什么需要它
 *
 * 书源目录里常混着没有正文的条目：卷名（「第一卷 风起」）、空标题行。
 * 它们在数据库里就是普通的 `chapter` 行，阅读页如果按 ±1 跨章，一定会
 * 撞上去：请求一个空/无效 URL，正文抓取失败，用户看到「打不开这一章」。
 *
 * 两种改法：
 * - 在阅读页每个跨章点判一次卷名（`curIndex + dir` 再找下一个可读）；
 *   窗口槽位、页脚、朗读、预取全都要改，容易漏。
 * - **把不可读条目从阅读页的章节目录里剔掉**，阅读页仍然只面对「可读序列」，
 *   所有 ±1 逻辑（恒长双槽、页脚、朗读自动翻章、预取）保持不变。
 *
 * 这里选第二种。DB 行号与可读下标的换算集中在这个类的两个映射里，
 * 页面只拿可读序列；进度、路由、目录跳章仍用 DB 行号，边界处换算一次。
 *
 * ## 安全阀
 *
 * 只有「全量目录里至少有一章能解析出章号」时才启用卷名过滤。
 * 有些书（特殊排版、漫画）整本目录都不带「第N章」，若照样按标题判卷名，
 * 可能把整本书标成不可读——那比不判更糟。过滤后一页不剩时也回退全量。
 */

import { Chapter } from '../data/Models';
import { ChapterNo } from './ChapterNo';

export class ChapterIndex {
  /** 全量目录（数据库顺序） */
  all: Chapter[] = [];
  /** 可读章节（阅读页只认这个序列） */
  readable: Chapter[] = [];

  /** DB 行号 → 可读下标；没有映射 = 该章是卷名 */
  private dbToRead: Map<number, number> = new Map<number, number>();
  /** 可读下标 → DB 行号 */
  private readToDb: Map<number, number> = new Map<number, number>();

  /**
   * 从全量目录构建可读视图。
   *
   * @param all `BookService.loadChapters()` 的结果（按 idx 升序）
   */
  static build(all: Chapter[]): ChapterIndex {
    const ci: ChapterIndex = new ChapterIndex();
    ci.all = all === undefined || all === null ? [] : all;

    // 安全阀：全书一章带号的都没有 → 不做卷名过滤
    let numbered: number = 0;
    for (let i = 0; i < ci.all.length; i++) {
      if (ChapterNo.parse(ci.all[i].name) > 0) {
        numbered++;
      }
    }
    const filterVolume: boolean = numbered > 0;

    const readable: Chapter[] = [];
    for (let i = 0; i < ci.all.length; i++) {
      const c: Chapter = ci.all[i];
      const volume: boolean = filterVolume && ChapterNo.isVolume(c.name);
      if (volume) {
        continue;
      }
      ci.dbToRead.set(c.index, readable.length);
      ci.readToDb.set(readable.length, c.index);
      readable.push(c);
    }

    if (readable.length === 0) {
      // 全被过滤（极端目录）→ 回退全量，至少保证能读
      for (let i = 0; i < ci.all.length; i++) {
        ci.dbToRead.set(ci.all[i].index, i);
        ci.readToDb.set(i, ci.all[i].index);
      }
      ci.readable = ci.all.slice();
      return ci;
    }
    ci.readable = readable;
    return ci;
  }

  /** DB 行号 → 可读下标。-1 = 该章是卷名/不可读，或不在目录里 */
  readableOf(dbIdx: number): number {
    const v: number | undefined = this.dbToRead.get(dbIdx);
    return v === undefined ? -1 : v;
  }

  /** 可读下标 → DB 行号。-1 = 越界 */
  dbOf(readableIdx: number): number {
    const v: number | undefined = this.readToDb.get(readableIdx);
    return v === undefined ? -1 : v;
  }

  /**
   * 从某个 DB 行号开始（含）往后找第一个可读章。
   *
   * 用在「历史进度恰好落在卷名上」：直接落到后面第一个能读的章，
   * 而不是让用户点开一个必然失败的页面。
   *
   * @returns 可读下标；-1 = 后面没有可读章了
   */
  firstReadableAtOrAfter(dbIdx: number): number {
    const start: number = dbIdx < 0 ? 0 : dbIdx;
    for (let i = 0; i < this.all.length; i++) {
      if (this.all[i].index < start) {
        continue;
      }
      const r: number = this.readableOf(this.all[i].index);
      if (r >= 0) {
        return r;
      }
    }
    return -1;
  }
}
