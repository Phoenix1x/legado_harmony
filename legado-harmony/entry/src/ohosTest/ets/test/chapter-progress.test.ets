/**
 * 单元测试：阅读进度文案（`common/ChapterProgress.ets`）。
 *
 * 四个展示点（详情/书架/菜单/目录）共用同一份拼法，所以这里钉死口径：
 * - 有章号：240 / 600 · 40%
 * - 无当前章号：只显示章名
 * - 章号不单调：退回章名（不显示 240/120 这种怪数）
 * - 只有当前章号、没有末章号：只报到当前章
 */

import { describe, it, expect } from '@ohos/hypium';
import { ChapterProgress } from 'appcore';

export default function chapterProgressTest() {
  describe('ChapterProgress', () => {

    it('正常：实际章号 / 末章号 + 百分比', 0, () => {
      expect(ChapterProgress.line('第240章 风起', 240, 600))
        .assertEqual('读到第 240 / 600 章 · 40%');
      expect(ChapterProgress.line('第1章', 1, 600))
        .assertEqual('读到第 1 / 600 章 · 0%');
      expect(ChapterProgress.line('第600章 大结局', 600, 600))
        .assertEqual('读到第 600 / 600 章 · 100%');
    });

    it('当前章没有章号：只显示章名', 0, () => {
      expect(ChapterProgress.line('上架感言', -1, 600)).assertEqual('读到：上架感言');
      expect(ChapterProgress.line('楔子', -1, 600)).assertEqual('读到：楔子');
    });

    it('章号不单调：退回章名', 0, () => {
      // 分卷后重新从第1章编号时可能读到 240，而末章解析成 120
      expect(ChapterProgress.line('第240章 风起', 240, 120)).assertEqual('读到：第240章 风起');
    });

    it('没有末章号：只报到当前章', 0, () => {
      expect(ChapterProgress.line('第240章 风起', 240, -1)).assertEqual('读到第 240 章');
    });

    it('空章名返回空串', 0, () => {
      expect(ChapterProgress.line('', 240, 600)).assertEqual('');
    });

    it('菜单紧凑章号', 0, () => {
      expect(ChapterProgress.head(240, 600)).assertEqual('240/600');
      expect(ChapterProgress.head(240, -1)).assertEqual('第240章');
      expect(ChapterProgress.head(-1, 600)).assertEqual('');
      expect(ChapterProgress.head(240, 120)).assertEqual('第240章');
    });

    it('进度条比例：有章号按章号，否则用回退值', 0, () => {
      const a: number = ChapterProgress.ratio(240, 600, 0);
      expect(Math.abs(a - 0.4) < 1e-9).assertTrue();
      const b: number = ChapterProgress.ratio(-1, 600, 0.25);
      expect(Math.abs(b - 0.25) < 1e-9).assertTrue();
      // 章号越界（分卷重置/脏数据）：不硬 clamp 成 100%，退回目录位置更接近真实
      expect(ChapterProgress.ratio(700, 600, 0.5)).assertEqual(0.5);
      // 回退值自己也要 clamp
      expect(ChapterProgress.ratio(0, 600, 1.5)).assertEqual(1);
    });
  });
}
