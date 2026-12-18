/**
 * 多书源并发搜索 + 书源体检。
 *
 * ## 为什么能「并发」，又不能真的多线程
 *
 * 规则引擎（JSVM）是进程级全局，**只能有一个 Worker**（AGENTS §1.1），
 * 所以「跑书源规则」永远串行。但一次搜索里真正慢的是**网络**：
 * 一个源 1~3 秒，几百个源要十几分钟。
 *
 * 于是把一次搜索拆成两段，并让它们**流水线重叠**：
 *
 * ```
 *   ① 并发抓：N 个 worker 各自「取一个源 → 抓搜索页 → 交给引擎解析 → 出结果」
 *   ② 解析：仍是同一个 Worker，请求在 JsEngine 里串行排队（10~50ms/源）
 * ```
 *
 * 关键点：**不是先抓完 30 个再统一解析**。每个源抓完就立刻解析、立刻回调 UI，
 * 所以第一个结果通常 1~2 秒就能上屏（实测 30 个源、关键词「斗破苍穹」4.4 秒全部完成）。
 *
 * ## 2026-11 性能改造：为什么回调从「全量快照」改成「增量批次」
 *
 * 旧实现每个源完成都 `onPartial(hits.slice())` 把**全部命中**拷一遍推给页面，
 * 页面再 `rebuildRows(全量)` 重建合并表。n 个源就是 n 次 O(命中数) 的拷贝 +
 * n 次全量重建：458 个源、每源 20 条时，光合并就上千万次操作，
 * 页面表现为「搜着搜着越来越卡、最后几秒完全不动」。
 *
 * 现在每个源只推**本源新增的那几条**（`SearchBatch`），页面增量并入，
 * 单次成本 O(本源条数)；进度文字按 100ms 节流，不再每源重排一次布局。
 *
 * ## 哪些源不能走预取
 *
 * - `searchUrl` 构造失败（空串）
 * - 抓取失败（超时/非 200）
 * - `ruleSearch` 里自己又发请求（`java.ajax` / `@js:`）且解析出 0 条
 *
 * 这几类回退到**同步单源搜索**（`BookService.search`）。但同步搜索会占住
 * 唯一的引擎队列（最长 15 秒/源），所以：
 * - 换源/体检传 `allowFallback = false`（它们只要同名书，多源并发已足够）；
 * - 搜索页限制 `maxFallback`（默认 8），避免最坏情况「100 个源 × 15 秒」。
 */

import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BookSource, SearchItem } from '../data/Models';
import { BookService } from './BookService';
import { JsEngine } from '../engine/JsEngine';
import { buildHeaders, decodeBytes } from '../engine/HttpFetch';

const DOMAIN: number = 0x0F0F;
const TAG: string = 'MultiSearch';

/** 单个搜索页的抓取超时（异步，不阻塞 UI） */
const FETCH_TIMEOUT: number = 12000;
/** 单页 HTML 上限，防止某个源返回巨大页面把内存打爆 */
const MAX_HTML: number = 5 * 1024 * 1024;

interface PreparePayload {
  urls: string[];
  headers: string[];
}

interface ItemsPayload {
  items: SearchItem[];
}

/** 进度快照，UI 直接读它渲染一行文字 */
export class MultiProgress {
  total: number = 0;
  done: number = 0;
  /** 抓取失败（连不上） */
  failed: number = 0;
  /** 抓到了但一条没搜出来 */
  empty: number = 0;
  found: number = 0;
  phase: string = '准备中…';

  text(): string {
    let t: string = this.phase + ' ' + this.done + '/' + this.total
      + ' · 命中 ' + this.found + ' 条';
    if (this.failed > 0) {
      t += ' · 失败 ' + this.failed;
    }
    if (this.empty > 0) {
      t += ' · 空 ' + this.empty;
    }
    return t;
  }
}

/** 单个源的体检结果（书源管理页用） */
export class SourceOutcome {
  /** 在本次 sources 数组里的下标。书源页靠它做「只刷这一行」 */
  index: number = -1;
  sourceUrl: string = '';
  sourceName: string = '';
  count: number = 0;
  ms: number = 0;
  /** 抓取或解析是否成功（成功但 0 条也算 true） */
  reachable: boolean = false;
  message: string = '';
}

/**
 * 一个源跑完的增量结果。
 *
 * `items` **只含本次源新增的命中**（已经补好默认值、sourceName/sourceUrl），
 * 页面可以直接 append，不需要再对全量做一次合并。
 */
