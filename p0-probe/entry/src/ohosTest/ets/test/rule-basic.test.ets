/**
 * 单元测试：规则引擎基础三组（L1 HTML+CSS / L2 JSONPath / L3 @js:）。
 *
 * 从探针 `RuleProbeBasic.runL1/runL2/runL3` 迁入。原来这三组只能在探针台里
 * 点一下、看屏幕、看日志；现在改 `rules.js` / `minidom.js` 一条命令就能回归。
 *
 * ## 三条纪律
 *
 * 1. **完全离线**：样本全部是本地构造的 HTML / JSON，不碰真实站点。
 * 2. **期望值写死**：断言的是具体字段值，不用「输出里包含 PASS 字样」
 *    这种自己判自己的弱断言。
 * 3. **先解析再逐字段断言**：JS 侧把 `runPlan` 的 `fields` 摊平成固定字段
 *    （ArkTS 不支持任意下标访问），ArkTS 侧 `JSON.parse` 后逐字段比。
 */

import { describe, it, expect, beforeAll } from '@ohos/hypium';
import { ensureEngine, evalJs, isEngineReady, engineFailure } from './rule-engine-util';

let initErr: string = '';

/** JS 侧摊平后的 runPlan 结果（缺省字段一律补空串，避免 undefined 参与断言） */
interface PlanOut {
  ok: boolean;
  name: string;
  author: string;
  bookUrl: string;
  bookName: string;
  intro: string;
  lastChapter: string;
  content: string;
  listText: string;
  count: number;
}

/**
 * 跑一次 `RuleEngine.runPlan` 并把 fields 摊平。
 *
 * @param raw       HTML 或 JSON 原文
 * @param planJson  规则 JSON（以 JS 对象字面量形式拼进脚本，与探针一致）
 * @param mode      'html' | 'json'
 * @param varsCode  调用时传入的变量对象源码，如 '{page:1}' / '{}'
 */
function runPlan(raw: string, planJson: string, mode: string, varsCode: string): PlanOut {
  const script: string = '(function(){'
    + 'var plan=' + planJson + ';'
    + 'var raw=' + JSON.stringify(raw) + ';'
    + 'function s(v){return v===undefined||v===null?"":String(v);}'
    + 'try{'
    + 'var r=RuleEngine.runPlan(raw,plan,' + varsCode + ',' + JSON.stringify(mode) + ');'
    + 'var f=r.fields||{};'
    + 'return JSON.stringify({'
    + 'ok:r.ok===true,'
    + 'name:s(f.searchName),'
    + 'author:s(f.searchAuthor),'
    + 'bookUrl:s(f.searchBookUrl),'
    + 'bookName:s(f.bookName),'
    + 'intro:s(f.bookIntro),'
    + 'lastChapter:s(f.lastChapter),'
    + 'content:s(f.content),'
    + 'listText:(f.searchList||[]).join("|"),'
    + 'count:(typeof f.searchCount==="number"?f.searchCount:-1)'
    + '});'
    + '}catch(e){return "__ERR__:"+String((e&&e.message)||e);}'
    + '})()';
  const out: string = evalJs(script);
  if (out.indexOf('__ERR__') === 0) {
    throw new Error('规则脚本执行失败: ' + out);
  }
  return JSON.parse(out) as PlanOut;
}

// ============================ L1 样本（与探针逐字一致） ============================

/** A：列表型（div 嵌套 + 属性取值） */
const HTML_A: string = '<div class="book-list">'
  + '<div class="book-item"><a href="/book/101" title="斗破苍穹">'
  + '<img src="/img/101.jpg"><h3>斗破苍穹</h3></a>'
  + '<span class="author">天蚕土豆</span><p class="intro">三十年河东。</p></div>'
  + '<div class="book-item"><a href="/book/102" title="武动乾坤">'
  + '<img src="/img/102.jpg"><h3>武动乾坤</h3></a>'
  + '<span class="author">天蚕土豆</span><p class="intro">大炎王朝。</p></div>'
  + '</div>';

const PLAN_A: string = '{"searchList":"div.book-item",'
  + '"searchListRule":"h3@text",'
  + '"searchName":"div.book-item@a@h3@text",'
  + '"searchAuthor":"div.book-item@span.author@text",'
  + '"searchBookUrl":"div.book-item@a@href",'
  + '"bookName":"h3@text",'
  + '"bookIntro":"p.intro@text"}';

