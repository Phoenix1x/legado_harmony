/**
 * 通用 `LazyForEach` 数据源。
 *
 * ## 为什么不用 `ForEach`
 *
 * `ForEach` 会把**全部**子组件建出来。书源 458 条、搜索结果几千条时，
 * 首屏就要构建几千个节点，点一下等好几秒——表现就是「界面假死」。
 * `LazyForEach` 只建视口内的，滚动时按需取 `getData(i)`。
 *
 * ## 为什么要有 `updateAt`
 *
 * 体检时每个源回来一条结果。如果每次都 `reset()` 整个数组，
 * ArkUI 会重建所有可见行、并可能把滚动位置打回顶部；而真正变的只有一行。
 * `updateAt(i)` 只通知「第 i 条变了」，滚动位置和其余行都不动。
 *
 * 注：这里刻意**不**用泛型之外的花样，`IDataSource` 的实现方式与
 * `pages/Toc.ets` 的 `ChapterDataSource` 完全一致（已验证可编译）。
 */
export class ArrayDataSource<T> implements IDataSource {
  private items: T[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): T {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) {
      this.listeners.push(listener);
    }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const i: number = this.listeners.indexOf(listener);
    if (i >= 0) {
      this.listeners.splice(i, 1);
    }
  }

  /** 整表替换（首次加载 / 过滤后重建） */
  reset(list: T[]): void {
    this.items = list.slice();
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDataReloaded();
    }
  }

  /**
   * 追加若干条（边搜边出的主路径）。
   *
   * ⚠️ `onDataAdd(index)` 是**单个下标**的通知，批量追加必须逐个调。
   * 只通知一次的话，ArkUI 只知道「多了一行」，后面的行不会被建出来。
   */
  append(list: T[]): void {
    if (list.length === 0) {
      return;
    }
    const from: number = this.items.length;
    for (let i = 0; i < list.length; i++) {
      this.items.push(list[i]);
    }
    for (let j = 0; j < list.length; j++) {
      for (let i = 0; i < this.listeners.length; i++) {
        this.listeners[i].onDataAdd(from + j);
      }
    }
  }

  /** 单条替换并只通知这一条 */
  updateAt(index: number, value: T): void {
    if (index < 0 || index >= this.items.length) {
      return;
    }
    this.items[index] = value;
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDataChange(index);
    }
  }

  /** 直接改内部元素（配合 `notifyAt` 使用，避免多余的数组拷贝） */
  raw(): T[] {
    return this.items;
  }

  /** 通知第 index 条内容已变（对象被原地修改时用） */
  notifyAt(index: number): void {
    if (index < 0 || index >= this.items.length) {
      return;
    }
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDataChange(index);
    }
  }
}
