/**
 * 实体模型。
 *
 * 全部用 class + 默认值，方便 `JSON.parse` 后直接强转访问字段
 * （ArkTS 的结构类型允许这样用）。
 *
 * 字段名刻意与 legado 书源规则里的名字对齐（name/author/bookUrl/…），
 * 这样 `RuleEngine.runList` 的输出可以零转换直接落库。
 */

/** 书源（规则是 JSON 字符串，原样喂给引擎） */
export class BookSource {
  id: number = 0;
  name: string = '';
  url: string = '';
  /** 搜索 URL 模板，含 {{key}}。缺了它搜索会拿到 undefined 去发请求 */
  searchUrl: string = '';
  /** 发现页分类列表（文本 / JSON / @js: 三种形态） */
  exploreUrl: string = '';
  ruleSearch: string = '';
  ruleBookInfo: string = '';
  ruleToc: string = '';
  ruleContent: string = '';
  /**
   * 自定义请求头，JSON 文本（`{"Referer":"..."}`）。
   * 真实书源里约 1/3 带它；没有它站点会 403 或返回空页。
   * 含 `@js:` / `<js>` 的动态 header 暂不执行（ArkTS 侧求值不了），按空处理。
   */
  header: string = '';
  enabled: boolean = true;
}

/**
 * 书源的**轻量视图**：只带列表页要显示/判断的字段。
 *
 * ## 为什么需要它
 *
 * `book_source` 表里 4 个 rule_* 列存的是整段规则 JSON，一个真实书源 2~8 KB。
 * 458 个源一起 `SELECT *` 就是 1~3 MB 的字符串，要穿过 native → ArkTS 再
 * 逐个拼成对象——书源管理页「进去先白一下」就是这一步。
 *
 * 列表页其实只需要「名字 / 域名 / 开没开 / 能不能搜 / 有没有发现页」，
 * 这几个都能在 SQL 里算出来，规则正文等用户真的点「体检」或搜索时再查。
 */
export class SourceBrief {
  id: number = 0;
  name: string = '';
  url: string = '';
  enabled: boolean = true;
  /** search_url 非空（能不能搜） */
  searchable: boolean = false;
  /** explore_url 非空（有没有发现页） */
  hasExplore: boolean = false;
}

/** 搜索结果条目 */
export class SearchItem {
  name: string = '';
  author: string = '';
  bookUrl: string = '';
  coverUrl: string = '';
  intro: string = '';
  kind: string = '';
  lastChapter: string = '';
  wordCount: string = '';

  /** 来自哪个书源，运行时填 */
  sourceUrl: string = '';
  sourceName: string = '';
}

/** 详情页信息 */
export class BookInfo {
  name: string = '';
  author: string = '';
  kind: string = '';
  coverUrl: string = '';
  intro: string = '';
  tocUrl: string = '';
  lastChapter: string = '';
}

/** 章节 */
export class Chapter {
  index: number = 0;
  name: string = '';
  url: string = '';
}

/** 书架上的书（库里的一行 + 进度） */
export class ShelfBook {
  id: number = 0;
  sourceId: number = 0;
  name: string = '';
  author: string = '';
  coverUrl: string = '';
  bookUrl: string = '';
  tocUrl: string = '';
  totalChapter: number = 0;
  chapterIndex: number = 0;
  charOffset: number = 0;
  /** 分类/状态，详情页展示用（书源里 kind 规则拿到的原样字符串） */
  kind: string = '';
  /** 简介。可能很长，详情页折叠显示 */
  intro: string = '';
  /** 最新章节名 */
  lastChapter: string = '';
  /** 详情/目录最后一次刷新时间（0 = 从未刷新） */
  updatedAt: number = 0;

  // ---- 以下三项由 `BookService.listShelf()` 批量补，**只用于展示、不落库** ----
  // 章号口径见 `common/ChapterNo`：书架不再用 chapterIndex + 1（目录行号），
  // 否则和正文标题里的「第N章」对不上（目录里夹了卷名就错位）。
  /** 当前章标题 */
  readChapterName: string = '';
  /** 当前章的实际章号；-1 = 该章没有章号（如「上架感言」） */
  readChapterNo: number = -1;
  /** 全书最后一章的实际章号；-1 = 全书都没有可解析的章号 */
  lastChapterNo: number = -1;
}

/** 阅读进度 */
export class Progress {
  bookId: number = 0;
  chapterIndex: number = 0;
  charOffset: number = 0;
  updatedAt: number = 0;
}
