/**
 * 阅读页的常量与路由参数类型。
 *
 * 为什么单独成文件：这些常量被阅读页、朗读会话、预取模块共同引用，
 * 散在页面文件里会让其它模块反向依赖 UI 层。
 */

/** 正文区上内边距（与渲染保持一致） */
export const PAD_TOP: number = 12;
/** 正文区下内边距 */
export const PAD_BOTTOM: number = 8;
/** 章节标题与正文的间距 */
export const TITLE_GAP: number = 16;

export const DOMAIN: number = 0x0F0F;
export const TAG: string = 'Reader';

/**
 * 页码提示的语义。
 *
 * -1 = 末页，-2 = 首页；正数 = 章内字符偏移。
 */
export const HINT_LAST_PAGE: number = -1;
export const HINT_FIRST_PAGE: number = -2;

/**
 * Swiper 翻页动画时长（ms）。
 *
 * 跨章切换时临时置 0：新章是**另一批页面**，让 Swiper 在全新的 children 上
 * 从旧页码滑到新页码会渲染出中间帧（看起来就是闪一下）。
 * 瞬间到位后再恢复动画，用户正常翻页的观感不变。
 */
export const PAGE_ANIM_MS: number = 220;

// ---- 预取（自动 / 手动）----

/** 阅读时自动预取后几章。5 章 ≈ 10 秒内抓完，够翻一阵子又不至于占满 Worker */
export const AUTO_PREFETCH_N: number = 5;
/**
 * 往前预取几章。
 *
 * 只往后抓的时候，「往回滑」需要现连网：正文要白等 1~3 秒才出来，
 * 看起来就是「切章闪屏 + 卡一下」。往前抓 2 章足够覆盖「回看上一章末尾」的习惯。
 */
export const AUTO_PREFETCH_BACK: number = 2;
/** 翻到新章后等一会儿再预取：让当前页先渲染完，别和首屏排版抢 Worker */
export const AUTO_PREFETCH_DELAY_MS: number = 1200;
/** 手动缓存一次最多几百章，避免手滑输入 99999 把 Worker 堵死半天 */
export const CACHE_MAX: number = 500;

/** Reader 页的路由参数 */
export interface ReaderParams {
  bookId: number;
  sourceId: number;
  chapterIndex: number;
}

// ---- 页面间一次性传参（目录跳章 / 换源）----
// 实现在 `common/Signals.ets` 的 `NavSignals`：投递一次，读一次即失效。

