/**
 * 单元测试：编码能力 + P0 语法缺口（从探针 `RuleProbeGaps` 迁入）。
 *
 * 两组都是纯逻辑、离线、确定性：
 *   - 编码：GBK / GB18030 / UTF-8 / Big5 的已知字节 → 已知中文。
 *     中文老站大量用 GBK/GB2312，而 HttpResponse 没有 headers 拿不到 charset，
 *     解码器本身必须可靠。
 *   - P0 缺口：`{{}}` JS 求值、`&&` 顺序拼接、`@get:` 上下文变量、`@@` 默认模式。
 *     这三项来自 docs/rule-compatibility-matrix.md 的 P0 清单，都是 legado 源码里
 *     确认存在的语法，曾经是「真实书源解析不出来」的根因。
 *
 * 编码部分**不需要 JSVM**；P0 部分需要。为了不因 JSVM 环境问题连累编码用例，
 * 编码用例在前、且不依赖 ensureEngine。
 */

import { describe, it, expect, beforeAll } from '@ohos/hypium';
import { util } from '@kit.ArkTS';
import { ensureEngine, evalJs, isEngineReady, engineFailure } from './rule-engine-util';

let initErr: string = '';

interface GapsOut {
  braceVar: string;
  bracePage: string;
  braceExpr: string;
  bracePure: string;
  braceKey: string;
  getRule: string;
  atAt: string;
  andRule: string;
  orRule: string;
  andReplace: string;
}

/** 用已知字节解码，验证 TextDecoder 对某编码真的可用（不是「没抛错」就算过） */
function decodeBytes(enc: string, bytes: number[]): string {
  const arr: Uint8Array = new Uint8Array(bytes);
  const dec: util.TextDecoder = util.TextDecoder.create(enc);
  return dec.decodeToString(arr);
}

function runP0Gaps(): GapsOut {
  const script: string = '(function(){'
    + 'try{'
    + 'var html="<div class=\\"item\\"><span class=\\"a\\">甲</span>'
    + '<span class=\\"b\\">乙</span></div>";'
    + 'var doc=RuleEngine.parse(html);'
    + 'var vars={page:2,key:"关键词"};'
    + 'var out={};'
    + 'out.braceVar=RuleEngine.resolve(doc,"span.a@text",vars);'
    + 'out.bracePage=RuleEngine.evalBraces("{{page}}",vars);'
    + 'out.braceExpr=RuleEngine.evalBraces("{{page+1}}",vars);'
    + 'out.bracePure=RuleEngine.evalBraces("{{1+2}}",vars);'
    + 'out.braceKey=RuleEngine.evalBraces("{{key}}",vars);'
    + 'out.getRule=RuleEngine.resolve(doc,"@get:page",vars);'
    + 'out.atAt=RuleEngine.resolve(doc,"@@span.a@text",vars);'
    + 'out.andRule=RuleEngine.resolve(doc,"span.a@text&&span.b@text",vars);'
    + 'out.orRule=RuleEngine.resolve(doc,"span.zzz@text||span.b@text",vars);'
    + 'out.andReplace=RuleEngine.resolve(doc,"span.a@text&&span.b@text##乙##乙乙",vars);'
    + 'return JSON.stringify(out);'
    + '}catch(e){return "__ERR__:"+String((e&&e.message)||e);}'
    + '})()';
  const out: string = evalJs(script);
  if (out.indexOf('__ERR__') === 0) {
    throw new Error('P0 缺口脚本执行失败: ' + out);
  }
  return JSON.parse(out) as GapsOut;
}

export default function ruleGapsTest() {
  beforeAll(async () => {
    try {
      await ensureEngine();
    } catch (e) {
      initErr = (e as Error).message;
    }
  });

  describe('ruleGaps', () => {
    it('编码：GBK / GB18030 / UTF-8 / Big5 的已知字节都能解出「中文」', 0, () => {
      // 中文 = GBK D6 D0 CE C4；UTF-8 E4 B8 AD E6 96 87；Big5 A4 A4 A4 E5
      expect(decodeBytes('gbk', [0xD6, 0xD0, 0xCE, 0xC4])).assertEqual('中文');
      expect(decodeBytes('gb18030', [0xD6, 0xD0, 0xCE, 0xC4])).assertEqual('中文');
      expect(decodeBytes('utf-8', [0xE4, 0xB8, 0xAD, 0xE6, 0x96, 0x87])).assertEqual('中文');
      expect(decodeBytes('big5', [0xA4, 0xA4, 0xA4, 0xE5])).assertEqual('中文');
    });

    it('引擎与 rawfile 可用（P0 缺口的 JS 侧依赖 JSVM）', 0, () => {
      expect(isEngineReady()).assertTrue();
      expect(engineFailure()).assertEqual('');
      expect(initErr).assertEqual('');
    });

    it('{{}} 求值：简单变量走查表，表达式（page+1 / 1+2）走 JS，中文变量可用', 0, () => {
      const r: GapsOut = runP0Gaps();
      // 普通选择器在带 vars 时不受影响
      expect(r.braceVar).assertEqual('甲');
      // 纯标识符快捷路径：查变量表
      expect(r.bracePage).assertEqual('2');
      // 非纯标识符：必须当 JS 表达式算，变量 page 可见
      expect(r.braceExpr).assertEqual('3');
      expect(r.bracePure).assertEqual('3');
      // 中文变量名（真实书源里 key 就是中文语义）
      expect(r.braceKey).assertEqual('关键词');
    });

    it('@get: 从上下文变量表取值；@@ 前缀是显式默认模式', 0, () => {
      const r: GapsOut = runP0Gaps();
      expect(r.getRule).assertEqual('2');
      expect(r.atAt).assertEqual('甲');
    });

    it('&& 顺序拼接；|| 短路；## 替换作用在拼接后的整体上', 0, () => {
      const r: GapsOut = runP0Gaps();
      expect(r.andRule).assertEqual('甲乙');
      // span.zzz 取不到 → 用第二段；如果没短路会拼出别的结果
      expect(r.orRule).assertEqual('乙');
      // 先拼成「甲乙」再替换「乙」→「乙乙」
      expect(r.andReplace).assertEqual('甲乙乙');
    });
  });
}
