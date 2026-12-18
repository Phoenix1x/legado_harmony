/**
 * 单元测试：搜索结果增量合并（`service/SearchMerge.ets`）。
 *
 * ## 为什么必须有
 *
 * 这个类是「多源搜索不卡」的核心：每个源只并进**自己新增的几条**，
 * 页面靠返回的 `MergeChange` 只更新变化的那几行。一旦合并规则写错，
 * 表现是「同一本书出现两行」「N 个源永远显示 1」「点行入库用错源」——
 * 全都不是崩溃，很难从界面上看出来，所以必须在这里钉死。
 *
 * 覆盖的语义：
 * 1. 同名同作者 → 合并成一行，count 累加（决定「N 个源」标签）。
 * 2. 同名不同作者 → 两行（不同作者的同名书很常见）。
 * 3. 空书名 → 丢弃（书源规则失配时会产生 name='' 的垃圾行）。
 * 4. 首条缺分类/最新章 → 用后来的补上（很多源的搜索列表不返回这些）。
 * 5. `MergeChange` 的下标与 `rows()` 对齐（页面靠它 append/notify）。
 * 6. 行序 = 首次出现的顺序（界面不能因为后来的源跳来跳去）。
 */

import { describe, it, expect } from '@ohos/hypium';
import { SearchItem } from 'appcore';
import {
  SearchMerger, MergedBook, MergeChange, CHANGE_ADD, CHANGE_UPDATE
} from 'appcore';

/** 造一条命中 */
function hit(name: string, author: string, sourceName: string = '源A',
             sourceUrl: string = 'https://a.invalid'): SearchItem {
  const it = new SearchItem();
  it.name = name;
  it.author = author;
  it.sourceName = sourceName;
  it.sourceUrl = sourceUrl;
  it.bookUrl = sourceUrl + '/' + name;
  return it;
}

export default function searchMergeTest() {
  describe('searchMerge', () => {
    it('同名同作者合并成一行，count 累加', 0, () => {
      const m = new SearchMerger();
      m.add([hit('斗破苍穹', '天蚕土豆', '源A', 'https://a.invalid')]);
      const ch: MergeChange[] = m.add([hit('斗破苍穹', '天蚕土豆', '源B', 'https://b.invalid')]);
      expect(m.size()).assertEqual(1);
      expect(m.rows()[0].count).assertEqual(2);
      // 第二次不是新增，是更新
      expect(ch.length).assertEqual(1);
      expect(ch[0].kind).assertEqual(CHANGE_UPDATE);
      expect(ch[0].index).assertEqual(0);
    });

    it('同名不同作者是两行', 0, () => {
      const m = new SearchMerger();
      m.add([hit('剑来', '烽火戏诸侯')]);
      m.add([hit('剑来', '另一个人')]);
      expect(m.size()).assertEqual(2);
      expect(m.rows()[0].author).assertEqual('烽火戏诸侯');
      expect(m.rows()[1].author).assertEqual('另一个人');
    });

    it('空书名丢弃', 0, () => {
      const m = new SearchMerger();
      const ch: MergeChange[] = m.add([hit('', ''), hit('空', '')]);
      expect(ch.length).assertEqual(1);
      expect(m.size()).assertEqual(1);
    });

    it('新增行返回 CHANGE_ADD 且下标递增', 0, () => {
      const m = new SearchMerger();
      const c1: MergeChange[] = m.add([hit('A', 'x'), hit('B', 'y')]);
      expect(c1.length).assertEqual(2);
      expect(c1[0].kind).assertEqual(CHANGE_ADD);
      expect(c1[0].index).assertEqual(0);
      expect(c1[1].kind).assertEqual(CHANGE_ADD);
      expect(c1[1].index).assertEqual(1);
    });

    it('首条缺分类/最新章时用后来的补', 0, () => {
      const m = new SearchMerger();
      const a = hit('书', '作者');
      a.kind = '';
      a.lastChapter = '';
      m.add([a]);
      const b = hit('书', '作者', '源B', 'https://b.invalid');
      b.kind = '玄幻';
      b.lastChapter = '第 100 章';
      m.add([b]);
      expect(m.rows()[0].kind).assertEqual('玄幻');
      expect(m.rows()[0].lastChapter).assertEqual('第 100 章');
    });

    it('首条已有分类时不被后来的覆盖', 0, () => {
      const m = new SearchMerger();
      const a = hit('书', '作者');
      a.kind = '仙侠';
      m.add([a]);
      const b = hit('书', '作者', '源B', 'https://b.invalid');
      b.kind = '玄幻';
      m.add([b]);
      expect(m.rows()[0].kind).assertEqual('仙侠');
    });

    it('行序是首次出现顺序（后来补进已有行不打乱顺序）', 0, () => {
      const m = new SearchMerger();
      m.add([hit('A', '1'), hit('B', '1')]);
      m.add([hit('B', '1', '源B', 'https://b.invalid'), hit('C', '1')]);
      expect(m.size()).assertEqual(3);
      expect(m.rows()[0].name).assertEqual('A');
      expect(m.rows()[1].name).assertEqual('B');
      expect(m.rows()[2].name).assertEqual('C');
    });

    it('行对象带首条命中，用于入库', 0, () => {
      const m = new SearchMerger();
      const a = hit('书', '作者', '源A', 'https://a.invalid');
      m.add([a]);
      m.add([hit('书', '作者', '源B', 'https://b.invalid')]);
      expect(m.rows()[0].item.sourceName).assertEqual('源A');
      expect(m.rows()[0].item.bookUrl).assertEqual('https://a.invalid/书');
    });

    it('clear 之后重新计数', 0, () => {
      const m = new SearchMerger();
      m.add([hit('A', '1'), hit('B', '2')]);
      m.clear();
      expect(m.size()).assertEqual(0);
      m.add([hit('A', '1')]);
      expect(m.size()).assertEqual(1);
      expect(m.rows()[0].count).assertEqual(1);
    });

    it('字段缺失的命中不崩（模拟 JSON.parse 缺键）', 0, () => {
      const m = new SearchMerger();
      // 书源规则没命中时，引擎回来的 JSON 里**没有**这个键，
      // 强转成 SearchItem 后取出来就是 undefined（ArkTS 的类默认值不会补上）。
      const raw: SearchItem = JSON.parse('{"name":"有名字"}') as SearchItem;
      const ch: MergeChange[] = m.add([raw]);
      expect(ch.length).assertEqual(1);
      expect(m.rows()[0].author).assertEqual('');
      expect(m.rows()[0].sourceUrl).assertEqual('');
    });
  });
}