export class SearchBatch {
  index: number = -1;
  sourceUrl: string = '';
  sourceName: string = '';
  items: SearchItem[] = [];
  outcome: SourceOutcome = new SourceOutcome();
  /** 到这一刻为止的累计命中条数（UI 显示用，不用于渲染） */
  totalFound: number = 0;
}

/**
 * 兜底策略。
 *
 * 同步兜底是一次**独占引擎队列**的同步搜索（最长 15 秒），
 * 用不对就会让换源/解析全部排队。所以按场景分开：
 *
 * - `FALLBACK_NEVER`：换源专用。多源并发已经能出同名书，兜底只会拖慢切换。
 * - `FALLBACK_RULE_ONLY`：**页面默认**（搜索页 / 体检都用它）。只对「规则自己发请求」
 *   的源兜底——这类源预取 HTML 解析不出东西是正常的，不兜底会被误判成垃圾源；
 *   抓取失败的源不兜底：同样的网络再试一次基本还是失败，白占 15 秒。
 * - `FALLBACK_ALWAYS`：连抓取失败也再同步试一次（同步 HTTP 能跟随 301，
 *   异步偶尔被反爬挡）。留给探针/手工排查这类「宁可慢也要全」的场景；
 *   页面不要用——实测 300 个失效源里只要有 8 个走兜底，搜索尾部就多出十几秒。
 */
export const FALLBACK_NEVER: number = 0;
export const FALLBACK_RULE_ONLY: number = 1;
export const FALLBACK_ALWAYS: number = 2;

/**
 * 一次多源搜索的参数。
 *
 * ArkTS 里函数成员必须有初始值，所以这里全部给空实现——调用方只覆盖关心的项。
 */
export class RunOptions {
  /** 并发抓取路数 */
  concurrency: number = 8;
  /** 兜底策略，见 FALLBACK_* */
  fallbackPolicy: number = FALLBACK_ALWAYS;
  /** 最多对多少个源做同步兜底。0 = 不限（只建议给 FALLBACK_RULE_ONLY 用） */
  maxFallback: number = 8;
  /** 进度回调最小间隔（ms）。0 = 不节流 */
  progressIntervalMs: number = 100;
  onProgress: (p: MultiProgress) => void = (p: MultiProgress): void => {};
  /** 每个源完成时回调一次：本源新增命中 + 体检结果 */
  onBatch: (b: SearchBatch) => void = (b: SearchBatch): void => {};
  /** 开跑前回调一次（构造 URL 的阶段），用于显示「准备中」 */
  onStart: (total: number) => void = (total: number): void => {};
}

export class MultiSearch {
  /** 全局取消标志：一次只可能有一轮多源搜索（引擎本身也只能单 Worker） */
  private static cancelled: boolean = false;
  private static running: boolean = false;
  /** 轮次号。防止上一轮的收尾把新一轮的 cancel/running 状态抹掉 */
  private static runSeq: number = 0;

  static cancel(): void {
    MultiSearch.cancelled = true;
  }

  /**
   * 本轮是不是该停了。
   *
   * 两种都要停：
   * 1. 用户点了「停止」/ 换源要插队（`cancelled`）；
   * 2. **已经有更新的一轮接管了 MultiSearch**（`runSeq` 变了）。
   *
   * 第 2 条是必须的：用户搜到一半返回、马上去书源页体检或换源页重搜时，
   * 新一轮会把 `cancelled` 重置成 false。旧一轮如果只看 `cancelled`，
   * 就会**继续跑完剩下几百个源**——白占网络，还把唯一的引擎队列堵住，
   * 表现是新页面的搜索迟迟不出结果。
   */
  private static stopped(myRun: number): boolean {
    return MultiSearch.cancelled || MultiSearch.runSeq !== myRun;
  }

  static isRunning(): boolean {
    return MultiSearch.running;
  }

  /**
   * 跑一轮多源搜索。
   *
   * @returns 全量命中（按完成顺序）。页面若用增量回调渲染，这个返回值用于
   *          结束时的最终对齐（去重/纠偏），不要求再渲染一遍。
   */
  static async run(sources: BookSource[], key: string, opts: RunOptions): Promise<SearchItem[]> {
    const myRun: number = ++MultiSearch.runSeq;
    MultiSearch.cancelled = false;
    MultiSearch.running = true;

    const p: MultiProgress = new MultiProgress();
    p.total = sources.length;
    p.phase = '准备中…';
    opts.onStart(sources.length);
    opts.onProgress(p);

    try {
      return await MultiSearch.runInner(sources, key, opts, p, myRun);
    } finally {
      // 只有还是「本轮」时才收尾：用户取消后立刻发起新一轮时，
      // 上一轮的 finally 不能把新一轮的 running/cancelled 清掉。
      const wasCancelled: boolean = MultiSearch.cancelled;
      if (MultiSearch.runSeq === myRun) {
        MultiSearch.running = false;
        MultiSearch.cancelled = false;
      }
      // 记一行收尾日志：『完成 12/302』能直接回答「结果为什么少了几个源」
      hilog.info(DOMAIN, TAG, '本轮结束: 完成 %{public}d/%{public}d, 取消=%{public}s',
        p.done, p.total, wasCancelled ? '是' : '否');
      p.phase = '完成';
      opts.onProgress(p);
    }
  }

