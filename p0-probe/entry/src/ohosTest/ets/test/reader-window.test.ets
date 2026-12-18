/**
 * 单元测试：阅读窗口模型（`reader/ReaderWindow.ets`）。
 *
 * ## 为什么这条最该有单元测试
 *
 * 跨章滑动是本项目**最脆**的一块：用户报过「从 A 页滑到上一章的 B 页，
 * 再滑到 A 页，再往后滑就没有了」。
 *
 * 根因是旧设计让槽位同时承担两种语义（邻居的首/末页 vs. 我刚离开的那页），
 * 两者抢同一个格子。现在槽位内容**只由章号决定**，这条不变量必须永远成立。
 *
 * 以前这组断言写在**探针 37** 里，要装 App、点开、跑、再看屏幕。
 * 现在搬进单元测试：一条命令跑完，失败直接报到是哪条断言。
 *
 * ## 不变量（改动时必须守住）
 *
 * 1. 窗口长度恒为「本章页数 + 2」
 * 2. `.index()` 恒为 `pageIndex + 1`（`base()` 恒为 1）
 * 3. 槽位内容只由 `curIndex` 决定：头槽 = 上一章末页，尾槽 = 下一章首页
 * 4. 邻章没备好时，槽位是**提示页**，不是本章副本、也不是空白
 * 5. 邻章就位（只换槽内文本）不改变窗口长度，也不改变已有元素的绝对下标
 */

import { describe, it, expect } from '@ohos/hypium';
import { ReaderWindow, WindowInput, WindowPage, SLOT_HEAD, SLOT_TAIL } from 'appcore';

/** 造一份窗口输入 */
function input(curIndex: number, chapterCount: number, pages: string[],
               prevText: string, nextText: string): WindowInput {
  const inp: WindowInput = new WindowInput();
  inp.curIndex = curIndex;
  inp.chapterCount = chapterCount;
  inp.pages = pages;
  inp.prevText = prevText;
  inp.nextText = nextText;
  inp.curTitle = '第 ' + (curIndex + 1) + ' 章';
  inp.nextTitle = '第 ' + (curIndex + 2) + ' 章';
  return inp;
}

const P5: string[] = ['a0', 'a1', 'a2', 'a3', 'a4'];
const P8: string[] = ['b0', 'b1', 'b2', 'b3', 'b4', 'b5', 'b6', 'b7'];

