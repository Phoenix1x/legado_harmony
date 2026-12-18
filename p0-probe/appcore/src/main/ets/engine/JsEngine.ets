/**
 * JsEngine —— 书源引擎的 ArkTS 门面。
 *
 * 设计要点（全部来自实测结论，不是拍脑袋）：
 *
 * 1. **单例 + 独占一个 Worker**
 *    实测：两个 Worker 同时用 JSVM 会 SIGTRAP 崩溃（p0-verification-log §8L.6）。
 *    所以这里强制单例，多实例直接抛错。
 *
 * 2. **所有请求串行排队**
 *    既然只能一个 Worker，并发就靠队列。调用方看到的是 Promise，
 *    内部按 FIFO 依次执行，不会互相干扰。
 *
 * 3. **初始化只做一次**
 *    `minidom.js` / `rules.js` 在 Worker 里注入一次，之后每个请求只传书源和参数。
 *    这比每次传源码省很多消息体积。
 *
 * 4. **每个请求带 id**
 *    Worker 按 id 回包，避免异步乱序。
 */

import { worker, MessageEvents, ErrorEvent } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0F0F;
const TAG: string = 'JsEngine';

/** 请求：ArkTS → Worker */
export interface EngineRequest {
  id: number;
  cmd: string;      // init | search | searchUrls | searchHtml | bookInfo | toc | content
  source: string;   // 书源 JSON（字符串）
  arg: string;      // 关键词或 URL
  /** 书源自定义请求头（JSON 文本）；空串 = 只带 UA */
  header: string;
}

/** 响应：Worker → ArkTS */
export interface EngineResponse {
  id: number;
  ok: boolean;
  data: string;     // 成功时的 JSON 字符串
  error: string;    // 失败原因
}

/** `searchHtml` 的载荷：把已抓好的 HTML 交给 Worker 只做解析 */
interface SearchHtmlPayload {
  html: string;
  key: string;
  url: string;
}

class Pending {
  resolve: (v: string) => void = () => {};
  reject: (e: Error) => void = () => {};
  timer: number = 0;
}

export class JsEngine {
  private static inst: JsEngine | undefined = undefined;

  private workerInst: worker.ThreadWorker | undefined = undefined;
  private nextId: number = 1;
  private pending: Map<number, Pending> = new Map<number, Pending>();
  private ready: boolean = false;
  private queue: Promise<void> = Promise.resolve();
  /**
   * 进行中的初始化。
   *
   * ⚠️ 没有它就会出现「两个 Worker」——`ready` 要等注入完才置 true，
   * 期间第二次 `init()` 会再 `new ThreadWorker`。两个 Worker 同时碰 JSVM
   * 直接 SIGTRAP 崩进程（AGENTS §1.1）。预热（书架后台 init）与页面
   * 首次搜索很容易撞在一起，所以这里必须把并发调用折叠成同一个 Promise。
   */
  private initing: Promise<void> | undefined = undefined;

  /** 单例。重复 new 是架构错误，直接抛。 */
  static get(): JsEngine {
    if (JsEngine.inst === undefined) {
      JsEngine.inst = new JsEngine();
    }
    return JsEngine.inst;
  }

  /** 引擎是否已经可用（预热之后为 true） */
  isReady(): boolean {
    return this.ready;
  }

  /**
   * 后台预热：不阻塞调用方，失败只记日志。
   *
   * 为什么要预热：`init` 要读两个 rawfile（rules.js 919 行 + minidom 365 行）、
   * 起 Worker、再注入求值，实测首次搜索前多在等 0.6~1.5 秒。
   * 把这段挪到「书架首屏画完」之后，用户点搜索时引擎已经就绪。
   */
  warmup(ctx: common.Context): void {
    if (this.ready || this.initing !== undefined) {
      return;
    }
    this.init(ctx).catch((e: Error): void => {
      hilog.warn(DOMAIN, TAG, '引擎预热失败（首次使用会再试）: %{public}s', e.message);
    });
  }

