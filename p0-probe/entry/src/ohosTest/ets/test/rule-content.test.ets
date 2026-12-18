/**
 * 单元测试：书源规则引擎 · 正文链式分页（`rawfile/rules.js` 的 `collectContent`）。
 *
 * ## 为什么这条必须进单测
 *
 * 回归 bug：某些把一章拆成多个物理页的站点，很多章节最后一段或最后两段没显示。
 * 查下来不是排版裁字，而是**正文分页只抓了第 1 页**——站点把一章拆成两个物理页
 * （`_2.html`），书源的 `nextContentUrl` 缺失或失效时，`collectContent` 读完第 1 页
 * 就收工，读者看到的就是正文提前结束。
 *
 * 这类缺陷**不报错、不崩溃**，界面上只表现为「少了一段」，用探针也看不清楚，
 * 所以必须在这里钉死：宁可单测挂，也不要用户读残缺的章节。
 *
 * ## 为什么在单测里跑 JS
 *
 * `rules.js` / `minidom.js` 是纯 JS，跑在 `libp0jsvm` 里。测试进程只有**一套** JSVM
 * 入口，不存在探针那种「多入口互相覆盖静态 VM 句柄」的问题（AGENTS.md §1.1）。
 *
 * ## 为什么完全离线
 *
 * `collectContent` 的 fetcher 是**入参**，直接注入「URL → 夹具 HTML」的映射即可：
 * 不碰网络、不依赖站点当天是否改版，跑起来是确定的。
 * 夹具是合成的两页正文：域名用 `.invalid` 占位，只保留正文容器与翻页链接
 * （去掉页头页脚与脚本后仍能复现同样的分页结构）。
 */

import { describe, it, expect, beforeAll } from '@ohos/hypium';
import { abilityDelegatorRegistry } from '@kit.TestKit';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import p0jsvm from 'libp0jsvm.so';

// ============================ 夹具 ============================

/** 第 1 页：正文停在「第一页的正文」，后面是分页提示 + 广告，翻页链接指向 `_2.html` */
const PAGE1: string =
  '<div id="nr"><script>noop();</script>' +
  '<div id="nr1"><div id="center_tip"><b>最新网址：demo.invalid</b></div>' +
  '&nbsp;&nbsp;&nbsp;&nbsp;第7章 示例标题 (第1/2页)<br /><br />' +
  '&nbsp;&nbsp;&nbsp;&nbsp;这是第一页的正文。<br /><br />' +
  '&nbsp;&nbsp;&nbsp;&nbsp;（本章未完，请点击下一页继续阅读）' +
  '<div id="center_tip"><b>最新网址：demo.invalid</b></div></div></div>' +
  '<div class="nr_page"><table><tr>' +
  '<td class="next"><a id="pt_next" href="/book/1/ch7_2.html">下一页</a></td>' +
  '</tr></table></div>';

/** 第 2 页：本章真正的结尾。翻页链接已经变成「下一章」 */
const PAGE2: string =
  '<div id="nr"><div id="nr1">' +
  '&nbsp;&nbsp;&nbsp;&nbsp;第7章 示例标题 (第2/2页)<br /><br />' +
  '&nbsp;&nbsp;&nbsp;&nbsp;这是第二页的正文，末页的最后一句必须保留。<br /></div></div>' +
  '<div class="nr_page"><table><tr>' +
  '<td class="next"><a id="pt_next" href="/book/1/">下一章</a></td>' +
  '</tr></table></div>';

/** 本章结尾的那一段——「最后一段没显示」就是它没出现 */
const TAIL_SENTENCE: string = '末页的最后一句必须保留';
const START_URL: string = 'https://demo.invalid/book/1/ch7.html';
const PAGE2_URL: string = 'https://demo.invalid/book/1/ch7_2.html';

/**
 * 书源里写的清洗规则（`##正则##替换##`）。
 *
 * 注意这里保留了规则里的**转义括号**与**字符类**：它们正是旧 `splitTop` 踩坑的地方。
 */
const CLEAN_RULE: string =
  '##（本章未完，请点击下一页继续阅读）|最新网址：demo\\.invalid' +
  '|第\\d+章[^<(]*\\(第\\d+/\\d+页\\)##';

