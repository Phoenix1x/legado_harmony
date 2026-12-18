/**
 * 搜索结果合并（纯逻辑，无 UI 依赖，可单测）。
 *
 * ## 它解决什么问题
 *
 * 多源搜索是「边搜边出」的：每完成一个源就交回一批命中，同一本书可能在几个
 * 源里都命中，界面要把它们合并成一行并标「N 个源」。
 *
 * 旧实现在页面里每次拿到结果就把**全量**重建一遍合并表（`rebuildRows`），
 * 458 个源 × 每次 O(命中数) = 平方级。这里改成**增量**：只处理本批新命中，
 * 并返回「哪些行变了」，页面只更新变化的那几行。
 *
 * ## 为什么单独成文件
 *
 * 合并规则（同名同作者算一本、保留首条作为入库来源、count 累加）是纯函数，
 * 不需要设备就能验证，所以放在这里配 hypium 单测（`search-merge.test.ets`）。
 * 页面只负责把结果接到 `LazyForEach` 上。
 */

import { SearchItem } from '../data/Models';

/** 合并后的一行（界面渲染单位） */
export class MergedBook {
  /** 合并键：书名 + 作者。同时用作 LazyForEach 的 key */
  key: string = '';
  name: string = '';
  author: string = '';
  kind: string = '';
  lastChapter: string = '';
  bookUrl: string = '';
  sourceName: string = '';
  sourceUrl: string = '';
  /** 有几个源命中同一本（≥2 时界面显示标签） */
  count: number = 1;
  /** 首条命中（点行时用它入库；换源页用它拿 bookUrl） */
  item: SearchItem = new SearchItem();
}

/** 一行的变化类型 */
export const CHANGE_ADD: number = 0;
export const CHANGE_UPDATE: number = 1;

/** 「第 index 行变了」 */
export class MergeChange {
  index: number = 0;
  /** CHANGE_ADD = 新行；CHANGE_UPDATE = 已存在但内容变了（count 增加） */
  kind: number = CHANGE_ADD;
}

export class SearchMerger {
  private rowsArr: MergedBook[] = [];
  private byKey: Map<string, number> = new Map<string, number>();

  /** 清空（每次新搜索开始） */
  clear(): void {
    this.rowsArr = [];
    this.byKey = new Map<string, number>();
  }

  size(): number {
    return this.rowsArr.length;
  }

  rows(): MergedBook[] {
    return this.rowsArr;
  }

  private static keyOf(it: SearchItem): string {
    return SearchMerger.safe(it.name) + '|' + SearchMerger.safe(it.author);
  }

  private static safe(s: string): string {
    return s === undefined || s === null ? '' : String(s);
  }

  /**
   * 并入一批命中，返回变动行。
   *
   * 空书名直接丢弃：书源规则失配时会产出 `name=''` 的垃圾行，
   * 它们全都会合并成同一行「佚名」，点进去只能报错。
   */
  add(items: SearchItem[]): MergeChange[] {
    const changes: MergeChange[] = [];
    for (let i = 0; i < items.length; i++) {
      const it: SearchItem = items[i];
      const name: string = SearchMerger.safe(it.name);
      if (name.length === 0) {
        continue;
      }
      const k: string = SearchMerger.keyOf(it);
      const found: number | undefined = this.byKey.get(k);
      if (found === undefined) {
        const r = new MergedBook();
        r.key = k;
        r.name = name;
        r.author = SearchMerger.safe(it.author);
        r.kind = SearchMerger.safe(it.kind);
        r.lastChapter = SearchMerger.safe(it.lastChapter);
        r.bookUrl = SearchMerger.safe(it.bookUrl);
        r.sourceName = SearchMerger.safe(it.sourceName);
        r.sourceUrl = SearchMerger.safe(it.sourceUrl);
        r.count = 1;
        r.item = it;
        this.byKey.set(k, this.rowsArr.length);
        this.rowsArr.push(r);
        const c = new MergeChange();
        c.index = this.rowsArr.length - 1;
        c.kind = CHANGE_ADD;
        changes.push(c);
      } else {
        const row: MergedBook = this.rowsArr[found];
        row.count++;
        // 首条缺什么就用后来的补：很多源的搜索列表不返回分类/最新章
        if (row.kind.length === 0 && SearchMerger.safe(it.kind).length > 0) {
          row.kind = SearchMerger.safe(it.kind);
        }
        if (row.lastChapter.length === 0 && SearchMerger.safe(it.lastChapter).length > 0) {
          row.lastChapter = SearchMerger.safe(it.lastChapter);
        }
        const c = new MergeChange();
        c.index = found;
        c.kind = CHANGE_UPDATE;
        changes.push(c);
      }
    }
    return changes;
  }
}
