/**
 * 单元测试：目录的可读序列（`common/ChapterIndex.ets`）。
 *
 * 阅读页以后只面对「可读序列」，所有跨章 ±1 逻辑不变；DB 行号与可读下标
 * 的换算必须严格可逆。这里钉死：
 * - 卷名被剔掉、可读下标连续；
 * - 两个映射往返一致；
 * - 历史进度落在卷名时，能落到后面第一个可读章；
 * - 安全阀：全书没有章号时不做卷名过滤。
 */

import { describe, it, expect } from '@ohos/hypium';
import { ChapterIndex } from 'appcore';
import { Chapter } from 'appcore';

function chapters(names: string[]): Chapter[] {
  const out: Chapter[] = [];
  for (let i = 0; i < names.length; i++) {
    const c: Chapter = new Chapter();
    c.index = i;
    c.name = names[i];
    out.push(c);
  }
  return out;
}

export default function chapterIndexTest() {
  describe('ChapterIndex', () => {

    it('卷名被剔除，可读下标连续', 0, () => {
      const ci: ChapterIndex = ChapterIndex.build(
        chapters(['第一卷 风起', '第1章 陨落', '第2章 记忆', '第二卷 帝都', '第3章 宗门']));
      expect(ci.all.length).assertEqual(5);
      expect(ci.readable.length).assertEqual(3);
      expect(ci.readable[0].name).assertEqual('第1章 陨落');
      expect(ci.readable[1].name).assertEqual('第2章 记忆');
      expect(ci.readable[2].name).assertEqual('第3章 宗门');
      // DB 行号 0/3 是卷名
      expect(ci.readableOf(0)).assertEqual(-1);
      expect(ci.readableOf(1)).assertEqual(0);
      expect(ci.readableOf(2)).assertEqual(1);
      expect(ci.readableOf(3)).assertEqual(-1);
      expect(ci.readableOf(4)).assertEqual(2);
    });

    it('DB 行号与可读下标往返一致', 0, () => {
      const ci: ChapterIndex = ChapterIndex.build(
        chapters(['第1章', '上卷', '第2章', '第3章', '正文卷', '第4章']));
      for (let i = 0; i < ci.readable.length; i++) {
        const db: number = ci.dbOf(i);
        expect(db >= 0).assertTrue();
        expect(ci.readableOf(db)).assertEqual(i);
      }
    });

    it('空标题行按卷名剔除', 0, () => {
      const ci: ChapterIndex = ChapterIndex.build(chapters(['第1章', '', '第2章']));
      expect(ci.readable.length).assertEqual(2);
      expect(ci.readableOf(1)).assertEqual(-1);
    });

    it('历史进度落在卷名：落到后面第一个可读章', 0, () => {
      const ci: ChapterIndex = ChapterIndex.build(
        chapters(['第1章', '第二卷 帝都', '第2章', '第3章']));
      // 行号 1 是卷名 → 应落到行号 2（可读下标 1）
      expect(ci.firstReadableAtOrAfter(1)).assertEqual(1);
      // 行号 0 本身可读 → 返回自己
      expect(ci.firstReadableAtOrAfter(0)).assertEqual(0);
      // 越界 → -1
      expect(ci.firstReadableAtOrAfter(99)).assertEqual(-1);
    });

    it('安全阀：全书没有章号时不过滤', 0, () => {
      // 标题是卷名格式，但整本一个章号都没有 —— 不能把全书标成不可读
      const ci: ChapterIndex = ChapterIndex.build(chapters(['第一卷', '上卷 风起']));
      expect(ci.readable.length).assertEqual(2);
      expect(ci.readableOf(0)).assertEqual(0);
      expect(ci.readableOf(1)).assertEqual(1);
    });

    it('空目录不崩', 0, () => {
      const ci: ChapterIndex = ChapterIndex.build([]);
      expect(ci.all.length).assertEqual(0);
      expect(ci.readable.length).assertEqual(0);
      expect(ci.readableOf(0)).assertEqual(-1);
      expect(ci.dbOf(0)).assertEqual(-1);
    });
  });
}