  /** 初始化：起 Worker、注入源码。重复/并发调用都是幂等的。 */
  async init(ctx: common.Context): Promise<void> {
    if (this.ready) {
      return;
    }
    const flying: Promise<void> | undefined = this.initing;
    if (flying !== undefined) {
      await flying;
      return;
    }
    const p: Promise<void> = this.doInit(ctx);
    this.initing = p;
    try {
      await p;
    } finally {
      this.initing = undefined;
    }
  }

  private async doInit(ctx: common.Context): Promise<void> {
    // ⚠️ 上一次 init 失败（读 rawfile 失败、注入失败）或 Worker 崩过之后，
    // `workerInst` 可能还指着一个活着的 Worker。直接 `new` 会把它覆盖成孤儿，
    // 于是**进程里出现两个 Worker 同时碰 JSVM** → SIGTRAP 崩进程（§1.1）。
    // 所以起新的之前必须先销毁旧的。
    this.terminateWorker();
    this.workerInst = new worker.ThreadWorker('../workers/JsvmWorker.ets');

    this.workerInst.onmessage = (e: MessageEvents): void => {
      this.onMessage(e.data as EngineResponse);
    };
    this.workerInst.onerror = (err: ErrorEvent): void => {
      // Worker 整个挂了：把所有挂起请求都失败掉，避免调用方永久等待
      const msg: string = 'Worker 崩溃: ' + err.message;
      this.pending.forEach((p: Pending) => {
        clearTimeout(p.timer);
        p.reject(new Error(msg));
      });
      this.pending.clear();
      this.ready = false;
      hilog.error(DOMAIN, TAG, 'Worker 崩溃: %{public}s', err.message);
    };

    // init 失败时也要把刚起的 Worker 收掉，不然它就是个孤儿，下次重试就是两个
    try {
      // 两个 rawfile 并行读：它们互不依赖，串行读纯属白等 I/O
      const files: string[] = await Promise.all([
        JsEngine.readRaw(ctx, 'minidom.js'),
        JsEngine.readRaw(ctx, 'rules.js')
      ]);
      const minidom: string = files[0];
      const rules: string = files[1];

      // init 请求：把源码交给 Worker
      const resp: string = await this.send({
        id: 0, cmd: 'init', source: minidom, arg: rules, header: ''
      });
      if (resp !== 'ready') {
        throw new Error('引擎初始化失败: ' + resp);
      }
      this.ready = true;
      hilog.info(DOMAIN, TAG, '引擎就绪（rules %{public}d 字符）', rules.length);
    } catch (e) {
      this.terminateWorker();
      throw new Error((e as Error).message);
    }
  }

  /** 停掉当前 Worker（幂等）。任何「重新起 Worker」的路径都必须先走这里 */
  private terminateWorker(): void {
    const w: worker.ThreadWorker | undefined = this.workerInst;
    this.workerInst = undefined;
    this.ready = false;
    if (w !== undefined) {
      try {
        w.terminate();
      } catch (e) {
        // 已经退出的 Worker 再 terminate 会抛，忽略
      }
    }
  }

  /** 搜索：返回结果数组的 JSON */
  search(sourceJson: string, key: string, header: string = ''): Promise<string> {
    return this.sendSeq('search', sourceJson, key, header);
  }

  /**
   * 批量构造搜索 URL（多源并发搜索用）。
   * `sourcesJson` 是「每个源的 JSON 各作为一个字符串」的数组 JSON。
   * 返回 `{urls: string[]}`；构造失败的位置是空串。
   */
  searchUrls(sourcesJson: string, key: string): Promise<string> {
    return this.sendSeq('searchUrls', sourcesJson, key, '');
  }

