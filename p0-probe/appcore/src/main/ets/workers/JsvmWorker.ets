/**
 * 书源引擎 Worker —— 唯一允许使用 JSVM 的线程。
 *
 * ⚠️ 硬约束：**整个进程只能有一个这样的 Worker**。
 *    C++ 侧的 VM 句柄是进程级全局变量，两个线程同时用会 SIGTRAP 崩溃
 *    （实测见 docs/p0-verification-log.md §8L.6）。
 *
 * 协议：收 EngineRequest，回 EngineResponse。
 *   init     → 注入 minidom.js / rules.js，回 'ready'
 *   search   → 搜索
 *   bookInfo → 详情
 *   toc      → 目录（含多页）
 *   content  → 正文（含多页）
 */

import p0jsvm from 'libp0jsvm.so';
import { worker, ThreadWorkerGlobalScope, MessageEvents, ErrorEvent } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { fetchSync, FetchResult } from '../engine/HttpFetch';

interface EngineRequest {
  id: number;
  cmd: string;      // init | search | searchUrls | searchHtml | bookInfo | toc | content
  source: string;
  arg: string;
  /** 书源自定义请求头（JSON 文本）。空串 = 只带 UA */
  header: string;
}

interface EngineResponse {
  id: number;
  ok: boolean;
  data: string;
  error: string;
}

const DOMAIN: number = 0x0F0F;
const TAG: string = 'P0WORKER';

const workerPort: ThreadWorkerGlobalScope = worker.workerPort;

let handlerBound: boolean = false;
let injected: boolean = false;
/**
 * 当前请求的书源 header。
 *
 * 为什么用模块变量：JS 侧的 `java.ajax` 会同步回调到 `setHttpHandler`，
 * 这条调用链没有「额外参数」的位置；而 Worker 串行处理请求，
 * 所以在每次 handle 开头设置一次就能保证不串。
 */
let currentHeader: string = '';

function ensureHandler(): void {
  if (handlerBound) {
    return;
  }
  p0jsvm.setHttpHandler((url: string): string => {
    const fr: FetchResult = fetchSync(url, 15000, currentHeader);
    hilog.info(DOMAIN, TAG, 'http %{public}d %{public}s %{public}d字符',
      fr.code, fr.charset, fr.body.length);
    return fr.ok ? fr.body : ('__ERR__:' + fr.error);
  });
  handlerBound = true;
}

/** 把 JS 侧的异常也变成可读的 JSON（跨层异常最容易丢信息） */
function wrap(body: string): string {
  return `(function(){
    try {
      ${body}
    } catch(e) {
      return JSON.stringify({__jsErr: (e && e.message) || String(e)});
    }
  })()`;
}

function doSearch(sourceJson: string, key: string): string {
  return p0jsvm.evalScript(wrap(`
      var src = JSON.parse(${JSON.stringify(sourceJson)});
      var url = RuleEngine.buildUrl(src.searchUrl, {key: encodeURIComponent(${JSON.stringify(key)})});
      var html = java.ajax(url);
      if (typeof html !== 'string' || html.length === 0 || html.indexOf('__ERR__') === 0) {
        return JSON.stringify({__fetchErr: String(html).substring(0,120)});
      }
      var doc = RuleEngine.parse(html);
      var rs = src.ruleSearch;
      var items = RuleEngine.runList(doc, rs.bookList, {
        name: rs.name, author: rs.author, bookUrl: rs.bookUrl,
        coverUrl: rs.coverUrl, intro: rs.intro, kind: rs.kind,
        lastChapter: rs.lastChapter, wordCount: rs.wordCount
      }, {});
      RuleEngine.absolutizeList(items, url);
      return JSON.stringify({items: items});
  `));
}

/**
 * 批量构造搜索 URL（多源并发搜索的第一阶段）。
 *
 * 为什么由引擎算而不是 ArkTS 拼：书源的 searchUrl 里可能有 `{{key}}` 的编码规则、
 * `@js:`、`&&` 分支，ArkTS 复刻必然走样。这里复用 buildUrl，保证与单源搜索**完全一致**。
 * 返回与输入等长的数组，构造失败的位是空串。
 */
function doSearchUrls(sourcesJson: string, key: string): string {
  return p0jsvm.evalScript(wrap(`
      var arr = JSON.parse(${JSON.stringify(sourcesJson)});
      var k = encodeURIComponent(${JSON.stringify(key)});
      var out = [];
      for (var i = 0; i < arr.length; i++) {
        var src = JSON.parse(arr[i]);
        var u = '';
        try {
          u = RuleEngine.buildUrl(src.searchUrl, {key: k, page: 1});
        } catch (e) {
          u = '';
        }
        out.push(u);
      }
      return JSON.stringify({urls: out});
  `));
}