/** 正文规则：很多老书源只写这一条，没有 nextContentUrl */
const RULE_NO_NEXT: string =
  '{"content":"id.nr1@html","replaceRegex":' + JSON.stringify(CLEAN_RULE) + '}';
/** 正常书源：显式声明了翻页规则 */
const RULE_WITH_NEXT: string =
  '{"content":"id.nr1@html","nextContentUrl":"id.pt_next@href","replaceRegex":'
  + JSON.stringify(CLEAN_RULE) + '}';
/** 故意写错容器：正文规则一条都匹配不上 */
const RULE_BAD_SELECTOR: string = '{"content":"id.not_exist@html"}';

/**
 * 第 1 页的变体：书源 nextContentUrl 规则会求值到一个**错误链接**（上一章），
 * 而页面上真正正确的「下一页」链接还在。用来覆盖「规则失效 → 页面链接兜底」。
 */
const PAGE1_BAD_LINKS: string =
  '<div id="nr"><div id="nr1">' +
  '&nbsp;&nbsp;&nbsp;&nbsp;第7章 示例标题 (第1/2页)<br /><br />' +
  '&nbsp;&nbsp;&nbsp;&nbsp;这是第一页的正文。<br /><br />' +
  '&nbsp;&nbsp;&nbsp;&nbsp;（本章未完，请点击下一页继续阅读）</div></div>' +
  '<div class="nr_page"><table><tr>' +
  '<td class="prev"><a id="pt_wrong" href="/book/1/ch6.html">上一章</a></td>' +
  '<td class="self"><a id="pt_self" href="' + START_URL + '">本页</a></td>' +
  '<td class="next"><a id="pt_next" href="/book/1/ch7_2.html">下一页</a></td>' +
  '</tr></table></div>';

/** 书源把 nextContentUrl 写成了「上一章」的链接：抓不到 → 按页面「下一页」兜底 */
const RULE_WRONG_NEXT: string =
  '{"content":"id.nr1@html","nextContentUrl":"id.pt_wrong@href","replaceRegex":'
  + JSON.stringify(CLEAN_RULE) + '}';

/** 书源的 nextContentUrl 求值成当前页（自环）：不能原地打转，要按「下一页」兜底 */
const RULE_SELF_LOOP: string =
  '{"content":"id.nr1@html","nextContentUrl":"id.pt_self@href","replaceRegex":'
  + JSON.stringify(CLEAN_RULE) + '}';

/** URL → 夹具 HTML。目录页故意不在映射里（模拟「翻到目录页拿不到正文」） */
const PAGES_JSON: string = '{"' + START_URL + '":' + JSON.stringify(PAGE1)
  + ',"' + PAGE2_URL + '":' + JSON.stringify(PAGE2) + '}';

/** 坏链接场景：第 1 页换成 PAGE1_BAD_LINKS（错误链接指向的 URL 不在映射里 → 抓取失败） */
const PAGES_BAD_JSON: string = '{"' + START_URL + '":' + JSON.stringify(PAGE1_BAD_LINKS)
  + ',"' + PAGE2_URL + '":' + JSON.stringify(PAGE2) + '}';

// ============================ 引擎桥 ============================

/**
 * `collectContent` 一次调用的结果（JS 侧 JSON.stringify 回来后解析）。
 *
 * ⚠️ **JSON.parse 出来的对象不会补字段默认值**（AGENTS.md §5：ArkTS 类/接口的默认值
 * 只对 `new` 出来的对象生效）。所以 JS 侧两个分支都必须把 5 个字段全给齐，
 * 少给一个，这边读到的就是 `undefined`，断言会以「expect undefined equals」的形式挂。
 */
interface CollectOut {
  ok: boolean;
  pages: number;
  /** fetcher 被调用了几次（判断有没有多抓/少抓） */
  hits: number;
  /** 拼好的正文，已剥掉标签（够断言「哪句话在不在」） */
  text: string;
  err: string;
}

let engineReady: boolean = false;
let engineMsg: string = '';