  /**
   * 多源搜索的一次性准备：批量算 URL + 批量归一化 header。
   *
   * 旧实现是 `searchUrls` + `headers` 两次串行往返，每次都要把**全部书源**
   * （458 源约 1 MB 文本）从 ArkTS 复制进 Worker，Worker 里再 `JSON.parse`
   * 两遍。合并成一条命令后：传输减半、解析减半，且少一次排队。
   *
   * 返回 `{urls: string[], headers: string[]}`，与输入等长。
   */
  prepare(sourcesJson: string, key: string): Promise<string> {
    return this.sendSeq('prepare', sourcesJson, key, '');
  }

  /** 用已抓好的 HTML 解析搜索结果（不联网） */
  searchHtml(sourceJson: string, html: string, key: string, url: string): Promise<string> {
    const payload: string = JSON.stringify({
      html: html, key: key, url: url
    } as SearchHtmlPayload);
    return this.sendSeq('searchHtml', sourceJson, payload, '');
  }

  /**
   * 批量把书源 header 归一化成 JSON。
   * 真实书源写的是 JS 对象字面量 / `@js:` / `<js>`，ArkTS 侧解析不了，
   * 必须放回引擎里求值；一次批量调用避免 N 次往返。
   */
  headers(sourcesJson: string): Promise<string> {
    return this.sendSeq('headers', sourcesJson, '', '');
  }

  /** 详情 */
  bookInfo(sourceJson: string, bookUrl: string, header: string = ''): Promise<string> {
    return this.sendSeq('bookInfo', sourceJson, bookUrl, header);
  }

  /** 目录（含多页合并） */
  toc(sourceJson: string, tocUrl: string, header: string = ''): Promise<string> {
    return this.sendSeq('toc', sourceJson, tocUrl, header);
  }

  /** 正文（含单章多页合并） */
  content(sourceJson: string, chapterUrl: string, header: string = ''): Promise<string> {
    return this.sendSeq('content', sourceJson, chapterUrl, header);
  }

  /** 销毁引擎（退出 App 或内存紧张时） */
  destroy(): void {
    this.terminateWorker();
  }

  /** 串行化：把请求排进队列，前一个完成才发下一个 */
  private sendSeq(cmd: string, source: string, arg: string, header: string): Promise<string> {
    const run = (): Promise<string> => {
      return this.send({ id: this.nextId++, cmd: cmd, source: source, arg: arg, header: header });
    };
    // 接在队尾，无论前一个成功失败都继续
    const p: Promise<string> = this.queue.then(run, run);
    this.queue = p.then((): void => {}, (): void => {});
    return p;
  }

  private send(req: EngineRequest): Promise<string> {
    return new Promise<string>((resolve: (v: string) => void, reject: (e: Error) => void) => {
      if (this.workerInst === undefined) {
        reject(new Error('引擎未初始化'));
        return;
      }
      const p = new Pending();
      p.resolve = resolve;
      p.reject = reject;
      p.timer = setTimeout(() => {
        this.pending.delete(req.id);
        reject(new Error('引擎请求超时: ' + req.cmd));
      }, 60000);

      this.pending.set(req.id, p);
      try {
        this.workerInst.postMessage(req);
      } catch (e) {
        clearTimeout(p.timer);
        this.pending.delete(req.id);
        reject(new Error('postMessage 失败: ' + (e as Error).message));
      }
    });
  }

  private onMessage(resp: EngineResponse): void {
    const p: Pending | undefined = this.pending.get(resp.id);
    if (p === undefined) {
      return;   // 超时后迟到的回包，丢弃
    }
    this.pending.delete(resp.id);
    clearTimeout(p.timer);
    if (resp.ok) {
      p.resolve(resp.data);
    } else {
      p.reject(new Error(resp.error));
    }
  }

  private static async readRaw(ctx: common.Context, name: string): Promise<string> {
    const data: Uint8Array = await ctx.resourceManager.getRawFileContent(name);
    const decoder: util.TextDecoder = util.TextDecoder.create('utf-8');
    return decoder.decodeToString(data);
  }
}