/**
 * 用**已抓好的 HTML** 解析搜索结果（多源并发搜索的第二阶段）。
 *
 * 把「抓」和「解析」拆开的收益：网络可以 8 路并发，解析仍在这个单 Worker 里串行
 * （一次解析 ~10-50ms，可忽略）；而 Worker 只允许一个这个硬约束完全不受影响。
 */
function doSearchHtml(sourceJson: string, payloadJson: string): string {
  return p0jsvm.evalScript(wrap(`
      var src = JSON.parse(${JSON.stringify(sourceJson)});
      var p = JSON.parse(${JSON.stringify(payloadJson)});
      var doc = RuleEngine.parse(p.html);
      var rs = src.ruleSearch;
      var items = RuleEngine.runList(doc, rs.bookList, {
        name: rs.name, author: rs.author, bookUrl: rs.bookUrl,
        coverUrl: rs.coverUrl, intro: rs.intro, kind: rs.kind,
        lastChapter: rs.lastChapter, wordCount: rs.wordCount
      }, {});
      RuleEngine.absolutizeList(items, p.url || src.bookSourceUrl || '');
      return JSON.stringify({items: items});
  `));
}

function doBookInfo(sourceJson: string, bookUrl: string): string {
  return p0jsvm.evalScript(wrap(`
      var src = JSON.parse(${JSON.stringify(sourceJson)});
      var html = java.ajax(${JSON.stringify(bookUrl)});
      if (typeof html !== 'string' || html.length === 0 || html.indexOf('__ERR__') === 0) {
        return JSON.stringify({__fetchErr: String(html).substring(0,120)});
      }
      var doc = RuleEngine.parse(html);
      var bi = src.ruleBookInfo;
      return JSON.stringify({info: {
        name: RuleEngine.resolve(doc, bi.name, {}),
        author: RuleEngine.resolve(doc, bi.author, {}),
        kind: RuleEngine.resolve(doc, bi.kind, {}),
        coverUrl: RuleEngine.resolve(doc, bi.coverUrl, {}),
        intro: RuleEngine.resolve(doc, bi.intro, {}),
        tocUrl: RuleEngine.resolve(doc, bi.tocUrl, {}),
        lastChapter: RuleEngine.resolve(doc, bi.lastChapter, {})
      }});
  `));
}

function doToc(sourceJson: string, tocUrl: string): string {
  return p0jsvm.evalScript(wrap(`
      var src = JSON.parse(${JSON.stringify(sourceJson)});
      var rt = src.ruleToc;
      var r = RuleEngine.collectToc(${JSON.stringify(tocUrl)}, rt, function(u){ return java.ajax(u); }, {});
      if (!r.ok) { return JSON.stringify({__fetchErr: r.error || 'toc fetch failed'}); }
      return JSON.stringify({chapters: r.chapters, pages: r.pages});
  `));
}

function doContent(sourceJson: string, chapterUrl: string): string {
  return p0jsvm.evalScript(wrap(`
      var src = JSON.parse(${JSON.stringify(sourceJson)});
      var rc = src.ruleContent;
      var r = RuleEngine.collectContent(${JSON.stringify(chapterUrl)}, rc, function(u){ return java.ajax(u); }, {});
      if (!r.ok) { return JSON.stringify({__fetchErr: r.error || 'content fetch failed'}); }
      return JSON.stringify({parts: r.parts, pages: r.pages, text: r.parts.join('\\n')});
  `));
}

/** 单条 header 归一化（每次请求一次 eval，~1ms） */
function normalizeHeaderText(raw: string): string {
  if (raw === undefined || raw === null || raw.length === 0) {
    return '';
  }
  return p0jsvm.evalScript(wrap(`
      return RuleEngine.normalizeHeader(${JSON.stringify(raw)});
  `));
}

/** 批量归一化 header（多源搜索预取用，避免每个源一次往返） */
function doHeaders(sourcesJson: string): string {
  return p0jsvm.evalScript(wrap(`
      var arr = JSON.parse(${JSON.stringify(sourcesJson)});
      var out = [];
      for (var i = 0; i < arr.length; i++) {
        var src = JSON.parse(arr[i]);
        out.push(RuleEngine.normalizeHeader(src.header));
      }
      return JSON.stringify({headers: out});
  `));
}

