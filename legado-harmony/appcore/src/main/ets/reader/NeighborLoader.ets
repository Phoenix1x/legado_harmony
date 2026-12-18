/**
 * 邻章准备（阅读页窗口的头/尾槽内容）。
 *
 * ## 为什么独立成类
 *
 * 这段逻辑要从 `ReaderNavigator` 里拿四样东西：抓取能力（`BookService`）、
 * 排版器、窗口令牌（换章后旧任务作废）、以及「用户正停在哪个槽位」。
 * 它本身不碰页面状态，只往槽位写字符串，所以可以独立出来——
 * 导航器只管「什么时候切章」，这里管「邻章抓不抓得到」。
 *
 * ## 失败不是小事
 *
 * 原来抓邻章失败只打一行日志。如果用户正好往那个方向滑，窗口里就是
 * 「正在加载下一章…」提示页，而内容永远不会到——用户卡在一个永远加载的
 * 占位页上（公告/感言类章节的实测表现）。
 *
 * 所以这里按方向记住失败：`isBroken(dir)` / `msgOf(dir)`。
 * 导航器在用户滑到槽位时据此直接进错误页（「跳到下一章」）。
 */

import { hilog } from '@kit.PerformanceAnalysisKit';
import { BookSource, Chapter } from '../data/Models';
import { BookService } from '../service/BookService';
import { ReaderTypographer } from './ReaderTypographer';
import { NavHooks } from './NavHooks';
import { ReaderTrace } from './ReaderTrace';
import { DOMAIN, TAG } from './ReaderConst';

export class NeighborLoader {
  private h: NavHooks = new NavHooks();
  private typo: ReaderTypographer = new ReaderTypographer();
  /** 邻章任务的令牌：换章/重排后旧任务作废 */
  private token: () => number = (): number => 0;
  /** 用户当前停在哪个槽位（0 = 正文页，±1 = 头/尾槽） */
  private waiting: () => number = (): number => 0;
  /** 邻章到货、用户正在等 → 让导航器补切 */
  private onPrepared: () => Promise<void> = async (): Promise<void> => {};
  /** 邻章抓不到、用户正在等 → 让导航器进错误页 */
  private onBroken: (idx: number, msg: string) => void = (_i: number, _m: string): void => {};

  /** 本次准备里两个方向的失败标记 */
  private nextBroken: boolean = false;
  private prevBroken: boolean = false;
  private nextMsg: string = '';
  private prevMsg: string = '';

  setup(h: NavHooks, typo: ReaderTypographer,
    token: () => number, waiting: () => number,
    onPrepared: () => Promise<void>,
    onBroken: (idx: number, msg: string) => void): void {
    this.h = h;
    this.typo = typo;
    this.token = token;
    this.waiting = waiting;
    this.onPrepared = onPrepared;
    this.onBroken = onBroken;
  }

  /** 该方向的邻章是不是抓失败过 */
  isBroken(dir: number): boolean {
    return dir > 0 ? this.nextBroken : this.prevBroken;
  }

  /** 失败文案（空串 = 没失败） */
  msgOf(dir: number): string {
    return dir > 0 ? this.nextMsg : this.prevMsg;
  }

  /**
   * 准备前后两个槽位（后台跑，不阻塞当前页）。
   *
   * 只抓邻章正文（走缓存）+ 分页，取**首/末一页**字符串，
   * 不保留整章分页结果。令牌防止换章/重排后旧任务回写。
   */
  async prepare(): Promise<void> {
    // 先清失败标记：本次准备还没开始，别把上一轮的失败带到这一轮
    // （重排瞬间 bodyW 为 0 会提前 return，标记若留在旧值会误报错误页）
    this.nextBroken = false;
    this.nextMsg = '';
    this.prevBroken = false;
    this.prevMsg = '';
    const token: number = this.token();
    const src: BookSource | undefined = this.h.source();
    const chapters: Chapter[] = this.h.chapters();
    if (src === undefined || chapters.length === 0 || this.typo.bodyW <= 0) {
      return;
    }
    const prevIdx: number = this.h.curIndex() - 1;
    const nextIdx: number = this.h.curIndex() + 1;

    // 先下一章，再上一章。
    //
    // 用户的主方向是往后，往后滑到尾槽就该有内容；先抓上一章会让尾槽多等一个
    // 网络往返（冷启动时 1~3 秒）。而且**每个槽位抓到就写**，
    // 不用等另一个抓完。
    //
    // 两个方向分开 try：一个失败不能连累另一个（上一章/下一章各有出口）。
    try {
      if (nextIdx < chapters.length) {
        await this.loadNext(token, src, chapters, nextIdx);
      }
    } catch (e) {
      this.nextBroken = true;
      this.nextMsg = '正文加载失败: ' + (e as Error).message;
      hilog.warn(DOMAIN, TAG, '下一章准备失败: %{public}s', (e as Error).message);
      // 用户已经滑到尾槽在等 → 直接进错误页，别让他对着「正在加载」干等
      if (this.waiting() === 1) {
        this.onBroken(nextIdx, this.nextMsg);
        return;
      }
    }
    try {
      if (prevIdx >= 0) {
        await this.loadPrev(token, src, chapters, prevIdx);
      }
    } catch (e) {
      this.prevBroken = true;
      this.prevMsg = '正文加载失败: ' + (e as Error).message;
      hilog.warn(DOMAIN, TAG, '上一章准备失败: %{public}s', (e as Error).message);
      if (this.waiting() === -1) {
        this.onBroken(prevIdx, this.prevMsg);
      }
    }
  }

  private async loadNext(token: number, src: BookSource,
    chapters: Chapter[], nextIdx: number): Promise<void> {
    const text: string = await BookService.fetchContent(
      src, chapters[nextIdx].url, this.h.bookId(), false);
    if (token !== this.token()) {
      return;
    }
    const th: number = this.typo.titleHeightFor(chapters[nextIdx].name);
    const p = this.typo.paginateOnce(text, th);
    const next: string = p.pages.length > 0 ? p.pages[0] : '';
    if (token !== this.token()) {
      return;
    }
    if (next.length === 0) {
      // 抓到了但正文为空（站点返回占位页/空容器）——和抓取失败一样不可读
      this.nextBroken = true;
      this.nextMsg = '本章正文为空';
      if (this.waiting() === 1) {
        this.onBroken(nextIdx, this.nextMsg);
      }
      return;
    }
    this.h.setTailSlot(next);
    this.h.setNextTitle(chapters[nextIdx].name);
    ReaderTrace.mark('尾槽就位 真 （第 ' + (nextIdx + 1) + ' 章首页）标题=' + chapters[nextIdx].name);
    await this.onPrepared();
  }

  private async loadPrev(token: number, src: BookSource,
    chapters: Chapter[], prevIdx: number): Promise<void> {
    const text: string = await BookService.fetchContent(
      src, chapters[prevIdx].url, this.h.bookId(), false);
    if (token !== this.token()) {
      return;
    }
    const th: number = this.typo.titleHeightFor(chapters[prevIdx].name);
    const p = this.typo.paginateOnce(text, th);
    const prev: string = p.pages.length > 0 ? p.pages[p.pages.length - 1] : '';
    if (token !== this.token()) {
      return;
    }
    if (prev.length === 0) {
      this.prevBroken = true;
      this.prevMsg = '本章正文为空';
      if (this.waiting() === -1) {
        this.onBroken(prevIdx, this.prevMsg);
      }
      return;
    }
    this.h.setHeadSlot(prev);
    ReaderTrace.mark('头槽就位 真 （第 ' + (prevIdx + 1) + ' 章末页）');
    await this.onPrepared();
  }
}
