/**
 * 单元测试：规则引擎分页能力（单章多页 / 目录分页 / exploreUrl 解析）。
 *
 * 从探针 `RuleProbePaging` 的**离线部分**迁入：
 *   - `runContentPages`：`nextContentUrl` 链式分页（本地构造 HTML，不联网）
 *   - `runTocPages`：`nextTocUrl` 目录分页 + `exploreUrl` 的 JSON 形态
 *   - `runExplore` 里的「分类解析 + URL 模板替换 + 三种边界用例」（同样不联网）
 *
 * ⚠️ **不迁** `runExplore` 里的 `java.ajax` 真实抓取部分：那一段依赖站点当天
 * 是否可访问、返回什么内容，无法离线确定性复现，留在探针台（AGENTS.md §4.1
 * 明确「真实网络书源」属于探针的职责）。
 *
 * 夹具全部是本地字符串：这样「3 页后停止」「自引用成环」「相对 URL 补全」这些
 * 边界才能精确控制，而不是靠某个站点碰巧有分页。
 */

import { describe, it, expect, beforeAll } from '@ohos/hypium';
import { ensureEngine, evalJs, isEngineReady, engineFailure } from './rule-engine-util';

let initErr: string = '';

interface ContentOut {
  chainOk: boolean;
  chainPages: number;
  chainParts: string;
  loopPages: number;
  loopParts: string;
  singlePages: number;
  singleParts: string;
  relAbs: string;
  relRel: string;
  relAbs2: string;
}

interface TocOut {
  tocPages: number;
  tocCount: number;
  tocNames: string;
  tocUrls: string;
  tocLoopPages: number;
  tocLoopCount: number;
  jsonCount: number;
  jsonFirst: string;
  jsonNameCount: number;
  jsonNameFirst: string;
  brokenCount: number;
}

interface ExploreOut {
  catCount: number;
  firstName: string;
  page1Url: string;
  page2Url: string;
  ampCount: number;
  ampFirst: string;
  ampSecond: string;
  thirdCount: number;
  thirdUrl: string;
  noSepCount: number;
}

// ======================= 单章多页夹具 =======================

/** 第 2 页用相对链接 "3"，基准必须是「当前页 http://x/2」，否则链会断（真实 bug） */
const HTML_X1: string = '<div id="c">P1</div><a class="next" href="http://x/2">n</a>';
const HTML_X2: string = '<div id="c">P2</div><a class="next" href="3">n</a>';
const HTML_X3: string = '<div id="c">P3</div>';
/** 自引用成环：必须停在 1 页 */
const HTML_LOOP: string = '<div id="c">L1</div><a class="next" href="http://y/1">s</a>';

const CONTENT_PAGES: string = '{"http://x/1":' + JSON.stringify(HTML_X1)
  + ',"http://x/2":' + JSON.stringify(HTML_X2)
  + ',"http://x/3":' + JSON.stringify(HTML_X3) + '}';
const LOOP_PAGES: string = '{"http://y/1":' + JSON.stringify(HTML_LOOP) + '}';

function runContentPages(): ContentOut {
  const script: string = '(function(){'
    + 'var P=' + CONTENT_PAGES + ';'
    + 'var L=' + LOOP_PAGES + ';'
    + 'var rule={content:"#c@text",nextContentUrl:"a.next@href"};'
    + 'function ft(u){return P[u]||"";}'
    + 'function fl(u){return L[u]||"";}'
    + 'try{'
    + 'var chain=RuleEngine.collectContent("http://x/1",rule,ft,{});'
    + 'var loop=RuleEngine.collectContent("http://y/1",rule,fl,{});'
    + 'var single=RuleEngine.collectContent("http://x/1",{content:"#c@text"},ft,{});'
    + 'return JSON.stringify({'
    + 'chainOk:chain.ok===true,'
    + 'chainPages:chain.pages,'
    + 'chainParts:chain.parts.join("|"),'
    + 'loopPages:loop.pages,'
    + 'loopParts:loop.parts.join("|"),'
    + 'singlePages:single.pages,'
    + 'singleParts:single.parts.join("|"),'
    + 'relAbs:RuleEngine.toAbsolute("/p2.html","http://a.com/dir/x.html"),'
    + 'relRel:RuleEngine.toAbsolute("p3.html","http://a.com/dir/x.html"),'
    + 'relAbs2:RuleEngine.toAbsolute("http://b.com/z","http://a.com/dir/x.html")'
    + '});'
    + '}catch(e){return "__ERR__:"+String((e&&e.message)||e);}'
    + '})()';
  const out: string = evalJs(script);
  if (out.indexOf('__ERR__') === 0) {
    throw new Error('单章多页脚本执行失败: ' + out);
  }
  return JSON.parse(out) as ContentOut;
}

// ======================= 目录分页夹具 =======================

const TOC_HTML1: string = '<ul class="chapters"><li><a href="c1">第1章</a></li>'
  + '<li><a href="c2">第2章</a></li></ul>'
  + '<a class="next" href="http://t/2">next</a>';
