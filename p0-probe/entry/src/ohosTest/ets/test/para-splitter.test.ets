/**
 * 单元测试：朗读段落切分（`reader/ParaSplitter.ets`）。
 *
 * ## 为什么重要
 *
 * 朗读是**按段落**推进的：一次 `speak` 念一段，念完才推进一次高亮。
 * 所以段落切分错了 = 高亮跳到别的地方，或者一段太长引擎超时。
 *
 * 切分规则：
 * - 一行 = 一段（按换行切）
 * - 单段上限 `MAX_PARA`（220 字），超了按句读硬切
 * - 空白行不产出段
 */

import { describe, it, expect } from '@ohos/hypium';
import { ParaSplitter, ParaRange, MAX_PARA } from 'appcore';

export default function paraSplitterTest() {
  describe('ParaSplitter', () => {

    it('空文本→没有段', 0, () => {
      expect(ParaSplitter.split('').length).assertEqual(0);
    });

    it('单行→一段', 0, () => {
      const r: ParaRange[] = ParaSplitter.split('你好');
      expect(r.length).assertEqual(1);
      expect(r[0].start).assertEqual(0);
      expect(r[0].end).assertEqual(2);
    });

    it('三行→三段，顺序连贯', 0, () => {
      const text: string = '第一行\n第二行\n第三行';
      const r: ParaRange[] = ParaSplitter.split(text);
      expect(r.length).assertEqual(3);
      expect(r[0].end).assertEqual(3);
      expect(r[1].start).assertEqual(4);
      expect(r[2].end).assertEqual(text.length);
    });

    it('空白行不产出段', 0, () => {
      const r: ParaRange[] = ParaSplitter.split('甲\n\n\n乙');
      expect(r.length).assertEqual(2);
    });

    it('段长不超过上限', 0, () => {
      const long: string = '甲'.repeat(MAX_PARA * 3);
      const r: ParaRange[] = ParaSplitter.split(long);
      expect(r.length).assertLarger(1);
      for (let i = 0; i < r.length; i++) {
        expect(r[i].end - r[i].start).assertLessOrEqual(MAX_PARA + 1);
      }
    });

    it('超长行在句读处切开', 0, () => {
      // 三个长句，每句 100 字
      const s: string = '甲'.repeat(100) + '。' + '乙'.repeat(100) + '。' + '丙'.repeat(100) + '。';
      const r: ParaRange[] = ParaSplitter.split(s);
      expect(r.length).assertLarger(1);
      // 切点应该落在句号附近：第一段应该含第一个句号
      expect(s.substring(r[0].start, r[0].end).indexOf('。') >= 0).assertTrue();
    });

    it('段落区间不重叠且首尾相接', 0, () => {
      const text: string = '甲甲甲\n乙乙乙\n丙丙丙';
      const r: ParaRange[] = ParaSplitter.split(text);
      for (let i = 1; i < r.length; i++) {
        expect(r[i].start).assertEqual(r[i - 1].end + 1);
      }
    });

    it('空白字符判定', 0, () => {
      expect(ParaSplitter.isSpaceChar(' ')).assertTrue();
      expect(ParaSplitter.isSpaceChar('\t')).assertTrue();
      expect(ParaSplitter.isSpaceChar('甲')).assertFalse();
    });
  });
}
