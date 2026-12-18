# 书源规则引擎：兼容范围与语义

本文记录 `appcore/src/main/resources/rawfile/` 里 **当前规则引擎**实现的语法、`exploreUrl` / 分页 / URL 语义和已知缺口，面向排查书源兼容问题或修改规则引擎的人。分层设计与网络并发见 [架构](architecture.md)，测试与构建操作见 [AGENTS.md](../AGENTS.md)。

## 1. 实现位置与运行时接入

| 文件 / 入口 | 作用 |
|---|---|
| `rules.js`（纯 JS，无外部依赖） | 规则求值、`exploreUrl` 解析、URL 补全、目录/正文分页、请求头归一化、宿主脚本对象 |
| `minidom.js`（纯 JS） | HTML 容错分词与 CSS 选择器（MiniDom） |
| `workers/JsvmWorker.ets` | 唯一把 JS 注入 JSVM 并调用规则引擎的地方 |

**运行时实际走 HTML 路径**：搜索、详情、目录、正文都由 Worker 里的 `java.ajax` 抓到 HTML，交给 `RuleEngine.parse` + `runList` / `resolve` / `collectToc` / `collectContent`。JSON 响应不会自动切到 JSONPath 模式。

`rules.js` 里另有 JSON 纯函数（`resolveJson` / `resolveJsonList` / `runPlan(..., 'json')`），由 `rule-basic` 等单测通过 `runPlan` 验证；它们目前是引擎 API，不等于运行时已打通 JSON 书源链路。

## 2. 选择器与取值

| 能力 | 支持情况 | 说明 |
|---|---|---|
| 选择器前缀 | ✅ `@css:`、`class.xxx`、`id.xxx`、`tag.xxx` | legado 的 JSoup 方言会转成 CSS：`.xxx` / `#xxx` / `xxx`；默认按 CSS 解析 |
| 组合符 | ✅ 后代、子代 `>`、分组逗号 | MiniDom 支持标签、`#id`、`.class`、属性匹配；**不支持**伪类（`:nth-child` 等）、兄弟选择器 `+`/`~`、通配符 `*` |
| 多段下钻 | ✅ `div.list@li@a@href` | 前一段的节点集作为后一段的查找范围；`runList` 对 `bookList` 等列表规则同样按 `@` 逐级下钻 |
| 索引 | ✅ `.N`、`.N:M:O`、负索引（如 `.-1`、`.-3:-1`） | 点号后必须全是数字/冒号/负号才识别为索引，避免把 `.classname` 当索引 |
| 属性匹配 | ✅ `[attr=v]`、`[attr^=v]`、`[attr$=v]`、`[attr*=v]`、`[attr~=regex]` | `~=` 按 legado 语义是正则匹配；`[attr!=v]`、`!` 取反未实现 |
| 取值算子 | ✅ `text` / `html` / `all` / `href` / `src` / `content` / `title` / `alt` / `attr.xxx` / `attr(xxx)`，可省略 `@`（如 `chapterUrl: "href"`） | 多节点时取首个非空值；`ownText` 当前走默认文本提取，与 legado 的独立语义可能不同 |
| HTML 实体与清洗 | ✅ 基本实体解码、`htmlToText` 段落保留 | 正文清洗在业务层 `BookService.htmlToText`；`replaceRegex` 由正文规则单独应用 |

## 3. 逻辑运算符、替换与表达式

| 语法 | 语义 | 支持 |
|---|---|---|
| `\|\|` 备选链 | 按顺序求值，取第一个非空结果（短路） | ✅ |
| `A && B && …` | 顺序求值并拼接所有非空结果，最后可再应用 `##` 替换 | ✅ |
| `##正则##替换` | JS `RegExp(..., 'g')` 全局替换，支持 `$1` 捕获组；对 `&&` 拼接后的整体应用 | ✅；不支持 Java 正则专有的 `\Q...\E` 等语法 |
| `%%` | 多规则结果按索引交错合并 | ❌ |
| `@get:key` | 直接从上下文变量表取 `key`，不执行 JS | ✅ |
| `@@` | 显式声明默认模式，解析时去掉前缀 | ✅ |
| `{{表达式}}` | 在规则求值阶段按 JS 表达式求值（纯变量名先查变量表）；返回空/失败不会把整个规则伪装成命中 | ✅ |
| `@js:` | 执行 JS 并将最后表达式值作为结果：可访问 `result`、`java`、`source`、上下文变量 | ⚠️ 仅 JSON 求值路径由 `splitJs` 支持；HTML `resolve` / `evalSingle` 会拒绝或无法处理 `@js:`，运行时不自动启用 JSON 模式 |
| `@json:` | JSONPath 取值 | ⚠️ 仅 JSON 求值路径与单测支持 |
| `@XPath:` | XPath | ❌ 返回不支持 |

