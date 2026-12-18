/**
 * 单元测试共享工具：把规则引擎（minidom.js + rules.js）注入测试进程的 JSVM。
 *
 * ## 为什么单独成文件
 *
 * 规则引擎是纯 JS，三条测试线（基础规则 / 分页 / 缺口）都要先注入同一套
 * `rawfile/minidom.js` + `rawfile/rules.js`。注入逻辑复制三份的话，
 * 一旦 rawfile 同步出问题，三处会各报一遍难懂的错。
 *
 * ## 为什么用 entry_test 而不是 entry
 *
 * 用 `createModuleContext('entry')` 读到的是设备上**已安装主 App** 的 rawfile，
 * 源码改了它不会变（AGENTS.md §2.1b 实测踩过）。测试 HAP 里的 rawfile 副本由
 * `tools/run-tests.sh` 在编译前从 main 同步，所以 `entry_test` 永远和当前源码一致。
 *
 * ## 为什么只注入一次
 *
 * 规则引擎是常驻 JSVM 里的全局对象（`globalThis.RuleEngine`），重复注入会重建
 * `RuleEngine` 并清掉 `java.put` 的会话变量。多组用例共享同一个实例，
 * 行为才和 App 里 / 探针里一致。
 *
 * 注意：注入脚本自身的完成值不是字符串（是对象），`evalScript` 会返回
 * `<not-string>`——这是正常的，只有以 `__ERR__` 开头才是真失败。
 */

import { abilityDelegatorRegistry } from '@kit.TestKit';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import p0jsvm from 'libp0jsvm.so';

let injected: boolean = false;
let injectionError: string = '';

/** 取测试 HAP 自己的模块 Context（不是设备上已安装主 App 的 entry） */
export function testModuleContext(): common.Context {
  return abilityDelegatorRegistry.getAbilityDelegator()
    .getAppContext().getApplicationContext().createModuleContext('entry_test');
}

/** 读测试 HAP rawfile 里的文本文件 */
export async function readRaw(ctx: common.Context, name: string): Promise<string> {
  const data: Uint8Array = await ctx.resourceManager.getRawFileContent(name);
  const dec: util.TextDecoder = util.TextDecoder.create('utf-8');
  return dec.decodeToString(data);
}

/**
 * 注入 minidom.js + rules.js，只注入一次；失败抛出可读错误。
 *
 * 失败信息里带上原始 `__ERR__`，并提示 rawfile 由 run-tests.sh 同步，
 * 避免出现「所有用例都报 RuleEngine is not defined」这种难定位的连锁失败。
 */
export async function ensureEngine(): Promise<void> {
  if (injected) {
    return;
  }
  try {
    const ctx: common.Context = testModuleContext();
    const miniDom: string = await readRaw(ctx, 'minidom.js');
    const r1: string = p0jsvm.evalScript(miniDom);
    if (r1.indexOf('__ERR__') === 0) {
      throw new Error('minidom.js 注入失败: ' + r1);
    }
    const rules: string = await readRaw(ctx, 'rules.js');
    const r2: string = p0jsvm.evalScript(rules);
    if (r2.indexOf('__ERR__') === 0) {
      throw new Error('rules.js 注入失败: ' + r2);
    }
    // 判据不能只看注入脚本的返回值：注入了但全局对象没挂上时，
    // 后面每条用例都会以「RuleEngine is not defined」的形式挂，很难定位根因。
    const kind: string = p0jsvm.evalScript(
      "typeof RuleEngine + '/' + (typeof RuleEngine === 'object' ? typeof RuleEngine.parse : 'none')");
    if (kind !== 'object/function') {
      throw new Error('注入完成但全局引擎不可用: ' + kind);
    }
    injected = true;
  } catch (e) {
    injectionError = (e as Error).message;
    throw new Error('规则引擎初始化失败: ' + injectionError
      + '（测试 HAP 的 rawfile/minidom.js、rawfile/rules.js 由 tools/run-tests.sh 从 main 同步）');
  }
}

export function isEngineReady(): boolean {
  return injected;
}

export function engineFailure(): string {
  return injectionError;
}

/**
 * 在引擎里执行一段脚本，返回 evalScript 的字符串结果。
 *
 * 约定：脚本必须以表达式结尾并返回**字符串**（如 JSON.stringify(...)），
 * 否则 evalScript 会返回 `<not-string>`。
 */
export function evalJs(script: string): string {
  if (!injected) {
    throw new Error('规则引擎未初始化：先 await ensureEngine()');
  }
  return p0jsvm.evalScript(script);
}
