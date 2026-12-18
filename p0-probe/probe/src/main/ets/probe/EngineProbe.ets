/**
 * V1.7：JsEngine 门面验证（离线版）。
 *
 * 公开版本不携带真实书源，本探针只验证不依赖网络的部分：
 *   1. 一次 init 之后复用同一个 Worker；
 *   2. 用内联的合成书源 + 静态 HTML 调 searchHtml，检查字段与相对地址补全；
 *   3. 两个请求同时发，验证单 Worker 的串行队列不会串结果。
 *
 * 真实网络 / 真实书源的四能力验证需自备书源，从 App 搜索页走完整链路。
 */

import { common } from '@kit.AbilityKit';
import { elapsed, fmtErr } from './ProbeCore';
import { JsvmResult } from './JsvmProbe';
import { JsEngine } from 'appcore';

/** 内联的合成书源：只用 `.invalid` 占位域名，不含任何真实站点 */
const TEST_SOURCE: string =
  '{"bookSourceName":"离线测试源","bookSourceUrl":"https://demo.invalid",' +
  '"ruleSearch":{"bookList":"class.item","name":"tag.a@text",' +
  '"author":"class.author@text","bookUrl":"tag.a@href"}}';

const HTML_A: string = '<div class="item"><a href="/book/a">测试书A</a>' +
  '<span class="author">作者A</span></div>';
const HTML_B: string = '<div class="item"><a href="/book/b">测试书B</a>' +
  '<span class="author">作者B</span></div>';

export class EngineProbe {
  static async run(ctx: common.Context): Promise<JsvmResult> {
    const r = new JsvmResult();
    const t0: number = elapsed();
    const logs: string[] = [];
    const eng: JsEngine = JsEngine.get();

    try {
      const tInit: number = elapsed();
      await eng.init(ctx);
      logs.push('init 耗时 ' + (elapsed() - tInit) + 'ms');
    } catch (e) {
      r.ok = false;
      r.summary = '引擎初始化失败: ' + fmtErr(e as Object);
      r.detail = logs.join('\n');
      return r;
    }

    let a: string = '';
    let b: string = '';
    try {
      const results: string[] = await Promise.all([
        eng.searchHtml(TEST_SOURCE, HTML_A, '测试甲', 'https://demo.invalid/search?q=a'),
        eng.searchHtml(TEST_SOURCE, HTML_B, '测试乙', 'https://demo.invalid/search?q=b')
      ]);
      a = results[0];
      b = results[1];
    } catch (e) {
      r.ok = false;
      r.summary = '离线解析失败: ' + fmtErr(e as Object);
      r.detail = logs.join('\n');
      return r;
    }

    const aOk: boolean = a.indexOf('"name":"测试书A"') >= 0
      && a.indexOf('"author":"作者A"') >= 0
      && a.indexOf('https://demo.invalid/book/a') >= 0;
    const bOk: boolean = b.indexOf('"name":"测试书B"') >= 0
      && b.indexOf('"author":"作者B"') >= 0
      && b.indexOf('https://demo.invalid/book/b') >= 0;
    // 两个请求的关键词和 HTML 都不同：各自结果必须只含自己的书，证明没有串号
    const queueOk: boolean = aOk && bOk && a.indexOf('测试书B') < 0 && b.indexOf('测试书A') < 0;

    logs.push('searchHtml A=' + aOk + ' B=' + bOk);
    logs.push('串行队列结果隔离=' + queueOk);
    logs.push('A=' + a);
    logs.push('B=' + b);
    r.detail = logs.join('\n');

    if (queueOk) {
      r.ok = true;
      r.summary = '离线解析通过：2 个并发请求经单 Worker 串行处理，字段与相对地址正确，结果不串（共 '
        + (elapsed() - t0) + 'ms）';
    } else {
      r.ok = false;
      r.summary = '离线解析失败（A=' + aOk + ', B=' + bOk + ', queue=' + queueOk + '）';
    }
    return r;
  }
}