/** B：表格型（table/tr/td + 多段下钻） */
const HTML_B: string = '<table id="list">'
  + '<tr><td class="name"><a href="/b/2">凡人修仙传</a></td><td class="author">忘语</td></tr>'
  + '<tr><td class="name"><a href="/b/3">遮天</a></td><td class="author">辰东</td></tr>'
  + '</table>';

const PLAN_B: string = '{"searchList":"#list tr",'
  + '"searchListRule":"td.name@a@text",'
  + '"searchName":"td.name@a@text",'
  + '"searchAuthor":"td.author@text",'
  + '"searchBookUrl":"td.name@a@href"}';

/** C：带替换与备选（## 正则剔除广告、|| 兜底、实体解码） */
const HTML_C: string = '<div class="content">'
  + '<p>正文第一段。</p>'
  + '<div class="ad">这是广告，要剔除</div>'
  + '<p>正文第二段&amp;带实体。</p>'
  + '</div>';

/**
 * C 的规则设计（探针注释保留）：
 *   content 用 ## 剔除广告 div —— 验证正则替换；
 *   bookName 前两段故意指向不存在的节点，靠第三段 div.content@p@text 兜底。
 * 注意第三段不能写 div.content@text，否则会把广告文本一起带进来。
 */
const PLAN_C: string = '{"content":"div.content@html##<div class=\\"ad\\">[^<]*</div>##",'
  + '"bookName":"span.nope@text||h3@text||div.content@p@text"}';

// ============================ L2 样本（照搬「消消乐听书」响应结构） ============================

const JSON_L2: string = '{"code":200,"content":{"content":['
  + '{"id":101,"title":"斗破苍穹","author":"天蚕土豆","desc":"三十年河东，三十年河西。",'
  + '"cover":"c1.jpg","newestChapter":"第1章 陨落"},'
  + '{"id":102,"title":"武动乾坤","author":"天蚕土豆","desc":"大炎王朝，天玄大陆。",'
  + '"cover":"c2.jpg","newestChapter":"第2章 崛起"}'
  + ']}}';

const PLAN_L2: string = '{'
  + '"searchList":"@json:$.content.content",'
  + '"searchListRule":"$.title",'
  + '"searchName":"$.content.content[0].title",'
  + '"searchAuthor":"$.content.content[0].author",'
  + '"bookIntro":"$.content.content[0].desc",'
  + '"lastChapter":"$.content.content[0].newestChapter",'
  + '"searchBookUrl":"$.content.content[0].id",'
  + '"bookName":"$.nope||$.content.content[0].title"'
  + '}';

// ============================ L3 样本 ============================

const JSON_L3: string = '{"code":200,"content":{"content":['
  + '{"id":101,"title":"斗破苍穹","author":"天蚕土豆","newestChapter":"第1章 陨落"},'
  + '{"id":102,"title":"武动乾坤","author":"天蚕土豆","newestChapter":"第2章 崛起"}'
  + ']}}';

interface L3Out {
  c1: string;
  c2: string;
  c3: string;
  c4: string;
}