表达式快捷函数的实现约定：`@js:` 使用 `new Function('__scope__','__code__','with(__scope__){ return eval(__code__); }')`；`new Function(code)` 不会返回最后一行表达式的值。JS 里可用的 `java` 是 legado 宿主对象名，不是 Java 运行时。

## 4. 宿主对象 `java` / `source`

| 对象 / 方法 | 现状 |
|---|---|
| `java.get(k)` / `java.put(k,v)` | ✅ 内存会话变量；跨请求不持久化 |
| `java.ajax(url)` | ✅ 经原生同步回调 → ArkTS `requestSync` 抓取；只支持 GET 语义 |
| `java.connect(url, opts)` | ❌ 返回不支持标记，不发送 POST；不产生脏数据但也不能用于 API 型书源 |
| `java.md5Encode(s)` | ❌ 返回不支持标记 |
| `source.getLoginHeader` / `putLoginHeader` / `getLoginInfo` / `putLoginInfo` | ⚠️ 仅在当前会话内可用，未落库，没有完整登录流程 |
| `cookie`、`book.*`、`chapter.*` | ❌ 运行时未注入可用实现；`runJs` 里有空 `cookie` 对象，但不会持久化或自动带 Cookie |
| `baseUrl` | 脚本作用域可带 `baseUrl` 字段，但当前宿主调用传值有限，不应当作通用 API |

## 5. URL、请求头与 `exploreUrl`

### 5.1 URL 模板与补全

- `buildUrl(tpl, vars)` **只做字符串占位符替换**：替换 `{{key}}` / `{{page}}` 等合法的简单变量名；不执行 JS 表达式，不认识的占位符原样保留。调用方传入的搜索关键词已经 `encodeURIComponent`。
- 相对 URL 由 `toAbsolute(url, base)` 补全；基准必须是**当前页 URL**，不是固定使用 `bookSourceUrl`：
  - `BookService` / Worker：搜索结果里的 `bookUrl` / `coverUrl` 以搜索页 URL 为基准补全（`absolutizeList`）；
  - 目录：章节 URL 以**当前目录页**为基准补全（多页目录逐页更新）；
  - 正文：`nextContentUrl` 与兜底「下一页」链接以**当前正文页**为基准补全。
- 同步 `requestSync` 不跟随 301 换域；异步预取 HTTP 可跟随。搜索页本身 200 时仍可浏览；详情页遇到 301 的新域名需更新书源 URL/站点或走异步路径。

### 5.2 自定义 `header`

`rules.js` 的 `normalizeHeader(raw)` 把书源自定义请求头归一成 JSON 文本：支持 JS 对象字面量（含单引号键）、以 `@js:` 开头的表达式、`<js>…</js>` 代码块及 JSON 字符串；解析失败返回空串，由请求层降级为只带默认 UA。Worker 在 `prepare`/`headers`/单请求初始化时调用归一化；抓取时代入请求。动态请求头只做当前值解析，不持久化登录态。

### 5.3 `exploreUrl` 解析

`parseExploreUrl` 支持两种形态（未实现 `@js:` 形态）：

1. **文本形态**：每行 `名称::URL`，行分隔符为换行或 `&&`（连续分隔符合并）；每行按 `::` 分割后只取前两段，第三段起丢弃；空行、缺 `名称::` 的行被忽略。本实现会清理每行首尾空白并兼容 CRLF（相比上游源码分析更健壮）。
2. **JSON 形态**：顶层数组，每项 `{ title | name, url }`；坏 JSON 不抛异常，回退文本解析后通常得到 0 项。

