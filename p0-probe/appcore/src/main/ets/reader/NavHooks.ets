/**
 * 导航层需要页面的哪些能力（回调契约）。
 *
 * ## 为什么单独成文件
 *
 * `NavHooks` 是**纯契约**：没有行为，只有回调。它被两个模块共用——
 * `reader/ReaderNavigator.ets`（装章 / 翻页 / 跨章接力）和
 * `reader/ReaderFetch.ets`（重抓本章 / 预取 / 手动缓存）。
 * 放在 `ReaderNavigator.ets` 里的话，后者 import 导航器就会形成
 * **循环依赖**（导航器又要 import 抓取器），所以拆出来。
 *
 * ## 用法
 *
 * 全是回调，页面用 lambda 绑定（lambda 捕获组件的 `this`）：
 *
 * ```ts
 * const hooks: NavHooks = new NavHooks();
 * hooks.pages = (): string[] => this.pages;
 * hooks.setLoading = (b: boolean): void => { this.loading = b; };
 * ```
 *
 * 默认值一律是「什么都不做」，所以不绑的钩子不会炸。
 */

import { common } from '@kit.AbilityKit';
import { BookSource, Chapter } from '../data/Models';
import { PrefsSnapshot } from '../common/ReaderPrefs';

export class NavHooks {
  // ---- 读页面状态 ----
  /** 当前书源 */
  source: () => BookSource | undefined = (): BookSource | undefined => undefined;
  /** 当前书源 id */
  sourceId: () => number = (): number => 0;
  /** 目录 */
  chapters: () => Chapter[] = (): Chapter[] => [];
  /** 当前章号 */
  curIndex: () => number = (): number => 0;
  /** 当前页号（章内） */
  pageIndex: () => number = (): number => 0;
  /** 本章分好的页 */
  pages: () => string[] = (): string[] => [];
  /** 当前书 id */
  bookId: () => number = (): number => 0;
  /** 页面是否正忙（预取要给它让路） */
  loading: () => boolean = (): boolean => false;
  /** 是否正在朗读 */
  speaking: () => boolean = (): boolean => false;
  /** 某一章的标题 */
  titleOf: (idx: number) => string = (_i: number): string => '';
  /** 进页时请求的页码提示；正数表示章内字符偏移 */
  pageHint: () => number = (): number => 0;
  /**
   * 进页时路由带来的**目录行号**（DB idx）。-1 = 没指定。
   *
   * 阅读页内部只认「可读序列下标」（卷名/空标题被剔除），所以路由参数
   * 必须先经 `ChapterIndex.readableOf` 换算一次。这里只负责把原始值递进来。
   */
  pendingDbIndex: () => number = (): number => -1;
  /** 页脚要显示的 Swiper 绝对下标。-1 = 跟随当前页 */
  setFootTarget: (t: number) => void = (_t: number): void => {};
  /** 窗口头槽（上一章末页）。空串 = 还没备好 */
  headSlot: () => string = (): string => '';
  /** 窗口尾槽（下一章首页）。空串 = 还没备好 */
  tailSlot: () => string = (): string => '';
  /** 应用的 Ability 上下文（数据库、引擎初始化要用） */
  ctx: () => common.UIAbilityContext = (): common.UIAbilityContext => {
    throw new Error('NavHooks.ctx 未绑定');
  };

  // ---- 写页面状态 ----
  setLoading: (b: boolean) => void = (_b: boolean): void => {};
  setLoadingText: (s: string) => void = (_s: string): void => {};
  setErrMsg: (s: string) => void = (_s: string): void => {};
  setNotice: (s: string) => void = (_s: string): void => {};
  setContent: (s: string) => void = (_s: string): void => {};
  setCurIndex: (i: number) => void = (_i: number): void => {};
  setPageIndex: (i: number) => void = (_i: number): void => {};
  setPages: (p: string[]) => void = (_p: string[]): void => {};
  setSource: (s: BookSource | undefined) => void = (_s: BookSource | undefined): void => {};
  setSourceId: (id: number) => void = (_id: number): void => {};
  setChapters: (c: Chapter[]) => void = (_c: Chapter[]): void => {};
  setPageHint: (n: number) => void = (_n: number): void => {};
  /** 把偏好快照套到页面的排版参数上 */
  applyPrefs: (snap: PrefsSnapshot) => void = (_s: PrefsSnapshot): void => {};
  /** 窗口头槽（上一章末页） */
  setHeadSlot: (s: string) => void = (_s: string): void => {};
  /** 窗口尾槽（下一章首页） */
  setTailSlot: (s: string) => void = (_s: string): void => {};
  /** 尾槽（下一章首页）的标题 */
  setNextTitle: (s: string) => void = (_s: string): void => {};

  // ---- 朗读翻页标记（防程序性翻页被 onChange 覆盖）----
  /** 朗读是否正等着翻到某一页 */
  speakerHasAutoPage: () => boolean = (): boolean => false;
  /** 收到的章内页号是不是朗读要的那一页。是则收掉标记并返回 true */
  speakerConsumeAutoPage: (k: number) => boolean = (_k: number): boolean => false;

  // ---- 需要页面配合的动作 ----
  /**
   * 暂停朗读（换章前调）。朗读中则暂停并把当前段作废；暂停/空闲态不动。
   * 不能用「toggle」语义——暂停态下 toggle 会变成恢复朗读。
   */
  pauseSpeaking: () => void = (): void => {};
  /** 收掉朗读的翻页标记（换章是强制定位，不该被未兑现的标记挡住） */
  clearAutoPage: () => void = (): void => {};
  /** 收起菜单弹窗 */
  closeSheet: () => void = (): void => {};
  /**
   * 把 Swiper 强制挪到窗口的某个下标（无动画）。
   *
   * 跨章接力时用户停在槽位上（下标 0 或 N+1），而换章后新章的目标页
   * 可能在**同一个绝对下标**（`pageIndex + 1` 换章前后值相同）——
   * 此时 `.index()` 属性没变化，ArkUI 不会重新定位，Swiper 会继续停在
   * 槽位那一格，出现「正文是上一章/下一章、页脚却是新章第 1 页」的错位。
   * 换章成功后调用它，把位置拉回 `pageIndex + 1`。
   */
  resetSwiper: (index: number) => void = (_i: number): void => {};
}