export default function ruleBasicTest() {
  beforeAll(async () => {
    try {
      await ensureEngine();
    } catch (e) {
      initErr = (e as Error).message;
    }
  });

  describe('ruleBasic', () => {
    it('引擎与 rawfile 可用（minidom.js + rules.js 已注入）', 0, () => {
      expect(isEngineReady()).assertTrue();
      expect(engineFailure()).assertEqual('');
      expect(initErr).assertEqual('');
    });

    it('L1-A 列表型：搜索列表、书名、作者、相对 URL、简介都正确', 0, () => {
      const r: PlanOut = runPlan(HTML_A, PLAN_A, 'html', '{page:1}');
      expect(r.ok).assertTrue();
      expect(r.name).assertEqual('斗破苍穹');
      expect(r.author).assertEqual('天蚕土豆');
      expect(r.bookUrl).assertEqual('/book/101');
      expect(r.bookName).assertEqual('斗破苍穹');
      expect(r.intro).assertEqual('三十年河东。');
      // 两条结果、顺序正确（join 成串做一次深比较）
      expect(r.listText).assertEqual('斗破苍穹|武动乾坤');
    });

    it('L1-B 表格型：table/tr/td 多段下钻正确', 0, () => {
      const r: PlanOut = runPlan(HTML_B, PLAN_B, 'html', '{page:1}');
      expect(r.ok).assertTrue();
      expect(r.name).assertEqual('凡人修仙传');
      expect(r.author).assertEqual('忘语');
      expect(r.bookUrl).assertEqual('/b/2');
      expect(r.listText).assertEqual('凡人修仙传|遮天');
    });

    it('L1-C 替换与备选：## 剔除广告、HTML 实体解码、|| 兜底生效', 0, () => {
      const r: PlanOut = runPlan(HTML_C, PLAN_C, 'html', '{page:1}');
      expect(r.ok).assertTrue();
      // 广告 div 被 ## 正则整段剔除
      expect(r.content.indexOf('这是广告')).assertEqual(-1);
      expect(r.content.indexOf('<div class="ad">')).assertEqual(-1);
      // &amp; 实体被解码成 &
      expect(r.content.indexOf('正文第二段&带实体。') >= 0).assertTrue();
      // 前两段选择器都不存在，第三段兜底拿到正文第一段
      expect(r.bookName).assertEqual('正文第一段。');
    });

    it('L2 JSONPath：8 项断言（name/author/intro/lastChapter/bookUrl/兜底/list/count）', 0, () => {
      const r: PlanOut = runPlan(JSON_L2, PLAN_L2, 'json', '{}');
      expect(r.ok).assertTrue();
      expect(r.name).assertEqual('斗破苍穹');
      expect(r.author).assertEqual('天蚕土豆');
      expect(r.intro).assertEqual('三十年河东，三十年河西。');
      expect(r.lastChapter).assertEqual('第1章 陨落');
      // JSON 里的数字 id 会被引擎转成字符串
      expect(r.bookUrl).assertEqual('101');
      expect(r.bookName).assertEqual('斗破苍穹');
      expect(r.listText).assertEqual('斗破苍穹|武动乾坤');
      expect(r.count).assertEqual(2);
    });

    it('L3 @js:：result 传递 / java.put/get / 字符串运算 / 会话变量', 0, () => {
      // 四个用例放在同一段脚本里，保持探针的会话语义：
      // c1 里 java.put('bookId', ...) 的结果由 c4 读回，验证跨规则可见。
      const script: string = `(function(){
        var raw = ${JSON.stringify(JSON_L3)};
        var out = {};
        var p1 = {"searchBookUrl": "$.content.content[0].id@js:java.put('bookId',result); 'https://x.com/book/' + result"};
        out.c1 = RuleEngine.runPlan(raw, p1, {}, "json").fields.searchBookUrl;
        var p2 = {"bookName": "$.content.content[0].title@js:java.put('t',result);java.get('t')"};
        out.c2 = RuleEngine.runPlan(raw, p2, {}, "json").fields.bookName;
        var p3 = {"lastChapter": "$.content.content[0].newestChapter@js:result + '_js'"};
        out.c3 = RuleEngine.runPlan(raw, p3, {}, "json").fields.lastChapter;
        var p4 = {"bookIntro": "@js:'bookId=' + java.get('bookId')"};
        out.c4 = RuleEngine.runPlan(raw, p4, {}, "json").fields.bookIntro;
        return JSON.stringify(out);
      })()`;
      const out: string = evalJs(script);
      if (out.indexOf('__ERR__') === 0) {
        throw new Error('L3 脚本执行失败: ' + out);
      }
      const r: L3Out = JSON.parse(out) as L3Out;
      // result 传递：上一段取值作为 @js: 的 result 可用
      expect(r.c1).assertEqual('https://x.com/book/101');
      // java.put 后立刻 java.get 能读回
      expect(r.c2).assertEqual('斗破苍穹');
      // 字符串运算：result + '_js'
      expect(r.c3).assertEqual('第1章 陨落_js');
      // 会话变量：c4 读到的是 c1 里 put 进去的 bookId
      expect(r.c4).assertEqual('bookId=101');
    });
  });
}