解析结果是 `{name, url}` 的数组；`URL` 里的 `{{page}}` 由调用方使用 `buildUrl(url, {page})` 替换，不是由 `parseExploreUrl` 求值。当前仓库没有发现页 UI，只有引擎解析与单测。

## 6. 目录与正文分页

### 6.1 目录：`collectToc(startUrl, tocRule, fetcher, vars)`

- 规则字段：`chapterList`（列表选择器）、`chapterName`（默认 `text`）、`chapterUrl`（默认 `href`）、`nextTocUrl`；
- 逐页抓取、用 `runList` 解析章节、补全相对 URL，再把 `nextTocUrl` 在当前页求值并补成绝对地址；
- 同一 URL 已访问则停止（防环），最多 20 页；任一页抓取失败返回 `ok=false` 并带上已解析章节；支持自引用/环测试。

### 6.2 正文：`collectContent(startUrl, contentRule, fetcher, vars)`

- 规则字段：`content`、`replaceRegex`（独立字段，按 `##正则##替换##` 拆开）、`nextContentUrl`；
- 逐页抓取并解析正文，清洗前保留原始页用于检测分页提示；单页最多链式 20 页，成环/重复/空内容即停；
- **兜底**：当 `nextContentUrl` 未声明、求值为空、自环或指向抓不到的页面，且上一页正文包含「本章未完 / 点击下一页 / 下一页继续…」类提示、页面上存在文字为「下一页 / 下页」的链接时，按当前页基准取该链接继续抓一页；
- 已经抓到正文后遇到空页/抓取失败会保留已有正文并结束；完全没抓到则 `ok=false`；
- **未实现「撞到下一章就停」**：分页只靠规则、页数上限、已访问集合、空内容与「下一页」文字兜底，不解析下一章关系。

### 6.3 缓存联动

正文结果按章节 URL 进入 `ContentCache`。任何会改变同一 URL 抽取/清洗结果的修改（分页规则、`replaceRegex`、`htmlToText`、正文兜底）都要递增 `ContentCache.CACHE_VERSION`，否则用户升级后仍读旧缓存；纯布局/UI 改动不需要递增。

## 7. 已知缺口与测试对应

| 优先级 | 缺口 | 影响 / 备注 |
|---|---|---|
| 高 | `java.connect`（带 body 的 POST）与 `java.md5Encode` | API 型/带签名的书源无法使用；目前是显式不支持标记 |
| 高 | `book.*` / `chapter.*` 脚本上下文 | 依赖书籍/章节信息做 URL 或内容的 `@js:` 脚本不能用 |
| 中 | `%%` 交错合并、`@XPath:`、`!` 取反、伪类/兄弟选择器 | 长尾书源语法；多数书源不依赖 |
| 中 | HTML 规则中的 `@js:` / `@json:` 以及运行时 JSON 响应自动识别 | JSON 纯函数与单测已存在，但生产抓取路径仍按 HTML 解析；使用 JSON API 的书源需先补运行时接入 |
| 中 | Cookie 持久化、完整登录流程、`source.getLoginHeader` 持久化 | 需要登录态的站点无法保持会话；动态 header 仅当次解析 |
| 低 | `exploreUrl` 的 `@js:` 形态、发现页 UI | 引擎解析 + 文本/JSON 单测可用，页面尚未实现 |
| 低 | 同步 HTTP 不跟随 301 换域、URL 阶段只做简单占位符替换 | 换域站点需更新书源 URL；URL 模板中的 JS 表达式不执行 |

**对应单测**（设备侧 `entry/src/ohosTest/ets/test/`）：`rule-basic.test.ets`（HTML L1 / JSON L2 / JS L3）、`rule-content.test.ets`（正文抽取、替换、`nextContentUrl` 兜底）、`rule-paging.test.ets`（单章多页、目录分页、`exploreUrl`、URL 补全）、`rule-gaps.test.ets`（编码、`{{}}`、`&&`、`@get:`、`@@`）。修改规则语义时同步更新这些用例与本文档。
