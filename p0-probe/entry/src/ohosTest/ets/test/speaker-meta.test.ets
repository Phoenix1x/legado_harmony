/**
 * 单元测试：朗读媒体卡片元数据（`reader/ReaderSpeaker.ets` 的纯函数部分）。
 *
 * ## 为什么要有
 *
 * 锁屏/通知栏媒体卡片不设 duration 时进度条永远是 `--:--`；
 * duration 是「章总字数 ÷ 实测语速」估出来的。这条换算链要钉死：
 * - 章字数 = 各页长度之和（分页在页边界截断段落，但字符守恒）
 * - 时长估算要防 0 字章节、0/负语速（除零）
 */

import { describe, it, expect } from '@ohos/hypium';
import { ReaderSpeaker } from 'appcore';

export default function speakerMetaTest() {
  describe('SpeakerMeta', () => {

    it('章字数=各页之和', 0, () => {
      expect(ReaderSpeaker.chapterChars(['abc', 'de', ''])).assertEqual(5);
    });

    it('空章/空数组→0 字', 0, () => {
      expect(ReaderSpeaker.chapterChars([])).assertEqual(0);
      expect(ReaderSpeaker.chapterChars(['', ''])).assertEqual(0);
    });

    it('按语速折算毫秒', 0, () => {
      // 460 字 ÷ 4.6 字/秒 = 100 秒 = 100000ms
      expect(ReaderSpeaker.estimateDurationMs(460, 4.6)).assertEqual(100000);
    });

    it('0 字→0ms（调用方不设 duration）', 0, () => {
      expect(ReaderSpeaker.estimateDurationMs(0, 4.6)).assertEqual(0);
    });

    it('非法语速按 1 字/秒兜底（防除零/负数）', 0, () => {
      expect(ReaderSpeaker.estimateDurationMs(100, 0)).assertEqual(100000);
      expect(ReaderSpeaker.estimateDurationMs(100, -2)).assertEqual(100000);
    });

    it('正常章节端到端：3000 字 ÷ 4.6 ≈ 652 秒', 0, () => {
      const chars: number = ReaderSpeaker.chapterChars(
        ['a'.repeat(1500), 'b'.repeat(1500)]);
      expect(chars).assertEqual(3000);
      expect(ReaderSpeaker.estimateDurationMs(chars, 4.6)).assertEqual(652174);
    });
  });
}