  private static async runInner(sources: BookSource[], key: string, opts: RunOptions,
                                p: MultiProgress, myRun: number): Promise<SearchItem[]> {
    const engine: JsEngine = JsEngine.get();
    // 书源 JSON 只序列化一次：每个源都要用它做「构造 URL / 解析 / 兜底」，
    // 旧实现是每次需要时现拼，几百个源时字符串拼接本身就不可忽略。
    const srcJsons: string[] = [];
    for (let i = 0; i < sources.length; i++) {
      srcJsons.push(BookService.sourceToJson(sources[i]));
    }

    p.phase = '解析书源…';
    opts.onProgress(p);
    let urls: string[] = [];
    let headers: string[] = [];
    try {
      // 一次往返拿到 URL + header（旧实现是 searchUrls + headers 两条命令）
      const raw: string = await engine.prepare(JSON.stringify(srcJsons), key);
      const payload: PreparePayload = JSON.parse(raw) as PreparePayload;
      urls = payload.urls === undefined ? [] : payload.urls;
      headers = payload.headers === undefined ? [] : payload.headers;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '批量准备失败: %{public}s', (e as Error).message);
    }
    while (urls.length < sources.length) {
      urls.push('');
    }
    while (headers.length < sources.length) {
      headers.push('');
    }
    let headerCount: number = 0;
    for (let i = 0; i < headers.length; i++) {
      if (headers[i].length > 0) {
        headerCount++;
      }
    }
    hilog.info(DOMAIN, TAG, '准备完成: %{public}d 源, header 非空 %{public}d',
      sources.length, headerCount);

    const hits: SearchItem[] = [];
    let next: number = 0;
    let done: number = 0;
    let fallbacks: number = 0;
    let lastProgress: number = 0;
    p.phase = '搜索中…';

    /** 进度节流：每源都赋值 @State 会每源触发一次整页重排 */
    const tick = (force: boolean): void => {
      const now: number = Date.now();
      if (force || opts.progressIntervalMs <= 0
        || now - lastProgress >= opts.progressIntervalMs) {
        lastProgress = now;
        opts.onProgress(p);
      }
    };

