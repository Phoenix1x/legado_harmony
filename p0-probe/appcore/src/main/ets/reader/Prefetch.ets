/**
 * 正文预取与手动缓存（纯策略）。
 *
 * ## 为什么要延迟 + 令牌
 *
 * - **延迟 1.2 秒**：刚翻到新章要立刻排版渲染，此时抢 Worker 会让首屏慢一拍。
 * - **令牌**：预取循环里每一章都重新检查令牌。用户手动换章/换源/开始缓存时
 *   令牌 +1，旧循环立刻退出——不然它会拿着旧章节表继续抓，
 *   既浪费流量，还可能把已经换掉的书源正文写进新书的缓存键里。
 *
 * ## 为什么可以随时放弃
 *
 * 预取只是把正文写进 `content_cache`，中途停下没有任何一致性问题：
 * 抓到哪章算哪章，下次翻到没缓存的章再抓一次而已。
 */

import { BookSource, Chapter } from '../data/Models';

/** 一轮预取要抓的区间 */
export class PrefetchPlan {
  /** 往后抓：从 curIndex+1 到 fwdTo */
  fwdFrom: number = 0;
  fwdTo: number = -1;
  /** 往前抓：从 backFrom 到 curIndex-1 */
  backFrom: number = 0;
  backTo: number = -1;

  /** 没有任何区间可抓 */
  get empty(): boolean {
    return this.fwdFrom > this.fwdTo && this.backTo < this.backFrom;
  }
}

export class Prefetcher {
  /** 任务令牌。+1 即作废当前任务 */
  private token: number = 0;
  /** 已抓过的章节 URL，避免重复抓 */
  private done: Set<string> = new Set<string>();

  /** 注入的抓取函数（页面提供，指向 BookService.fetchContent） */
  private fetch: (src: BookSource, url: string) => Promise<void> =
    async (_src: BookSource, _url: string): Promise<void> => {};
  /** 页面是否正忙（忙就让路） */
  private busy: () => boolean = (): boolean => false;
  /** 打日志用的钩子 */
  private log: (msg: string) => void = (): void => {};

  /**
   * 绑定外部能力。
   *
   * 页面在启动时调一次即可。
   */
  setup(fetch: (src: BookSource, url: string) => Promise<void>, busy: () => boolean,
    log: (msg: string) => void): void {
    this.fetch = fetch;
    this.busy = busy;
    this.log = log;
  }

  /** 这个 URL 是否已经抓过 */
  has(url: string): boolean {
    return this.done.has(url);
  }

  /** 作废当前预取任务，并让下一轮从头开始 */
  invalidate(): void {
    this.token++;
    this.done.clear();
  }

  /** 只作废任务，保留「已抓过」的记录 */
  cancel(): void {
    this.token++;
  }

  /**
   * 算出一轮预取的区间。
   *
   * 双向预取：先抓后面 n 章（更常翻），再抓前面 back 章。
   * 只抓后面时「往回滑」要等网络，正文要白一下才出来——这是切章闪屏的主因之一。
   */
  static plan(curIndex: number, total: number, n: number, back: number): PrefetchPlan {
    const p: PrefetchPlan = new PrefetchPlan();
    p.fwdFrom = curIndex + 1;
    p.fwdTo = Math.min(total - 1, curIndex + n);
    p.backFrom = Math.max(0, curIndex - back);
    p.backTo = curIndex - 1;
    return p;
  }

  /**
   * 手动缓存的区间：从下一章开始抓 n 章。
   *
   * @return [start, end]；start > end 表示没有可抓的章
   */
  static cacheRange(curIndex: number, total: number, n: number): number[] {
    const start: number = curIndex + 1;
    const end: number = Math.min(total - 1, curIndex + n);
    return [start, end];
  }

  /**
   * 跑一轮预取。
   *
   * @param delayMs 开跑前等多久（让当前页先渲染完）
   * @return 成功抓到的章数
   */
  async run(src: BookSource, chapters: Chapter[], curIndex: number, bookId: number,
    n: number, back: number, delayMs: number): Promise<number> {
    this.token++;
    const token: number = this.token;
    if (chapters.length === 0) {
      return 0;
    }
    const p: PrefetchPlan = Prefetcher.plan(curIndex, chapters.length, n, back);
    if (p.empty) {
      return 0;
    }
    await Prefetcher.delay(delayMs);
    if (token !== this.token) {
      return 0;
    }
    let ok: number = 0;

    // 先往后，顺序抓
    for (let i = p.fwdFrom; i <= p.fwdTo; i++) {
      if (token !== this.token) {
        this.log('预取被新一轮任务取代，已抓 ' + ok + ' 章');
        return ok;
      }
      // 用户已经在翻章/等了，让路
      if (this.busy()) {
        return ok;
      }
      const url: string = chapters[i].url;
      if (this.done.has(url)) {
        continue;
      }
      try {
        await this.fetch(src, url);
        this.done.add(url);
        ok++;
      } catch (e) {
        // 单章失败不影响后面：可能只是这一章站点挂了
        this.log('预取第 ' + (i + 1) + ' 章失败: ' + (e as Error).message);
      }
    }

    // 再往前，倒序（离当前章最近的先抓，往回滑一下就命中）
    for (let i = p.backTo; i >= p.backFrom; i--) {
      if (token !== this.token) {
        return ok;
      }
      if (this.busy()) {
        return ok;
      }
      const url: string = chapters[i].url;
      if (this.done.has(url)) {
        continue;
      }
      try {
        await this.fetch(src, url);
        this.done.add(url);
        ok++;
      } catch (e) {
        this.log('预取第 ' + (i + 1) + ' 章失败: ' + (e as Error).message);
      }
    }
    return ok;
  }

  /** 让出主线程一小会儿 */
  static delay(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(resolve, ms);
    });
  }
}
