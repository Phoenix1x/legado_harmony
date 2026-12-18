/**
 * 阅读页的「抓取」动作：重抓本章 / 后台预取 / 手动缓存。
 *
 * ## 为什么独立成文件
 *
 * 这三件事都是**网络动作**，不是导航逻辑（导航在 `reader/ReaderNavigator.ets`）。
 * 但它们都要读写页面状态（加载提示、错误提示、正文、页码），
 * 所以沿用本项目的做法：**普通类 + 回调钩子**（`NavHooks`），页面只留接线。
 *
 * ## 共用同一个预取器
 *
 * `Prefetcher` 实例由导航器创建并传进来——**必须共用**：
 * 「重抓本章」「手动缓存」都要先 `prefetcher.cancel()` 把后台预取停掉，
 * 否则两个循环同时抢单 Worker 的引擎队列（单 Worker，插队就是慢）。
 *
 * ## 与自动预取的分工
 *
 * - `scheduleAutoPrefetch`：阅读时自动跑，预取后 N 章（策略在 `reader/Prefetch.ets`）。
 * - `runCache`：用户在弹窗里手动指定章数，从下一章开始抓。
 *
 * 两者共用 `content_cache`，所以交替跑也不会重复抓——`fetchContent` 命中缓存直接返回。
 */

import { hilog } from '@kit.PerformanceAnalysisKit';
import { BookSource, Chapter } from '../data/Models';
import { BookService } from '../service/BookService';
import { ContentCache } from '../service/ContentCache';
import { NavHooks } from './NavHooks';
import { Prefetcher } from './Prefetch';
import { ReaderTypographer } from './ReaderTypographer';
import {
  AUTO_PREFETCH_N, AUTO_PREFETCH_BACK, AUTO_PREFETCH_DELAY_MS, CACHE_MAX, DOMAIN, TAG
} from './ReaderConst';
import { inBackgroundSignal } from '../common/Signals';

export class ReaderFetch {
  private h: NavHooks = new NavHooks();
  private typo: ReaderTypographer = new ReaderTypographer();
  /** 与导航器共用的预取器 */
  private prefetcher: Prefetcher = new Prefetcher();
  /** 重抓本章后要把邻居重新备一遍 */
  private onNeighbors: () => void = (): void => {};

  setup(h: NavHooks, typo: ReaderTypographer, prefetcher: Prefetcher, onNeighbors: () => void): void {
    this.h = h;
    this.typo = typo;
    this.prefetcher = prefetcher;
    this.onNeighbors = onNeighbors;
  }

  /** 强制重抓本章（跳过缓存） */
  async refreshChapter(): Promise<void> {
    const src: BookSource | undefined = this.h.source();
    const chapters: Chapter[] = this.h.chapters();
    if (src === undefined || chapters.length === 0) {
      return;
    }
    this.h.closeSheet();
    this.h.setLoading(true);
    this.h.setLoadingText('刷新本章…');
    this.h.setErrMsg('');
    // 重抓期间别让后台预取插队（单 Worker，插队就是慢）
    this.prefetcher.cancel();
    const offset: number = this.typo.offsetOf(this.h.pageIndex());
    const idx: number = this.h.curIndex();
    try {
      const text: string = await BookService.fetchContent(src, chapters[idx].url, this.h.bookId(), true);
      this.h.setContent(text);
      this.typo.titleH = this.typo.titleHeightFor(this.h.titleOf(idx));
      this.h.setPages(this.typo.paginate(text));
      this.h.setPageIndex(this.typo.pageIndexOf(offset));
      this.h.setNotice('本章已刷新');
      this.onNeighbors();
    } catch (e) {
      this.h.setErrMsg('刷新失败: ' + (e as Error).message);
    }
    this.h.setLoading(false);
  }

  /**
   * 后台预取后 N 章（阅读时自动跑）。
   *
   * 策略（延迟 1.2 秒、令牌作废、忙时让路、失败不中断）都在
   * `reader/Prefetch.ets`（纯策略，好单独验证），这里只负责喂页面状态。
   */
  async scheduleAutoPrefetch(): Promise<void> {
    // 一进来就作废上一轮预取：否则它会拿着旧 `chapters` 数组继续抓，
    // 既浪费流量，还可能把已经换掉的书源正文写进新书的缓存键里。
    this.prefetcher.cancel();
    // **App 在后台就不预取。**
    //
    // 官方《长时任务约束与限制》：「若运行长时任务的进程后台负载持续高于
    // 所申请类型的典型负载，系统会对应用进行管控，即应用退至后台会被挂起或终止。」
    // 我们申请的是 AUDIO_PLAYBACK（音频播放），预取干的是下载 + 解析
    // （抓章节正文、跑 JSVM 规则引擎），业务类型对不上、负载也高得多。
    // 后台朗读时再叠预取，长时任务会被系统收走——真机实测「后台读一会就停」。
    //
    // 前台进阅读页时本来就会预取一次（`loadChapter` 里调），所以切回前台
    // 最多晚一点才开始预取，不影响体验。
    if (inBackgroundSignal.get()) {
      hilog.info(DOMAIN, TAG, 'App 在后台，跳过自动预取');
      return;
    }
    const src: BookSource | undefined = this.h.source();
    const chapters: Chapter[] = this.h.chapters();
    if (src === undefined || chapters.length === 0) {
      return;
    }
    const ok: number = await this.prefetcher.run(src, chapters, this.h.curIndex(), this.h.bookId(),
      AUTO_PREFETCH_N, AUTO_PREFETCH_BACK, AUTO_PREFETCH_DELAY_MS);
    if (ok > 0) {
      hilog.info(DOMAIN, TAG, '自动预取完成 %{public}d 章', ok);
    }
  }

  /**
   * 把输入框里的章数收敛到 [1, CACHE_MAX]；非法输入回落到默认 5。
   */
  static cacheCount(input: string): number {
    const digits: string = input.replace(/[^0-9]/g, '');
    if (digits.length === 0) {
      return AUTO_PREFETCH_N;
    }
    const n: number = Number(digits);
    if (isNaN(n) || n <= 0) {
      return AUTO_PREFETCH_N;
    }
    return Math.min(CACHE_MAX, Math.floor(n));
  }

  /**
   * 手动缓存：从下一章开始，抓 n 章正文进缓存。
   */
  async runCache(count: number): Promise<void> {
    const src: BookSource | undefined = this.h.source();
    const chapters: Chapter[] = this.h.chapters();
    if (src === undefined || chapters.length === 0) {
      return;
    }
    // 停掉后台自动预取，避免两个循环同时抢 Worker
    this.prefetcher.cancel();
    const start: number = this.h.curIndex() + 1;
    const end: number = Math.min(chapters.length - 1, this.h.curIndex() + count);
    if (start > end) {
      this.h.setNotice('已经是最后一章');
      return;
    }
    const total: number = end - start + 1;
    this.h.setLoading(true);
    this.h.setLoadingText('缓存 ' + total + ' 章…');
    let ok: number = 0;
    for (let i = start; i <= end; i++) {
      this.h.setLoadingText('缓存第 ' + (i + 1) + ' 章…（' + (i - start + 1) + '/' + total + '）');
      try {
        await BookService.fetchContent(src, chapters[i].url, this.h.bookId(), false);
        ok++;
      } catch (e) {
        hilog.warn(DOMAIN, TAG, '缓存第 %{public}d 章失败: %{public}s', i, (e as Error).message);
      }
    }
    this.h.setLoading(false);
    const stats: string = await ContentCache.stats();
    this.h.setNotice('已缓存 ' + ok + '/' + total + ' 章 · 缓存共 ' + stats);
  }
}