const TOC_HTML2: string = '<ul class="chapters"><li><a href="c3">第3章</a></li></ul>'
  + '<a class="next" href="3">next</a>';
const TOC_HTML3: string = '<ul class="chapters"><li><a href="c4">第4章</a></li></ul>';
/** 目录自引用成环 */
const TOC_LOOP: string = '<ul class="chapters"><li><a href="c9">第9章</a></li></ul>'
  + '<a class="next" href="http://t/9">self</a>';

const TOC_PAGES: string = '{"http://t/1":' + JSON.stringify(TOC_HTML1)
  + ',"http://t/2":' + JSON.stringify(TOC_HTML2)
  + ',"http://t/3":' + JSON.stringify(TOC_HTML3) + '}';
const TOC_LOOP_PAGES: string = '{"http://t/9":' + JSON.stringify(TOC_LOOP) + '}';

/** exploreUrl 的 JSON 形态：title 字段是 legado ExploreKind 的写法 */
const EXPLORE_JSON_TITLE: string = '[{"title":"玄幻","url":"http://a.com/s1"},'
  + '{"title":"都市","url":"http://a.com/s2"}]';
/** 兼容 name 字段（引擎里 name 优先于 title） */
const EXPLORE_JSON_NAME: string = '[{"name":"都市","url":"http://a.com/s2"}]';

function runTocPages(): TocOut {
  const script: string = '(function(){'
    + 'var P=' + TOC_PAGES + ';'
    + 'var L=' + TOC_LOOP_PAGES + ';'
    + 'var rule={chapterList:".chapters li a",chapterName:"text",'
    + 'chapterUrl:"href",nextTocUrl:"a.next@href"};'
    + 'function ft(u){return P[u]||"";}'
    + 'function fl(u){return L[u]||"";}'
    + 'try{'
    + 'var toc=RuleEngine.collectToc("http://t/1",rule,ft,{});'
    + 'var t2=RuleEngine.collectToc("http://t/9",rule,fl,{});'
    + 'var jt=RuleEngine.parseExploreUrl(' + JSON.stringify(EXPLORE_JSON_TITLE) + ');'
    + 'var jn=RuleEngine.parseExploreUrl(' + JSON.stringify(EXPLORE_JSON_NAME) + ');'
    + 'var bad=RuleEngine.parseExploreUrl("[{bad json");'
    + 'return JSON.stringify({'
    + 'tocPages:toc.pages,'
    + 'tocCount:toc.chapters.length,'
    + 'tocNames:toc.chapters.map(function(c){return c.name;}).join("|"),'
    + 'tocUrls:toc.chapters.map(function(c){return c.url;}).join("|"),'
    + 'tocLoopPages:t2.pages,'
    + 'tocLoopCount:t2.chapters.length,'
    + 'jsonCount:jt.length,'
    + 'jsonFirst:jt.length?jt[0].name:"",'
    + 'jsonNameCount:jn.length,'
    + 'jsonNameFirst:jn.length?jn[0].name:"",'
    + 'brokenCount:bad.length'
    + '});'
    + '}catch(e){return "__ERR__:"+String((e&&e.message)||e);}'
    + '})()';
  const out: string = evalJs(script);
  if (out.indexOf('__ERR__') === 0) {
    throw new Error('目录分页脚本执行失败: ' + out);
  }
  return JSON.parse(out) as TocOut;
}

// ======================= exploreUrl 文本形态 =======================

/** 内联的 exploreUrl 文本（合成占位域；不读其他 rawfile，测试 HAP 只同步了两个 js） */
const EXPLORE_TEXT: string = '玄幻·魔法::https://demo.invalid/book/sort1/0/{{page}}.html\n'
  + '武侠·修真::https://demo.invalid/book/sort2/0/{{page}}.html';

function runExploreText(): ExploreOut {
  const script: string = '(function(){'
    + 'try{'
    + 'var cats=RuleEngine.parseExploreUrl(' + JSON.stringify(EXPLORE_TEXT) + ');'
    + 'var amp=RuleEngine.parseExploreUrl(' + JSON.stringify('甲::http://a.com/{{page}}&&乙::http://b.com/{{page}}') + ');'
    + 'var third=RuleEngine.parseExploreUrl(' + JSON.stringify('A::http://a.com::C') + ');'
    + 'var noSep=RuleEngine.parseExploreUrl(' + JSON.stringify('只有标题没有分隔符') + ');'
    + 'return JSON.stringify({'
    + 'catCount:cats.length,'
    + 'firstName:cats.length?cats[0].name:"",'
    + 'page1Url:cats.length?RuleEngine.buildUrl(cats[0].url,{page:1}):"",'
    + 'page2Url:cats.length?RuleEngine.buildUrl(cats[0].url,{page:2}):"",'
    + 'ampCount:amp.length,'
    + 'ampFirst:amp.length?amp[0].name:"",'
    + 'ampSecond:amp.length>1?amp[1].name:"",'
    + 'thirdCount:third.length,'
    + 'thirdUrl:third.length?third[0].url:"",'
    + 'noSepCount:noSep.length'
    + '});'
    + '}catch(e){return "__ERR__:"+String((e&&e.message)||e);}'
    + '})()';
  const out: string = evalJs(script);
  if (out.indexOf('__ERR__') === 0) {
    throw new Error('exploreUrl 脚本执行失败: ' + out);
  }
  return JSON.parse(out) as ExploreOut;
}

