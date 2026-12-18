/**
 * 书源体检。
 *
 * 对齐 legado 的「校验书源」思路（`CheckSource.kt` / `CheckSourceService.kt`）：
 * 用固定关键词跑一次搜索，把「能搜到 / 搜到 0 条 / 根本连不上」分开，
 * 让用户能批量清理失效源。
 *
 * 和基线的差异：基线可以开线程池并发跑完整链路（搜索→发现→详情→目录→正文），
 * 我们受 JSVM 单 Worker 限制，只能做**搜索**这一级体检（正好可以复用
 * `MultiSearch` 的异步预取 + 串行解析，几百个源几秒到几十秒出结果）。
 * 详情/目录/正文的校验要逐个走同步引擎，成本高，暂不做。
 *
 * ## 兜底策略（性能关键）
 *
 * 体检用 `FALLBACK_RULE_ONLY`：只有「规则自己发请求」的源才做同步兜底。
 * 抓取失败的源不再兜底——同样的网络再试一次基本还是失败，而每次要独占
 * 引擎队列 15 秒；458 个源里若有几十个失效源，全兜底就是十几分钟的假死。
 */

import { BookSource, SearchItem } from '../data/Models';
import {
  MultiSearch, MultiProgress, RunOptions, SearchBatch, SourceOutcome,
  FALLBACK_RULE_ONLY
} from './MultiSearch';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0F0F;
const TAG: string = 'SourceCheck';

/** 体检关键词：与基线默认值一致（「我的」在绝大多数中文站都能搜出东西） */
export const CHECK_KEYWORD: string = '我的';

/** 并发抓取路数 */
const CONCURRENCY: number = 8;

export class CheckResult {
  total: number = 0;
  done: number = 0;
  /** 搜到 ≥1 条的源 */
  good: number = 0;
  /** 能连上但 0 条 */
  zero: number = 0;
  /** 抓不到/解析失败 */
  bad: number = 0;

  text(): string {
    return '体检中 ' + this.done + '/' + this.total
      + ' · 可用 ' + this.good + ' · 0 条 ' + this.zero + ' · 失败 ' + this.bad;
  }
}

export class SourceCheck {
  /**
   * 跑一轮体检。返回每个源的结果（按输入顺序未必对齐，用 `outcome.index` 定位）。
   */
  static async run(sources: BookSource[],
                   onProgress: (r: CheckResult) => void,
                   onOutcome: (o: SourceOutcome) => void): Promise<SourceOutcome[]> {
    const result: CheckResult = new CheckResult();
    result.total = sources.length;
    onProgress(result);

    const outcomes: SourceOutcome[] = [];
    const opts = new RunOptions();
    opts.concurrency = CONCURRENCY;
    opts.fallbackPolicy = FALLBACK_RULE_ONLY;
    opts.maxFallback = 0;
    opts.progressIntervalMs = 120;
    opts.onStart = (total: number): void => {
      result.total = total;
      onProgress(result);
    };
    opts.onProgress = (p: MultiProgress): void => {
      result.done = p.done;
      onProgress(result);
    };
    opts.onBatch = (b: SearchBatch): void => {
      const o: SourceOutcome = b.outcome;
      outcomes.push(o);
      if (o.count > 0) {
        result.good++;
      } else if (o.reachable) {
        result.zero++;
      } else {
        result.bad++;
      }
      onProgress(result);
      onOutcome(o);
    };

    const hits: SearchItem[] = await MultiSearch.run(sources, CHECK_KEYWORD, opts);
    hilog.info(DOMAIN, TAG, '体检完成：可用 %{public}d / 0条 %{public}d / 失败 %{public}d（结果 %{public}d 条）',
      result.good, result.zero, result.bad, hits.length);
    return outcomes;
  }

  static cancel(): void {
    MultiSearch.cancel();
  }

  /** 垃圾源：连不上，或能连上但一条都搜不到 */
  static isGarbage(o: SourceOutcome): boolean {
    return !o.reachable || o.count === 0;
  }
}