/**
 * 取**测试 HAP 自己**的模块 Context。
 *
 * 必须用 `entry_test` 而不是 `entry`：读 `entry` 拿到的是设备上**已安装主 App** 的
 * rawfile，源码改了它不会变。实测踩过——把 rules.js 回退到修复前再跑，用 `entry`
 * 时 7 条用例照样全绿，等于这个 UT 根本没测到源码。
 *
 * 测试 HAP 里的 rawfile 副本由 `tools/run-tests.sh` 在编译前从 main 同步，
 * 所以永远和当前源码一致（见该脚本「同步规则引擎源码到测试 HAP」一节）。
 */
function moduleContext(): common.Context {
  return abilityDelegatorRegistry.getAbilityDelegator()
    .getAppContext().getApplicationContext().createModuleContext('entry_test');
}

async function readRaw(ctx: common.Context, name: string): Promise<string> {
  const data: Uint8Array = await ctx.resourceManager.getRawFileContent(name);
  const dec: util.TextDecoder = util.TextDecoder.create('utf-8');
  return dec.decodeToString(data);
}

/** 调一次 `collectContent`：fetcher 用夹具映射，命中次数记进 hits */
function collectOn(pagesJson: string, rcJson: string): CollectOut {
  const script: string = '(function(){'
    + 'var P=' + pagesJson + ';'
    + 'var hits=[];'
    + 'function ft(u){hits.push(u);return P[u]||"";}'
    + 'try{'
    + 'var r=RuleEngine.collectContent(' + JSON.stringify(START_URL) + ',' + rcJson + ',ft,{});'
    + 'var raw=r.parts.join("\\n");'
    + 'var text=raw.replace(/<[^>]*>/g,"");'
    + 'return JSON.stringify({ok:r.ok,pages:r.pages,hits:hits.length,text:text,err:""});'
    + '}catch(e){return JSON.stringify({ok:false,pages:0,hits:hits.length,text:"",'
    + 'err:String((e&&e.message)||e)});}'
    + '})()';
  const out: string = p0jsvm.evalScript(script);
  if (out.indexOf('__ERR__') === 0) {
    const bad: CollectOut = { ok: false, pages: 0, hits: 0, text: '', err: out };
    return bad;
  }
  return JSON.parse(out) as CollectOut;
}

/** 默认夹具（正常两页） */
function collect(rcJson: string): CollectOut {
  return collectOn(PAGES_JSON, rcJson);
}

/** 在引擎里求一条值规则（`RuleEngine.resolve`），单独验证 ## 的拆分 */
function resolveOnce(html: string, rule: string): string {
  const script: string = '(function(){'
    + 'try{'
    + 'var doc=RuleEngine.parse(' + JSON.stringify(html) + ');'
    + 'return RuleEngine.resolve(doc,' + JSON.stringify(rule) + ',{});'
    + '}catch(e){return "__ERR__:"+String((e&&e.message)||e);}'
    + '})()';
  return p0jsvm.evalScript(script);
}

// ============================ 用例 ============================

