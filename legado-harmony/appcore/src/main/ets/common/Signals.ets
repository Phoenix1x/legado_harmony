/**
 * 全局状态的观察者通道（发布订阅），替代 AppStorage 的键值广播。
 *
 * ## 为什么不用 AppStorage
 *
 * AppStorage 是「字符串键 + 隐式全局」，问题有三个：
 *
 * 1. **键和类型对不上没人管**：`get<number>(K)` 拿到的可能是 string，
 *    错了也只是运行时算出 `NaN`，编译器不拦。
 * 2. **谁在写、谁在读看不见**：页面里只有 `@StorageProp(K)`，跳不到写方；
 *    改了写入点，读方会不会坏全靠记忆（本项目的 V1 / I1 都是这么来的）。
 * 3. **没法单测**：AppStorage 绑定 UI 上下文，纯逻辑单测里读写它等于测框架。
 *
 * 现在的形态：每个状态是一个**具名 Signal**，写方 `set()`，读方 `get()`
 * 或 `bind()`。键不存在了，类型由泛型强制；读写方在 import 里一目了然；
 * `Signal` 本身是纯 TS 类，可以在 hypium 里直接断言。
 *
 * ## 组件怎么接（唯一允许的样板）
 *
 * ```ts
 * @State ui: UiSnapshot = new UiSnapshot();
 * private onDark: SignalListener<boolean> = (v: boolean): void => { this.ui.dark = v; };
 * aboutToAppear(): void { darkSignal.bind(this.onDark); }     // bind 会立即回调当前值
 * aboutToDisappear(): void { darkSignal.unbind(this.onDark); } // 必须注销，否则泄漏
 * ```
 *
 * - `bind` 立即回调当前值 → 首帧就是正确状态，不会「先按 0 排一次再跳」。
 * - 回调是**同步**的：`set` 返回时所有订阅者都已收到，写后立刻读不会拿到旧值。
 * - 只在 `@Entry` 页面里绑；子组件由父页面的 `if (this.ui.dark)` 整棵重建
 *   （见 `ReaderTheme` 的说明），不需要各自订阅。
 */

/** 订阅回调。值变化时同步调用 */
export type SignalListener<T> = (value: T) => void;

/**
 * 一个可订阅的状态槽。
 *
 * 只做三件事：存值、通知、增删订阅者。**同步**通知，值相同时不通知。
 */
export class Signal<T> {
  private value: T;
  private listeners: SignalListener<T>[] = [];

  constructor(initial: T) {
    this.value = initial;
  }

  /** 读当前值。同步，任何上下文可用 */
  get(): T {
    return this.value;
  }

  /** 写并广播。值未变化（`===`）时不通知，避免无谓重建 */
  set(value: T): void {
    if (this.value === value) {
      return;
    }
    this.value = value;
    // 快照：回调里可能有人 subscribe/unsubscribe，遍历原数组会跳项
    const snapshot: SignalListener<T>[] = this.listeners.slice();
    for (let i = 0; i < snapshot.length; i++) {
      snapshot[i](value);
    }
  }

  /** 订阅并**立即回调一次当前值**（组件首帧就拿到正确状态） */
  bind(fn: SignalListener<T>): void {
    if (this.listeners.indexOf(fn) >= 0) {
      return;
    }
    this.listeners.push(fn);
    fn(this.value);
  }

  /** 注销。组件 `aboutToDisappear` 必须调，否则已销毁的实例还会被更新 */
  unbind(fn: SignalListener<T>): void {
    const i: number = this.listeners.indexOf(fn);
    if (i >= 0) {
      this.listeners.splice(i, 1);
    }
  }

  /** 当前订阅者数量（只给单测断言泄漏用） */
  size(): number {
    return this.listeners.length;
  }
}

// ============================ UI 共享快照 ============================

/**
 * 页面上「跟全局走」的那几项，打包成一个对象。
 *
 * 为什么打包：每个页面原本要声明 `appDark / wTop / wBot` 三个 `@State`
 * （书架还要 `winWpx`），四个状态变量各自订阅一次，样板多、容易漏注销。
 * `@State` 修饰的类对象**第一层属性**可观察，所以页面只要一个
 * `@State ui: UiSnapshot`，回调里分别改 `ui.dark / ui.insetTop / ...` 即可，
 * 更新粒度不变（改哪个字段只刷新读那个字段的节点）。
 *
 * 写作方仍是各自具名信号（`darkSignal` / `insetTopSignal` / ...），
 * 不引入「读-改-写」的合并信号——语义分开，谁写什么一目了然。
 */
export class UiSnapshot {
  /** 全局深浅色（= 阅读主题是深空） */
  dark: boolean = false;
  /** 状态栏高度（vp） */
  insetTop: number = 0;
  /** 手势条高度（vp） */
  insetBottom: number = 0;
  /** 主窗口宽度（px）。只有书架用它算列数 */
  winWpx: number = 0;
}