export default function rulePagingTest() {
  beforeAll(async () => {
    try {
      await ensureEngine();
    } catch (e) {
      initErr = (e as Error).message;
    }
  });

  describe('rulePaging', () => {
    it('引擎与 rawfile 可用', 0, () => {
      expect(isEngineReady()).assertTrue();
      expect(engineFailure()).assertEqual('');
      expect(initErr).assertEqual('');
    });

    it('单章多页：三页链式，parts 顺序为 P1/P2/P3（第 2 页相对链接以当前页为基准）', 0, () => {
      const r: ContentOut = runContentPages();
      expect(r.chainOk).assertTrue();
      expect(r.chainPages).assertEqual(3);
      expect(r.chainParts).assertEqual('P1|P2|P3');
    });

    it('单章多页：自引用成环时只抓 1 页，不会无限翻', 0, () => {
      const r: ContentOut = runContentPages();
      expect(r.loopPages).assertEqual(1);
      expect(r.loopParts).assertEqual('L1');
    });

    it('单章多页：没有 nextContentUrl 规则时只抓当前页', 0, () => {
      const r: ContentOut = runContentPages();
      expect(r.singlePages).assertEqual(1);
      expect(r.singleParts).assertEqual('P1');
    });

    it('toAbsolute：绝对路径 / 相对路径 / 已是绝对 URL 三种补全正确', 0, () => {
      const r: ContentOut = runContentPages();
      expect(r.relAbs).assertEqual('http://a.com/p2.html');
      expect(r.relRel).assertEqual('http://a.com/dir/p3.html');
      expect(r.relAbs2).assertEqual('http://b.com/z');
    });

    it('目录分页：三页链式合并出 4 章，章节名为第1章~第4章', 0, () => {
      const r: TocOut = runTocPages();
      expect(r.tocPages).assertEqual(3);
      expect(r.tocCount).assertEqual(4);
      expect(r.tocNames).assertEqual('第1章|第2章|第3章|第4章');
    });

    it('目录分页：章节 URL 以目录页为基准补成绝对地址（c1~c4 顺序不乱）', 0, () => {
      // 探针 28 的旧断言写的是「相对地址原样保留 c1~c4」。那是 collectToc
      // **补绝对地址之前**的记录；现行 rules.js 会按「当前目录页」补全
      // （修的是「相对 chapterUrl 拿去做请求必然失败」的真实 bug）。
      // 这里断言现行正确行为：四章链接都按 http://t/ 补全且顺序保持。
      const r: TocOut = runTocPages();
      expect(r.tocUrls).assertEqual('http://t/c1|http://t/c2|http://t/c3|http://t/c4');
    });

    it('目录分页：自引用成环时只抓 1 页、1 章', 0, () => {
      const r: TocOut = runTocPages();
      expect(r.tocLoopPages).assertEqual(1);
      expect(r.tocLoopCount).assertEqual(1);
    });

    it('exploreUrl JSON 形态：title / name 两种字段名都识别（2 类）', 0, () => {
      const r: TocOut = runTocPages();
      expect(r.jsonCount).assertEqual(2);
      expect(r.jsonFirst).assertEqual('玄幻');
      expect(r.jsonNameCount).assertEqual(1);
      expect(r.jsonNameFirst).assertEqual('都市');
    });

    it('exploreUrl 坏 JSON 回退文本解析：不抛异常、解析出 0 个分类', 0, () => {
      const r: TocOut = runTocPages();
      expect(r.brokenCount).assertEqual(0);
    });

    it('exploreUrl 文本形态：换行分隔解析 2 类，{{page}} 替换成 /1.html 与 /2.html', 0, () => {
      const r: ExploreOut = runExploreText();
      expect(r.catCount).assertEqual(2);
      expect(r.firstName).assertEqual('玄幻·魔法');
      expect(r.page1Url).assertEqual('https://demo.invalid/book/sort1/0/1.html');
      expect(r.page2Url).assertEqual('https://demo.invalid/book/sort1/0/2.html');
    });

    it('exploreUrl 文本形态：&& 同时是分隔符，连续分隔符合并', 0, () => {
      const r: ExploreOut = runExploreText();
      expect(r.ampCount).assertEqual(2);
      expect(r.ampFirst).assertEqual('甲');
      expect(r.ampSecond).assertEqual('乙');
    });

    it('exploreUrl 文本形态：A::B::C 只取前两段，第三段丢弃', 0, () => {
      const r: ExploreOut = runExploreText();
      expect(r.thirdCount).assertEqual(1);
      expect(r.thirdUrl).assertEqual('http://a.com');
    });

    it('exploreUrl 文本形态：没有 :: 的行被过滤', 0, () => {
      const r: ExploreOut = runExploreText();
      expect(r.noSepCount).assertEqual(0);
    });
  });
}
