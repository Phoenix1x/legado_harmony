/**
 * 单元测试：章节标题解析（`common/ChapterNo.ets`）。
 *
 * ## 为什么钉死这些用例
 *
 * 章号解析是「详情页说第几章」和「正文标题写第几章」能不能对上的唯一依据。
 * 解析错一位，用户看到的进度就错一位；而这类错**不会报错**，只会静默显示
 * 一个看起来合理的数字，很难发现。
 *
 * 覆盖三类真实标题：
 * - 阿拉伯数字：「第123章」「第 45 章」「第12节/回/话」
 * - 中文数字：「第十二章」「第一百二十三章」「第两百章」「第一千零一章」
 * - 不是章号：「楔子」「上架感言」「第一卷」「第3章 第2次重生」
 */

import { describe, it, expect } from '@ohos/hypium';
import { ChapterNo } from 'appcore';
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

export default function chapterNoTest() {
  describe('ChapterNo.parse', () => {

    it('阿拉伯数字章号', 0, () => {
      expect(ChapterNo.parse('第123章 风起')).assertEqual(123);
      expect(ChapterNo.parse('第 45 章')).assertEqual(45);
      expect(ChapterNo.parse('第12节 入门')).assertEqual(12);
      expect(ChapterNo.parse('第7回 夜话')).assertEqual(7);
      expect(ChapterNo.parse('第3话 出发')).assertEqual(3);
    });

    it('中文数字章号', 0, () => {
      expect(ChapterNo.parse('第十二章')).assertEqual(12);
      expect(ChapterNo.parse('第一百二十三章 风起')).assertEqual(123);
      expect(ChapterNo.parse('第两百章')).assertEqual(200);
      expect(ChapterNo.parse('第两百零五章')).assertEqual(205);
      expect(ChapterNo.parse('第一千零一章')).assertEqual(1001);
      expect(ChapterNo.parse('第两百四十章 大结局')).assertEqual(240);
    });

    it('标题里同时有卷名与章号：取章号', 0, () => {
      expect(ChapterNo.parse('第一卷 第1章 陨落')).assertEqual(1);
      expect(ChapterNo.parse('第二卷 第三百章 飞升')).assertEqual(300);
    });

    it('不是章号：楔子/番外/感言/卷名', 0, () => {
      expect(ChapterNo.parse('楔子')).assertEqual(-1);
      expect(ChapterNo.parse('序章')).assertEqual(-1);
      expect(ChapterNo.parse('番外 一')).assertEqual(-1);
      expect(ChapterNo.parse('上架感言')).assertEqual(-1);
      expect(ChapterNo.parse('第一卷 风起')).assertEqual(-1);
      expect(ChapterNo.parse('上卷')).assertEqual(-1);
      expect(ChapterNo.parse('')).assertEqual(-1);
      expect(ChapterNo.parse('   ')).assertEqual(-1);
    });

    it('标题里不是章号的数字不会被误取', 0, () => {
      // 「第3章 第2次重生」应取 3，而不是后面的 2
      expect(ChapterNo.parse('第3章 第2次重生')).assertEqual(3);
      // 没有「章/节/回/话」单位的数字不认
      expect(ChapterNo.parse('2024 年的雪')).assertEqual(-1);
    });
  });

  describe('ChapterNo.isVolume', () => {

    it('空标题是卷名', 0, () => {
      expect(ChapterNo.isVolume('')).assertTrue();
      expect(ChapterNo.isVolume('   ')).assertTrue();
    });

    it('分卷标题', 0, () => {
      expect(ChapterNo.isVolume('第一卷 风起')).assertTrue();
      expect(ChapterNo.isVolume('第2部 帝都')).assertTrue();
      expect(ChapterNo.isVolume('第三篇 山河')).assertTrue();
      expect(ChapterNo.isVolume('上卷')).assertTrue();
      expect(ChapterNo.isVolume('下卷 归途')).assertTrue();
      expect(ChapterNo.isVolume('正文卷')).assertTrue();
      expect(ChapterNo.isVolume('卷一')).assertTrue();
    });

    it('正文/公告不是卷名', 0, () => {
      expect(ChapterNo.isVolume('第一章 风起')).assertFalse();
      expect(ChapterNo.isVolume('第一卷 第1章 陨落')).assertFalse();
      expect(ChapterNo.isVolume('楔子')).assertFalse();
      expect(ChapterNo.isVolume('番外 一')).assertFalse();
      expect(ChapterNo.isVolume('上架感言')).assertFalse();
      expect(ChapterNo.isVolume('请假条')).assertFalse();
      // 以「卷」开头的普通词不能误判
      expect(ChapterNo.isVolume('卷土重来')).assertFalse();
    });
  });

  describe('ChapterNo.lastNo', () => {

    it('末章有章号', 0, () => {
      expect(ChapterNo.lastNo(chapters(['第1章', '第2章', '第600章']))).assertEqual(600);
    });

    it('末章是番外时往前找', 0, () => {
      expect(ChapterNo.lastNo(chapters(['第1章', '第599章', '第600章', '番外 一']))).assertEqual(600);
    });

    it('全书都没有章号', 0, () => {
      expect(ChapterNo.lastNo(chapters(['楔子', '上架感言', '尾声']))).assertEqual(-1);
      expect(ChapterNo.lastNo([])).assertEqual(-1);
    });
  });
}