// ============================ 主题 ============================

/**
 * 全局深浅色标记。
 *
 * 唯一写方：`ThemeSync.push()`。页面通过 `UiSnapshot.dark` 消费。
 * 值由「阅读主题是不是深空」决定——深空即全局深色（见 `ThemeSync`）。
 */
export const darkSignal: Signal<boolean> = new Signal<boolean>(false);

// ============================ 沉浸式避让 ============================

/**
 * 状态栏高度（vp）。唯一写方：`Immersive.setup()`。
 *
 * 铺满窗口后没有任何东西替页面避让，页面自己按这个值留顶部内边距。
 */
export const insetTopSignal: Signal<number> = new Signal<number>(0);

/** 底部手势条高度（vp）。唯一写方：`Immersive.setup()` */
export const insetBottomSignal: Signal<number> = new Signal<number>(0);

// ============================ 窗口 ============================

/**
 * 主窗口宽度（**px**）。唯一写方：`EntryAbility` 的 `windowSizeChange`。
 *
 * 存 px 而不是 vp：Ability 里没有 `px2vp`（那是 UI 上下文的全局函数），
 * 页面读出来自己换算一次即可。折叠/展开、分屏、旋转都会更新这个值。
 */
export const winWpxSignal: Signal<number> = new Signal<number>(0);

// ============================ 前后台 ============================

/**
 * App 是否在后台。唯一写方：`EntryAbility.onBackground/onForeground`。
 *
 * ## 为什么后台要停掉预取
 *
 * 官方《长时任务约束与限制》：
 * 「若运行长时任务的进程后台负载持续高于所申请类型的典型负载，
 * 系统会对应用进行管控，即应用退至后台会被挂起或终止。」
 *
 * 我们申请的是 AUDIO_PLAYBACK（音频播放），而预取干的是**下载 + 解析**
 * （抓章节正文、跑 JSVM 规则引擎），既不属于音频播放，负载也远高于
 * 「音频播放」的典型水平。后台朗读时又跑预取，等于告诉系统「你申请的是放音，
 * 实际在干别的」，于是长时任务被收走——真机上表现为「后台读着读着就停了」。
 */
export const inBackgroundSignal: Signal<boolean> = new Signal<boolean>(false);

// ============================ 页面间传参 ============================

/** 目录跳章请求的有效期。超过视为陈旧，丢弃 */
export const PICK_TTL_MS: number = 5000;
/** 换源请求的有效期。换源要抓目录，留足时间 */
export const SWITCH_TTL_MS: number = 60000;

/**
 * 页面间的一次性传参（目录跳章 / 换源）。
 *
 * 为什么不用 `router.back(params)`：返回上一页时不能带参数。
 * 以前写成 AppStorage 的三个键（bookId + chapter + 时间戳），现在收进一个类：
 * 写方 `postPick/postSwitch`，读方 `takePick/takeSwitch`，**读一次即失效**，
 * 再配合 TTL 防止很久以前的残留请求误触发。
 */
export class NavSignals {
  private static pickBook: number = 0;
  private static pickChapter: number = -1;
  private static pickAt: number = 0;
  private static switchBook: number = 0;
  private static switchAt: number = 0;

  /** 目录页选中某章：投递一个跳章请求，然后 `router.back()` */
  static postPick(bookId: number, chapter: number): void {
    NavSignals.pickBook = bookId;
    NavSignals.pickChapter = chapter;
    NavSignals.pickAt = Date.now();
  }

  /**
   * 阅读页取走跳章请求。**无论是否有效，取一次就清掉**。
   *
   * @param bookId 当前阅读页的书本 id（不同书之间的请求互不消费）
   * @returns 目标章号；-1 = 没有请求 / 已过期 / 不是这本书
   */
  static takePick(bookId: number): number {
    const at: number = NavSignals.pickAt;
    const book: number = NavSignals.pickBook;
    const chapter: number = NavSignals.pickChapter;
    NavSignals.pickAt = 0;
    if (at <= 0 || book !== bookId) {
      return -1;
    }
    if (Date.now() - at > PICK_TTL_MS) {
      return -1;
    }
    return chapter;
  }

  /** 换源页切换成功：投递一个「重新读库」请求，然后返回阅读页/详情页 */
  static postSwitch(bookId: number): void {
    NavSignals.switchBook = bookId;
    NavSignals.switchAt = Date.now();
  }

  /**
   * 阅读页取走换源请求。**取一次就清掉**。
   *
   * @param bookId 当前阅读页的书本 id
   * @returns true = 本书刚换过源，需要重读目录/进度
   */
  static takeSwitch(bookId: number): boolean {
    const at: number = NavSignals.switchAt;
    const book: number = NavSignals.switchBook;
    NavSignals.switchAt = 0;
    if (at <= 0 || book !== bookId) {
      return false;
    }
    return Date.now() - at <= SWITCH_TTL_MS;
  }
}
