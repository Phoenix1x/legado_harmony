/**
 * 单元测试：页脚位置与文案（`reader/ReaderFoot.ets`）。
 *
 * ## 为什么要有
 *
 * 页脚是**按 Swiper 的目标下标**算的（`onAnimationStart` 给的 `targetIndex`），
 * 而不是当前页 —— 这样章名在滑动**开始**时就换，比动画结束早约 470ms。
 *
 * 但这也意味着「目标下标 → 屏幕上是哪一章哪一页」这套换算很容易错，
 * 而且错了很难看出来（页脚会写上一章的章名，用户不一定立刻发现）。
 * 所以要钉死：
 * - 头槽 → 上一章「末页」
 * - 尾槽 → 下一章「首页」
 * - 章内页 → 「k/N」
 */

import { describe, it, expect } from '@ohos/hypium';
import { ReaderFoot, FootPos } from 'appcore';
import { Chapter } from 'appcore';

/** 造一份章名表 */
function chapters(n: number): Chapter[] {
  const out: Chapter[] = [];
  for (let i = 0; i < n; i++) {
    const c: Chapter = new Chapter();
    c.index = i;
    c.name = '第' + (i + 1) + '章';
    out.push(c);
  }
  return out;
}

export default function readerFootTest() {
  describe('ReaderFoot', () => {

    it('跟随当前页：绝对下标=页号+1', 0, () => {
      // 当前第 3 页（0 基 2），本章 10 页
      const p: FootPos = ReaderFoot.pos(-1, 2, 2, 10);
      expect(p.chapter).assertEqual(2);
      expect(p.page).assertEqual(3);
      expect(p.count).assertEqual(10);
    });

    it('头槽→上一章末页', 0, () => {
      const p: FootPos = ReaderFoot.pos(0, 2, 0, 10);
      expect(p.chapter).assertEqual(1);
      expect(p.count).assertEqual(0);
      expect(ReaderFoot.pageText(p)).assertEqual('末页');
    });

    it('尾槽→下一章首页', 0, () => {
      const p: FootPos = ReaderFoot.pos(11, 2, 9, 10);
      expect(p.chapter).assertEqual(3);
      expect(p.count).assertEqual(0);
      expect(ReaderFoot.pageText(p)).assertEqual('首页');
    });

    it('章内页→k/N', 0, () => {
      const p: FootPos = ReaderFoot.pos(5, 2, 4, 10);
      expect(p.chapter).assertEqual(2);
      expect(ReaderFoot.pageText(p)).assertEqual('5/10');
    });

    it('整行文案含章名与页码', 0, () => {
      const line: string = ReaderFoot.line(-1, 2, 2, 10, chapters(5), '兜底');
      expect(line).assertEqual('第3章  ·  3/10');
    });

    it('整行文案：跨章时用目标章的章名', 0, () => {
      // 目标下标是尾槽 → 下一章（index 3 → 第4章）的名字
      const line: string = ReaderFoot.line(11, 2, 9, 10, chapters(5), '兜底');
      expect(line.indexOf('第4章') >= 0).assertTrue();
      expect(line.indexOf('首页') >= 0).assertTrue();
    });

    it('目标章号越界→用兜底文案', 0, () => {
      const line: string = ReaderFoot.line(11, 2, 9, 10, chapters(2), '兜底');
      expect(line).assertEqual('兜底  ·  首页');
    });

    it('章名为空时只显示页码', 0, () => {
      // 目标章**在表里但名字是空串** → 不拼章名，只显示页码。
      // （fallback 只在目标章号**越界**时才用，那是另一条测试）
      const cs: Chapter[] = chapters(5);
      cs[2].name = '';
      const line: string = ReaderFoot.line(-1, 2, 2, 10, cs, '兜底');
      expect(line).assertEqual('3/10');
    });
  });
}