export default function ruleContentTest() {
  beforeAll(async () => {
    try {
      const ctx: common.Context = moduleContext();
      const md: string = await readRaw(ctx, 'minidom.js');
      const rules: string = await readRaw(ctx, 'rules.js');
      const r1: string = p0jsvm.evalScript(md);
      if (r1.indexOf('__ERR__') === 0) {
        engineMsg = 'minidom.js 注入失败: ' + r1;
        return;
      }
      const r2: string = p0jsvm.evalScript(rules);
      if (r2.indexOf('__ERR__') === 0) {
        engineMsg = 'rules.js 注入失败: ' + r2;
        return;
      }
      engineReady = true;
    } catch (e) {
      engineMsg = '规则引擎初始化失败: ' + (e as Error).message;
    }
  });

  describe('ruleContent', () => {
    it('引擎与 rawfile 可用', 0, () => {
      expect(engineReady).assertTrue();
      expect(engineMsg).assertEqual('');
    });

    it('书源没配 nextContentUrl：靠正文分页提示 + 「下一页」链接兜底抓回第 2 页', 0, () => {
      const r: CollectOut = collect(RULE_NO_NEXT);
      expect(r.err).assertEqual('');
      expect(r.ok).assertTrue();
      // 这一章是 2 页，两页都该拿到
      expect(r.pages).assertEqual(2);
      expect(r.hits).assertEqual(2);
      // 用户报的「最后一段没显示」：这一段必须出现
      expect(r.text.indexOf(TAIL_SENTENCE) >= 0).assertTrue();
    });

    it('配了 nextContentUrl：行为不变（2 页、尾部完整）', 0, () => {
      const r: CollectOut = collect(RULE_WITH_NEXT);
      expect(r.err).assertEqual('');
      expect(r.ok).assertTrue();
      expect(r.pages).assertEqual(2);
      // 3 次抓取 = 第 1 页 + 第 2 页 + 被「下一章」指过去的目录页。
      // 抓目录页是 legado 的既有行为（nextContentUrl 求值非空就继续跟），
      // 修复前后一致；它拿不到正文容器，所以不会被拼进本章（pages 仍是 2）。
      expect(r.hits).assertEqual(3);
      expect(r.text.indexOf(TAIL_SENTENCE) >= 0).assertTrue();
    });

    it('nextContentUrl 指到抓不到的链接：按页面「下一页」兜底，仍抓全 2 页', 0, () => {
      const r: CollectOut = collectOn(PAGES_BAD_JSON, RULE_WRONG_NEXT);
      expect(r.err).assertEqual('');
      expect(r.ok).assertTrue();
      // 第 1 页 + 抓失败的错误链接 + 兜底抓到的第 2 页
      expect(r.hits).assertEqual(3);
      expect(r.pages).assertEqual(2);
      expect(r.text.indexOf(TAIL_SENTENCE) >= 0).assertTrue();
    });

    it('nextContentUrl 求值成当前页（自环）：不原地打转，按「下一页」兜底', 0, () => {
      const r: CollectOut = collectOn(PAGES_BAD_JSON, RULE_SELF_LOOP);
      expect(r.err).assertEqual('');
      expect(r.ok).assertTrue();
      expect(r.hits).assertEqual(2);
      expect(r.pages).assertEqual(2);
      expect(r.text.indexOf(TAIL_SENTENCE) >= 0).assertTrue();
    });

    it('末页的「下一页」变成「下一章」后不再继续抓', 0, () => {
      const r: CollectOut = collect(RULE_NO_NEXT);
      expect(r.err).assertEqual('');
      // 第 2 页的链接文字是「下一章」→ 兜底不该跟过去、也不该把目录页拼进正文
      expect(r.hits).assertEqual(2);
      expect(r.pages).assertEqual(2);
    });

    it('replaceRegex 的 ##正则##替换## 生效：广告、分页提示、页码全被清掉', 0, () => {
      const r: CollectOut = collect(RULE_NO_NEXT);
      expect(r.err).assertEqual('');
      expect(r.text.indexOf('本章未完')).assertEqual(-1);
      expect(r.text.indexOf('最新网址')).assertEqual(-1);
      expect(r.text.indexOf('(第1/2页)')).assertEqual(-1);
      expect(r.text.indexOf('(第2/2页)')).assertEqual(-1);
      // 清洗不能把正文一起吃掉
      expect(r.text.indexOf('这是第一页的正文') >= 0).assertTrue();
    });

    it('正文容器一条都匹配不上时返回 ok=false，不假装成功返回半章', 0, () => {
      const r: CollectOut = collect(RULE_BAD_SELECTOR);
      expect(r.err).assertEqual('');
      expect(r.ok).assertFalse();
      expect(r.pages).assertEqual(0);
    });

    it('splitTop 不把转义括号、字符类里的括号当成分组', 0, () => {
      // 这一条是清洗规则的底层依赖：旧实现把 \\( 与 [^<(] 里的 ( 计进嵌套深度，
      // 末尾 ## 被并进正则体，最后一个分支永远不匹配 —— 页码清不掉。
      const html: string = '<p id="t">第7章 示例标题 (第1/2页)</p><p id="u">正文A</p>';
      expect(resolveOnce(html, 'id.t@text##第\\d+章[^<(]*\\(第\\d+/\\d+页\\)##'))
        .assertEqual('');
      // && 拼接 / || 回退 / 引号内的 || 不能被切坏
      expect(resolveOnce(html, 'id.u@text##正文A##正文B##')).assertEqual('正文B');
      expect(resolveOnce(html, 'id.nope@text||id.u@text')).assertEqual('正文A');
      expect(resolveOnce(html, 'p[data-x="a||b"]@text||id.u@text')).assertEqual('正文A');
    });
  });
}