export default function readerWindowTest() {
  describe('ReaderWindow', () => {

    it('base恒为1', 0, () => {
      expect(ReaderWindow.base()).assertEqual(1);
    });

    it('窗口长度=页数+2', 0, () => {
      const w: WindowPage[] = ReaderWindow.build(input(2, 10, P5, 'PREV', 'NEXT'));
      expect(w.length).assertEqual(P5.length + 2);
      const w8: WindowPage[] = ReaderWindow.build(input(2, 10, P8, 'PREV', 'NEXT'));
      expect(w8.length).assertEqual(P8.length + 2);
    });

    it('下标映射=绝对下标减1就是章内页号', 0, () => {
      expect(ReaderWindow.toChapterIndex(0, 5)).assertEqual(-1);      // 头槽
      expect(ReaderWindow.toChapterIndex(1, 5)).assertEqual(0);       // 本章第 1 页
      expect(ReaderWindow.toChapterIndex(5, 5)).assertEqual(4);       // 本章末页
      expect(ReaderWindow.toChapterIndex(6, 5)).assertEqual(5);       // 尾槽
    });

    it('头槽=上一章末页，尾槽=下一章首页', 0, () => {
      const w: WindowPage[] = ReaderWindow.build(input(2, 10, P5, 'PREV', 'NEXT'));
      expect(w[0].text).assertEqual('PREV');
      expect(w[w.length - 1].text).assertEqual('NEXT');
      // 头槽无标题（它是上一章的末页），尾槽有下一章的标题
      expect(w[0].title).assertEqual('');
      expect(w[w.length - 1].title).assertEqual('第 4 章');
    });

    it('本章首页带当前章标题，其余页无标题', 0, () => {
      const w: WindowPage[] = ReaderWindow.build(input(2, 10, P5, 'PREV', 'NEXT'));
      expect(w[1].title).assertEqual('第 3 章');
      expect(w[2].title).assertEqual('');
    });

    it('邻章没备好→槽位是提示页，不是本章副本', 0, () => {
      const w: WindowPage[] = ReaderWindow.build(input(2, 10, P5, '', ''));
      expect(w[0].placeholder).assertTrue();
      expect(w[0].hint).assertEqual('正在准备上一章');
      expect(w[w.length - 1].placeholder).assertTrue();
      expect(w[w.length - 1].hint).assertEqual('正在加载下一章');
      // 关键：不是本章的副本
      expect(w[0].text).assertEqual('');
      expect(w[w.length - 1].text).assertEqual('');
    });

    it('第一章的头槽提示"已经是第一章"', 0, () => {
      const w: WindowPage[] = ReaderWindow.build(input(0, 10, P5, '', 'NEXT'));
      expect(w[0].hint).assertEqual('已经是第一章');
    });

    it('末章的尾槽提示"已经是最后一章"', 0, () => {
      const w: WindowPage[] = ReaderWindow.build(input(9, 10, P5, 'PREV', ''));
      expect(w[w.length - 1].hint).assertEqual('已经是最后一章');
    });

    it('邻章就位→窗口长度不变、已有元素下标不变', 0, () => {
      const before: WindowPage[] = ReaderWindow.build(input(2, 10, P5, '', ''));
      const after: WindowPage[] = ReaderWindow.build(input(2, 10, P5, 'PREV', 'NEXT'));
      expect(after.length).assertEqual(before.length);
      // 本章各页的 key 不变（只换槽内文本，不波及本章节点）
      for (let i = 1; i < before.length - 1; i++) {
        expect(after[i].key).assertEqual(before[i].key);
      }
      // 槽位的 key 变了（内容变了）
      expect(after[0].key === before[0].key).assertFalse();
      expect(after[after.length - 1].key === before[before.length - 1].key).assertFalse();
    });

    it('槽位key带槽位身份前缀', 0, () => {
      const w: WindowPage[] = ReaderWindow.build(input(2, 10, P5, 'PREV', 'NEXT'));
      expect(w[0].key.indexOf(SLOT_HEAD)).assertEqual(0);
      expect(w[w.length - 1].key.indexOf(SLOT_TAIL)).assertEqual(0);
    });

    it('key含标题：正文不变、标题变了，key也要变', 0, () => {
      const a: WindowInput = input(2, 10, P5, 'PREV', 'NEXT');
      const b: WindowInput = input(2, 10, P5, 'PREV', 'NEXT');
      b.curTitle = '第 3 章（改名）';
      b.nextTitle = '第 4 章（改名）';
      const wa: WindowPage[] = ReaderWindow.build(a);
      const wb: WindowPage[] = ReaderWindow.build(b);
      // 首页正文一样、只有标题不同 → key 必须不同，否则节点不重建（AGENTS §1.6）
      expect(wb[1].key === wa[1].key).assertFalse();
      // 尾槽同理
      expect(wb[wb.length - 1].key === wa[wa.length - 1].key).assertFalse();
    });

    it('往回跨章→尾槽=旧章首页，立即可用', 0, () => {
      // 第 5 章 → 往回到第 4 章：尾槽应该是第 5 章的首页
      const chapterK: string[] = ['k0', 'k1', 'k2', 'k3', 'k4', 'k5', 'k6'];
      const chapterKm1: string[] = ['q0', 'q1', 'q2', 'q3', 'q4', 'q5', 'q6'];
      const step1: WindowPage[] = ReaderWindow.build(input(4, 10, chapterKm1, 'Q', 'k0'));
      expect(step1[step1.length - 1].text).assertEqual('k0');
      expect(step1[step1.length - 1].placeholder).assertFalse();
      // 尾槽标题是**下一章**（第 5 章）的名
      expect(step1[step1.length - 1].title).assertEqual('第 6 章');
    });

    it('往回不丢页：第k→k-1→k→k+1 四步走完槽位都非提示页', 0, () => {
      const chapterK: string[] = ['b7', 'b8', 'b9'];
      const chapterKm1: string[] = ['Q0', 'Q1', 'Q2'];
      const chapterKp1: string[] = ['R0', 'R1', 'R2'];
      // 第 k 章
      const step0: WindowPage[] = ReaderWindow.build(input(5, 10, chapterK, 'b7', 'c0'));
      // 往回到第 k-1 章：尾槽 = 第 k 章首页
      const step1: WindowPage[] = ReaderWindow.build(input(4, 10, chapterKm1, 'Q', 'b7'));
      expect(step1[step1.length - 1].placeholder).assertFalse();
      // 滑回第 k 章：头槽 = 第 k-1 章末页，尾槽 = 第 k+1 章首页
      const step2: WindowPage[] = ReaderWindow.build(input(5, 10, chapterK, 'Q2', 'R0'));
      expect(step2[0].placeholder).assertFalse();
      expect(step2[step2.length - 1].placeholder).assertFalse();
      // 再往后到第 k+1 章：头槽 = 第 k 章末页
      const step3: WindowPage[] = ReaderWindow.build(input(6, 10, chapterKp1, 'b9', 'R1'));
      expect(step3[0].placeholder).assertFalse();
      expect(step3[0].text).assertEqual('b9');
    });

    it('指纹稳定且区分内容', 0, () => {
      expect(ReaderWindow.fnv1a('abc')).assertEqual(ReaderWindow.fnv1a('abc'));
      expect(ReaderWindow.fnv1a('abc') === ReaderWindow.fnv1a('abd')).assertFalse();
      expect(ReaderWindow.fnv1a('') === ReaderWindow.fnv1a('a')).assertFalse();
    });
  });
}