    /**
     * 一个并发槽位：不断取下个源 → 抓 → 解析 → 回填结果。
     *
     * 解析虽然要排队（单 Worker），但排队发生在 `await engine.searchHtml`，
     * 此时其它槽位的 fetch 仍在飞 —— 网络和解析自然重叠，而且首个结果立刻可见。
     */
    const lane = async (): Promise<void> => {
      while (true) {
        if (MultiSearch.stopped(myRun)) {
          if (done < sources.length) {
            hilog.info(DOMAIN, TAG, '槽位提前退出: 已完成 %{public}d/%{public}d',
              done, sources.length);
          }
          return;
        }
        const i: number = next;
        next++;
        if (i >= sources.length) {
          return;
        }
        const s: BookSource = sources[i];
        const t0: number = Date.now();
        const o: SourceOutcome = new SourceOutcome();
        o.index = i;
        o.sourceUrl = s.url;
        o.sourceName = s.name;
        let items: SearchItem[] = [];
        let html: string = '';
        if (urls[i].length > 0) {
          html = await MultiSearch.fetchText(urls[i], headers[i]);
        }
        // 取消要**尽可能早**生效：抓完就不再进引擎队列，
        // 否则换源点下去后还要等一堆已经没意义的解析
        if (MultiSearch.stopped(myRun)) {
          return;
        }
        o.reachable = urls[i].length > 0 && html.length > 0;
        if (html.length > 0) {
          try {
            items = await MultiSearch.parseHtml(srcJsons[i], html, key, urls[i]);
          } catch (e) {
            hilog.warn(DOMAIN, TAG, '解析 %{public}s 失败: %{public}s',
              s.name, (e as Error).message);
            o.message = '解析失败';
          }
        } else if (urls[i].length === 0) {
          o.message = 'URL 构造失败';
        } else {
          o.message = '抓取失败';
        }
        if (MultiSearch.stopped(myRun)) {
          return;
        }

        // 预取失败 / 规则自己也发请求 → 同步兜底。
        // 兜底是「引擎队列杀手」：一次同步搜索最长 15 秒，期间所有
        // 排队等引擎的操作（换源抓目录、下一源的解析）全部被拖住。
        // 所以：按策略可关、有上限、取消后不再发起。
        if (items.length === 0 && !MultiSearch.stopped(myRun)
          && MultiSearch.shouldFallback(opts, s, !o.reachable)
          && (opts.maxFallback <= 0 || fallbacks < opts.maxFallback)) {
          fallbacks++;
          // 兜底是同步的、可能几秒：先把「在补抓」显示出来，否则界面看着像卡住
          p.phase = '补抓 ' + s.name;
          tick(true);
          try {
            items = await BookService.search(s, key);
            if (items.length > 0) {
              o.reachable = true;
              o.message = '同步兜底';
            }
          } catch (e) {
            items = [];
          }
          p.phase = '搜索中…';
        }

        for (let k = 0; k < items.length; k++) {
          BookService.normalizeItem(items[k]);
          items[k].sourceName = s.name;
          items[k].sourceUrl = s.url;
          hits.push(items[k]);
        }
        o.count = items.length;
        o.ms = Date.now() - t0;
        if (!o.reachable) {
          p.failed++;
        } else if (items.length === 0) {
          p.empty++;
        }
        done++;
        p.done = done;
        p.found = hits.length;

        const b: SearchBatch = new SearchBatch();
        b.index = i;
        b.sourceUrl = s.url;
        b.sourceName = s.name;
        b.items = items;
        b.outcome = o;
        b.totalFound = hits.length;
        opts.onBatch(b);

        tick(false);
      }
    };

    const lanes: Promise<void>[] = [];
    const laneCount: number = Math.max(1, Math.min(opts.concurrency, sources.length));
    for (let i = 0; i < laneCount; i++) {
      lanes.push(lane());
    }
    await Promise.all(lanes);
    tick(true);
    return hits;
  }

  /** 规则里自建请求（预取好的 HTML 满足不了它）——这类源必须走兜底才可能出结果 */
  private static ruleNeedsFetch(s: BookSource): boolean {
    const r: string = s.ruleSearch;
    return r.indexOf('java.ajax') >= 0 || r.indexOf('@js:') >= 0 || r.indexOf('<js>') >= 0;
  }

  /** 按策略判断这个源要不要走同步兜底 */
  private static shouldFallback(opts: RunOptions, s: BookSource, prefetchFailed: boolean): boolean {
    if (opts.fallbackPolicy === FALLBACK_NEVER) {
      return false;
    }
    if (prefetchFailed) {
      return opts.fallbackPolicy === FALLBACK_ALWAYS;
    }
    return MultiSearch.ruleNeedsFetch(s);
  }

  /**
   * 异步抓一页文本。跟随重定向（异步 request 会跟随，这也是它对 301 站点的价值），
   * 编码用与同步路径完全相同的嗅探规则；书源 header 一并带上。
   */
  private static async fetchText(url: string, headerJson: string): Promise<string> {
    const client: http.HttpRequest = http.createHttp();
    try {
      const resp: http.HttpResponse = await client.request(url, {
        method: http.RequestMethod.GET,
        connectTimeout: FETCH_TIMEOUT,
        readTimeout: FETCH_TIMEOUT,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        header: buildHeaders(headerJson)
      });
      const code: number = typeof resp.responseCode === 'number' ? resp.responseCode : 0;
      if (code !== 200) {
        return '';
      }
      const raw: string | Object | ArrayBuffer = resp.result;
      if (raw instanceof ArrayBuffer) {
        if (raw.byteLength === 0 || raw.byteLength > MAX_HTML) {
          return '';
        }
        return decodeBytes(new Uint8Array(raw));
      }
      if (typeof raw === 'string') {
        return String(raw);
      }
      return '';
    } catch (e) {
      return '';
    } finally {
      client.destroy();
    }
  }

  private static async parseHtml(sourceJson: string, html: string,
                                 key: string, url: string): Promise<SearchItem[]> {
    const raw: string = await JsEngine.get().searchHtml(sourceJson, html, key, url);
    const payload: ItemsPayload = JSON.parse(raw) as ItemsPayload;
    return payload.items === undefined ? [] : payload.items;
  }
}