/**
 * 多源搜索的一次性准备：URL + header 一起算。
 *
 * 合并的理由是**减少跨层体积与解析次数**：原来 `searchUrls` + `headers`
 * 各传一遍全部书源（458 源约 1 MB），Worker 里各 parse 一遍。
 * 现在只传一次、只 parse 一次，返回两个等长数组。
 */
function doPrepare(sourcesJson: string, key: string): string {
  return p0jsvm.evalScript(wrap(`
      var arr = JSON.parse(${JSON.stringify(sourcesJson)});
      var k = encodeURIComponent(${JSON.stringify(key)});
      var urls = [];
      var headers = [];
      for (var i = 0; i < arr.length; i++) {
        var src = JSON.parse(arr[i]);
        var u = '';
        try {
          u = RuleEngine.buildUrl(src.searchUrl, {key: k, page: 1});
        } catch (e) {
          u = '';
        }
        urls.push(u);
        headers.push(RuleEngine.normalizeHeader(src.header));
      }
      return JSON.stringify({urls: urls, headers: headers});
  `));
}

function handle(req: EngineRequest): EngineResponse {
  const resp: EngineResponse = { id: req.id, ok: false, data: '', error: '' };
  currentHeader = normalizeHeaderText(req.header);

  // init：注入源码，后续请求复用
  if (req.cmd === 'init') {
    ensureHandler();
    const r1: string = p0jsvm.evalScript(req.source);   // minidom.js
    if (r1.indexOf('__ERR__') === 0) {
      resp.error = 'inject minidom 失败: ' + r1.substring(0, 120);
      return resp;
    }
    const r2: string = p0jsvm.evalScript(req.arg);      // rules.js
    if (r2.indexOf('__ERR__') === 0) {
      resp.error = 'inject rules 失败: ' + r2.substring(0, 120);
      return resp;
    }
    injected = true;
    resp.ok = true;
    resp.data = 'ready';
    return resp;
  }

  if (!injected) {
    resp.error = '引擎未初始化，先发 init';
    return resp;
  }
  ensureHandler();

  let out: string = '';
  if (req.cmd === 'search') {
    out = doSearch(req.source, req.arg);
  } else if (req.cmd === 'prepare') {
    out = doPrepare(req.source, req.arg);
  } else if (req.cmd === 'searchUrls') {
    out = doSearchUrls(req.source, req.arg);
  } else if (req.cmd === 'headers') {
    out = doHeaders(req.source);
  } else if (req.cmd === 'searchHtml') {
    out = doSearchHtml(req.source, req.arg);
  } else if (req.cmd === 'bookInfo') {
    out = doBookInfo(req.source, req.arg);
  } else if (req.cmd === 'toc') {
    out = doToc(req.source, req.arg);
  } else if (req.cmd === 'content') {
    out = doContent(req.source, req.arg);
  } else {
    resp.error = '未知 cmd: ' + req.cmd;
    return resp;
  }

  if (out.indexOf('__ERR__') === 0) {
    resp.error = out.substring(0, 300);
    return resp;
  }
  if (out.indexOf('__jsErr') >= 0) {
    resp.error = 'JS 异常: ' + out.substring(0, 300);
    return resp;
  }
  if (out.indexOf('__fetchErr') >= 0) {
    resp.error = '抓取失败: ' + out.substring(0, 300);
    return resp;
  }
  resp.ok = true;
  resp.data = out;
  return resp;
}

workerPort.onmessage = (e: MessageEvents): void => {
  const raw: Object = e.data as Object;

  // 兼容旧探针：字符串消息（echo / jsvm）仍按老逻辑处理
  if (typeof raw === 'string') {
    if (raw === 'jsvm') {
      try {
        workerPort.postMessage('OK|' + p0jsvm.runProbe());
      } catch (err) {
        workerPort.postMessage('ERR|throw|' + (err as Error).message);
      }
      return;
    }
    workerPort.postMessage('ECHO|' + raw);
    return;
  }

  const req = raw as EngineRequest;
  try {
    const resp: EngineResponse = handle(req);
    workerPort.postMessage(resp);
  } catch (err) {
    workerPort.postMessage({
      id: req.id, ok: false, data: '', error: 'Worker 异常: ' + (err as Error).message
    } as EngineResponse);
  }
};

workerPort.onerror = (err: ErrorEvent): void => {
  hilog.error(DOMAIN, TAG, 'worker onerror: %{public}s', err.message);
};
