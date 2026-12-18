/**
 * 单元测试：全局状态观察者（`common/Signals.ets`）。
 *
 * ## 为什么要有
 *
 * `Signal` 取代了 AppStorage，页面首次渲染正确、切主题不残留旧值，
 * 全靠两条语义：
 *
 * 1. **`bind` 立即回调当前值** —— 组件 `aboutToAppear` 里订阅完就有正确状态，
 *    不会「先按 0 排一次再跳」（内边距曾经就是这样闪的）。
 * 2. **通知是同步的** —— `set` 返回时订阅者已收到。`ThemeSync.applyTheme`
 *    的「先广播再落盘」依赖这一点，异步的话「深空要点两遍」会复发。
 *
 * `NavSignals` 的一次性语义同理：跳章/换源请求必须读一次就失效，
 * 否则返回上一页会重复跳转。
 */

import { describe, it, expect } from '@ohos/hypium';
import { NavSignals, Signal, darkSignal } from 'appcore';

export default function signalsTest() {
  describe('signal', () => {
    it('bind 立即回调当前值', 0, () => {
      const s: Signal<number> = new Signal<number>(7);
      let got: number = -1;
      s.bind((v: number): void => { got = v; });
      expect(got).assertEqual(7);
    });

    it('set 更新 get 并同步通知', 0, () => {
      const s: Signal<number> = new Signal<number>(1);
      let got: number = -1;
      s.bind((v: number): void => { got = v; });
      s.set(42);
      // 没有 await：同步通知是硬要求
      expect(got).assertEqual(42);
      expect(s.get()).assertEqual(42);
    });

    it('值相同时不重复通知', 0, () => {
      const s: Signal<boolean> = new Signal<boolean>(false);
      let calls: number = 0;
      s.bind((_v: boolean): void => { calls++; });
      expect(calls).assertEqual(1);
      s.set(false);
      expect(calls).assertEqual(1);
      s.set(true);
      expect(calls).assertEqual(2);
    });

    it('unbind 后不再收到，订阅数归零', 0, () => {
      const s: Signal<number> = new Signal<number>(0);
      let calls: number = 0;
      const fn = (v: number): void => { calls++; };
      s.bind(fn);
      s.set(1);
      expect(calls).assertEqual(2);
      s.unbind(fn);
      expect(s.size()).assertEqual(0);
      s.set(2);
      expect(calls).assertEqual(2);
    });

    it('多个订阅者都能收到', 0, () => {
      const s: Signal<number> = new Signal<number>(0);
      let a: number = -1;
      let b: number = -1;
      s.bind((v: number): void => { a = v; });
      s.bind((v: number): void => { b = v; });
      s.set(9);
      expect(a).assertEqual(9);
      expect(b).assertEqual(9);
    });

    it('重复 bind 同一个回调不会重复注册', 0, () => {
      const s: Signal<number> = new Signal<number>(0);
      let calls: number = 0;
      const fn = (v: number): void => { calls++; };
      s.bind(fn);
      s.bind(fn);
      expect(s.size()).assertEqual(1);
      s.set(1);
      expect(calls).assertEqual(2);
    });

    it('darkSignal 是全局单例，写入即广播', 0, () => {
      let got: boolean = false;
      const fn = (v: boolean): void => { got = v; };
      darkSignal.bind(fn);
      darkSignal.set(true);
      expect(got).assertTrue();
      darkSignal.set(false);
      darkSignal.unbind(fn);
      expect(darkSignal.get()).assertFalse();
    });
  });

  describe('navSignals', () => {
    it('跳章请求读一次即失效', 0, () => {
      NavSignals.takePick(1);
      NavSignals.postPick(5, 12);
      expect(NavSignals.takePick(5)).assertEqual(12);
      expect(NavSignals.takePick(5)).assertEqual(-1);
    });

    it('书的 id 不符不返章号，且请求被清掉', 0, () => {
      NavSignals.takePick(1);
      NavSignals.postPick(5, 12);
      expect(NavSignals.takePick(6)).assertEqual(-1);
      expect(NavSignals.takePick(5)).assertEqual(-1);
    });

    it('后到的请求覆盖先到的', 0, () => {
      NavSignals.takePick(1);
      NavSignals.postPick(5, 1);
      NavSignals.postPick(5, 88);
      expect(NavSignals.takePick(5)).assertEqual(88);
    });

    it('换源请求同样的语义（读一次即失效）', 0, () => {
      NavSignals.takeSwitch(1);
      NavSignals.postSwitch(7);
      expect(NavSignals.takeSwitch(7)).assertTrue();
      expect(NavSignals.takeSwitch(7)).assertFalse();
      expect(NavSignals.takeSwitch(8)).assertFalse();
    });
  });
}
