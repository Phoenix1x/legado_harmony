# legado 书源引擎：`exploreUrl` 与 `page` 变量机制（源码级分析）

> **状态**：参考 · 有效 ｜ 最后核对 2026-10-18

> **代码基线**：`<legado 参考仓库>\`（Android 版 legado，Kotlin）
> **引用格式**：`路径:行号`，路径相对仓库根 `<legado 参考仓库>\`
> **标注约定**
> - ✅ 代码可直接证明（附片段）
> - ⚠️ 未找到明确依据，标注为「推测」并说明推测理由
> - 🔶 边界行为（易被重写实现忽略）
>
> 本文所有行号已用 `Select-String` 与逐行阅读双向校对（例：`AnalyzeUrl.kt:216 = private fun replaceKeyPageJs()`）。

---

## 0. 一页速览

| 问题 | 结论 | 关键依据 |
|---|---|---|
| exploreUrl 行内分隔符 | `::`，取 `split("::")` 的 **第 0 段=名称**、**第 1 段=URL**，第 3 段起**静默丢弃** | `help/source/BookSourceExtensions.kt:92-95` |
| exploreUrl 行分隔符 | `(&&\|\n)+` 正则（`+` 会合并连续分隔符），**不是** `\r\n` 兼容写法，**没有 trim** | 同上 `:92` |
| 每行有分组前缀吗 | **书源没有**（RSS 的 `sortUrl` 才有类似语义） | 同上 `:93-94`；对照 `RssSourceExtensions.kt:49-61` |
| 解析后的数据结构 | `data class ExploreKind(title, url, type, action, chars, default, viewName, style)` | `data/entities/rule/ExploreKind.kt:6-15` |
| `{{page}}` 是什么 | **不是**字符串占位符，而是**内嵌 JS 表达式**：以 `page` 为绑定求值 `page` 变量本身 | `AnalyzeUrl.kt:216-243`、`:395-424` |
| 替换发生在哪个阶段 | **URL 拼装阶段**（`AnalyzeUrl.initUrl()`，且在 `@js:` 之后、URL 规范化之前）；**规则求值阶段也有 `{{}}`，但绑定集不同、不含 `page/key`** | `AnalyzeUrl.kt:175-183`、`AnalyzeRule.kt:1028-1029` |
| `{{searchKey}}`/`{{searchPage}}` | **3.x 中不存在**，只在「旧版数据导入」时被改写成 `{{key}}`/`{{page}}` | `help/storage/ImportOldData.kt:320-354` |
| 搜索翻页 | `SearchModel.searchPage` 从 1 开始，列表滑到底 → `searchPage++` → 同一个 `searchUrl` 用新的 `page` 重跑 | `model/webBook/SearchModel.kt:41,74,77` |
| 发现翻页 | `ExplorePaginationState.nextPage` 从 1 开始，成功后 `nextPage = page + 1`；向上滑可 `page-1` | `ui/book/explore/ExploreShowViewModel.kt:367,397` |
| 目录/正文分页 | **有**，但用的是 `ruleToc.nextTocUrl` / `ruleContent.nextContentUrl`（多页 URL 列表），与 `page` 变量无关 | `data/entities/rule/TocRule.kt:19`、`ContentRule.kt:16` |
| 搜索/发现有 `nextPageUrl` 吗 | **没有**。`SearchRule`/`ExploreRule` 里不存在任何翻页字段 | `data/entities/rule/SearchRule.kt:14-24`、`ExploreRule.kt:13-22` |
| 相对 URL 补全 | `NetworkUtils.getAbsoluteURL(base, rel)`，本质是 `java.net.URL(base, rel)` | `utils/NetworkUtils.kt:161-190` |
| baseUrl 与 bookSourceUrl | 搜索/发现/详情：`baseUrl = bookSourceUrl`；目录：`baseUrl = book.bookUrl`；正文：`baseUrl = book.tocUrl` | `WebBook.kt:72,145,224,324,450` |
| `bookUrlPattern` | 详情页 URL 正则，**只在搜索流程**里用于判定「响应页其实是详情页」，另用于「按链接反查书源」 | `BookList.kt:62-81`、`BookshelfViewModel.kt:91-100` |

---

## 1. `exploreUrl` 的格式规范

### 1.1 字段声明与语义

```kotlin
// app/src/main/java/io/legado/app/data/entities/BookSource.kt:80-83
    // 发现url
    var exploreUrl: String? = null,
    // 发现筛选规则
    var exploreScreen: String? = null,
```

`exploreUrl` 是**字符串**，不是结构体；结构由 `exploreKinds()` 现解析（并缓存）。

**依据**：`app/src/main/java/io/legado/app/data/entities/BookSource.kt:80-81`

### 1.2 三种取值形态（解析分支）

```kotlin
// app/src/main/java/io/legado/app/help/source/BookSourceExtensions.kt:56-96
                val ruleStr = when {
                    exploreUrl.startsWith("@js:", true) -> {
                        aCache.getAsString(exploreKindsKey)?.takeIf { it.isNotBlank() } ?: run {
                            val exploreInfoMap = exploreInfoMapList[bookSourceUrl] ?: InfoMap(bookSourceUrl).also {
                                exploreInfoMapList.put(bookSourceUrl, it)
                            }
                            runScriptWithContext {
                                evalJS(exploreUrl.substring(4)) {
                                    put("infoMap", exploreInfoMap)
                                }.toString().trim()
                            }.also {
                                aCache.put(exploreKindsKey, it)
                            }
                        }
                    }
                    exploreUrl.startsWith("<js>", true) -> { /* 同上，区间 [4, lastIndexOf("<")) */ }
                    else -> exploreUrl
                }
                if (ruleStr.isJsonArray()) {
                    GSON.fromJsonArray<ExploreKind>(ruleStr).getOrThrow().let {
                        kinds.addAll(it)
                    }
                } else {
                    ruleStr.split("(&&|\n)+".toRegex()).forEach { kindStr ->
                        val kindCfg = kindStr.split("::")
                        kinds.add(ExploreKind(kindCfg.first(), kindCfg.getOrNull(1)))
                    }
                }
```

要点：

1. **`@js:` / `<js>...</js>`**：把脚本求值结果当文本，**结果必须是 JSON 数组**才走结构化解析；否则回退到「文本逐行」解析。脚本可用 `infoMap`（持久化到 `ACache`，`InfoMap.kt`）在分类之间传状态。
2. **JSON 数组形态**：`[{"title":"月票榜","url":"/rank/yuepiao?page={{page}}"}, ...]`，字段即 `ExploreKind` 字段。
3. **文本形态**：`名称::URL`，多行或 `&&` 分隔。
4. 解析失败 → 生成一条 `ExploreKind("ERROR:<msg>", <stacktrace>)`，UI 上点开会弹错误详情（`ExploreAdapter.kt:239-243`）。

**依据**：`help/source/BookSourceExtensions.kt:56-100`；`ui/main/explore/ExploreAdapter.kt:238-243`

### 1.3 文本形态的精确算法（逐字符级）

```
text.split(Regex("(&&|\\n)+"))      // ← 注意是 \n，不是 \r\n；+ 合并连续分隔
    .forEach { line ->
        val seg = line.split("::")   // Kotlin 字面量分割，不去空白
        ExploreKind(
            title = seg[0],          // seg.first()：没有 :: 时整行都是 title
            url   = seg.getOrNull(1) // 没有 :: 时为 null
        )
    }
```

必须精确复刻的行为：

| 输入 | 结果 | 说明 |
|---|---|---|
| `月票榜::https://a.com/rank?page={{page}}` | `title="月票榜"`, `url="https://a.com/rank?page={{page}}"` | 正常 |
| `https://a.com/list`（无 `::`） | `title="https://a.com/list"`, `url=null` | 后面被 `url.isNullOrBlank()` 过滤掉 |
| `A::B::C` | `title="A"`, `url="B"`，`C` **丢弃** | `getOrNull(1)` 只取第二段 |
| `a::b&&c::d` | 两条 | `&&` 等价换行 |
| `a::b\n\n\nc::d` | 两条 | `(&&\|\n)+` 的 `+` 合并 |
| `a::b\r\nc::d`（CRLF） | `url` 末尾**带 `\r`** | 正则只吃 `\n`，`\r` 留在行尾 🔶 |
| `名称 :: url`（含空格） | `title="名称 "`, `url=" url"` | **不 trim** 🔶 |

> 🔶 `\r` 与首尾空格后续会被 `NetworkUtils.getAbsoluteURL()` 里的 `relativePath.trim()` 吃掉（`NetworkUtils.kt:176`），但 `ExploreKind.title` 会带着空格显示在分类 chip 上；而 URL 若带 `,{...}` 选项，行尾 `\r` 会破坏 JSON 解析。

**依据**：`help/source/BookSourceExtensions.kt:92-95`；`utils/NetworkUtils.kt:176`

### 1.4 数据结构 `ExploreKind`

```kotlin
// app/src/main/java/io/legado/app/data/entities/rule/ExploreKind.kt:6-26
data class ExploreKind(
    val title: String = "",
    val url: String? = null,
    val type: String = "url",
    val action: String? = null,
    val chars: Array<String?>? = null,
    val default: String? = null,
    var viewName: String? = null,
    val style: FlexChildStyle? = null
) {
    object Type {
        const val url = "url"
        const val text = "text"
        const val button = "button"
        const val toggle = "toggle"
        const val select = "select"
    }
```

- 文本形态只能生成 `title` + `url`（其余字段取默认值：`type="url"`）。
- JSON / `@js:` 形态可生成 `text/button/toggle/select` 等**交互控件**（筛选器），`action` 是点击时执行的 JS，`infoMap[title]` 保存控件值，最终由书源自己的 `url` 里用 `{{infoMap[...]}}` 或 JS 读取。
- UI 侧只有 `type == "url"` 且 `url` 非空、`title` 不以 `ERROR:` 开头的项才会进入顶部分类 Tab：

```kotlin
// app/src/main/java/io/legado/app/ui/book/explore/ExploreShowViewModel.kt:118-122
        execute { source.exploreKinds() }.onSuccess { kinds ->
            categoriesData.value = kinds.filter {
                it.type == ExploreKind.Type.url && !it.url.isNullOrBlank() &&
                        !it.title.startsWith("ERROR:")
            }
        }
```

**依据**：`data/entities/rule/ExploreKind.kt:6-26`；`ui/book/explore/ExploreShowViewModel.kt:118-122`

### 1.5 「每行可能带分组前缀吗？」→ 书源：没有

- `ExploreKind` 里**没有 `group` 字段**；解析只产出 `title/url` 两段（`BookSourceExtensions.kt:93-94`）。
- 书源的分组是**书源级**的 `bookSourceGroup`（`BookSource.kt:37-38`），与 `exploreUrl` 的行无关。
- 对照：**RSS 源**的 `sortUrl` 使用 `item.substringBefore("::") to item.substringAfter("::")`，且 `trim()`：

```kotlin
// app/src/main/java/io/legado/app/help/source/RssSourceExtensions.kt:49-61
internal fun parseRssSortUrls(value: String?, sourceUrl: String): List<Pair<String, String>> {
    val entries = value.orEmpty()
        .split(sortSeparator)                    // Regex("(?:&&|\\r?\\n)+")  ← 兼容 CRLF
        .mapNotNull { item ->
            val url = item.substringAfter("::", "").trim()
            if (url.isEmpty()) null else item.substringBefore("::").trim() to url
        }
```

> ⚠️ **推测**：`A::B::C` 在 RSS 里 `url` 会等于 `B::C`（`substringAfter` 取第一个 `::` 之后全部），而书源里 `url` 只等于 `B`。两者语义不同，重写时不要复用同一套解析器。

**依据**：`help/source/RssSourceExtensions.kt:24-27,49-61`；`data/entities/rule/ExploreKind.kt:6-15`；`data/entities/BookSource.kt:37-38`

### 1.6 缓存与刷新

```kotlin
// app/src/main/java/io/legado/app/help/source/BookSourceExtensions.kt:31-33
private fun BookSource.getExploreKindsKey(): String {
    return MD5Utils.md5Encode(bookSourceUrl + exploreUrl)
}
```

- 三级缓存：进程内 `ConcurrentHashMap`（`:28,102`）→ `ACache("explore")`（`:29,58-68`）→ 重新求值。
- key = `MD5(bookSourceUrl + exploreUrl)`，所以**改了 exploreUrl 自动失效**。
- 书源 JS 里可调 `source.refreshExplore()` 主动清缓存（`BaseSource.kt:372-384`），对应编辑器里的「刷新发现」。
- 文本形态其实也会被缓存（走 `exploreKindsMap`），只是 `ACache` 只在 `@js:`/`<js>` 分支写入。

**依据**：`help/source/BookSourceExtensions.kt:27-33,43-52,58-68,102-121`；`data/entities/BaseSource.kt:372-384`

### 1.7 哪些书源会出现在「发现」页

```sql
-- app/src/main/java/io/legado/app/data/entities/BookSourcePart.kt:18
    (exploreUrl is not null and trim(exploreUrl) <> '') hasExploreUrl,
```
```kotlin
// app/src/main/java/io/legado/app/data/dao/BookSourceDao.kt:86-90
    @Query(
        """select * from book_sources_part 
        where enabledExplore = 1 and hasExploreUrl = 1 order by customOrder asc"""
    )
    fun flowExplore(): Flow<List<BookSourcePart>>
```

即：`enabledExplore == true` **且** `exploreUrl` 非空白。

**依据**：`data/entities/BookSourcePart.kt:18`；`data/dao/BookSourceDao.kt:86-90`

### 1.8 调试入口也认 `::`

`BookSourceEditActivity` 的调试输入框，对书源的处理顺序是：`isAbsUrl()` → `contains("::")` → `++` → `--` → 当搜索词。

```kotlin
// app/src/main/java/io/legado/app/model/Debug.kt:458-470
            when {
                key.isAbsUrl() -> { /* 详情页 */ }
                key.contains("::") -> {
                    val url = key.substringAfter("::")
                    log(debugSource, "⇒开始访问发现页:$url")
                    exploreDebug(scope, bookSource, url, sessionId)
                }
```

`exploreDebug` 固定用 **page=1** 调试：

```kotlin
// app/src/main/java/io/legado/app/model/Debug.kt:501-503
    private fun exploreDebug(scope: CoroutineScope, bookSource: BookSource, url: String, sessionId: Long) {
        log(debugSource, "︾开始解析发现页")
        val explore = WebBook.exploreBook(scope, bookSource, url, 1)
```

**依据**：`model/Debug.kt:458-470,501-503`

### 1.9 内置帮助文档里的官方示例

```markdown
<!-- app/src/main/assets/web/help/md/debugHelp.md:7-10 -->
* 调试发现>>输入发现URL，如：
```
月票榜::https://example.invalid/rank/yuepiao?page={{page}}
```
```

这是「`名称::URL` + `{{page}}`」的标准写法，与代码一致。

**依据**：`assets/web/help/md/debugHelp.md:7-10`

---

## 2. 内置变量：完整列表与语义

### 2.1 核心结论：`{{}}` 出现在**两个完全不同的阶段**，绑定集不同

`{{...}}` 不是模板占位符，而是**内嵌 JS 代码**（`AnalyzeUrl` 与 `AnalyzeRule` 各有一套替换逻辑）。

| 阶段 | 入口 | 何时执行 | 绑定中有 `page`/`key` 吗 |
|---|---|---|---|
| **A. URL 阶段** | `AnalyzeUrl.initUrl()` | 请求 URL 拼装时 | ✅ 有 |
| **B. 规则阶段** | `AnalyzeRule.SourceRule.init()` + `makeUpRule()` | 解析 HTML/JSON 时（`bookList`、`name`、`chapterUrl`…） | ❌ 没有（`page` 仅段评场景注入） |

### 2.2 URL 阶段的完整绑定表（`AnalyzeUrl.evalJS`）

```kotlin
// app/src/main/java/io/legado/app/model/analyzeRule/AnalyzeUrl.kt:395-412
    fun evalJS(jsStr: String, result: Any? = null): Any? {
        val bindings = buildScriptBindings { bindings ->
            bindings["java"] = this
            bindings["baseUrl"] = baseUrl
            bindings["cookie"] = CookieStore
            bindings["cache"] = CacheManager
            bindings["page"] = page
            bindings["key"] = key
            bindings["speakText"] = speakText
            bindings["speakSpeed"] = speakSpeed
            bindings["book"] = ruleData as? Book
            bindings["source"] = source
            bindings["result"] = result
            extraParams?.forEach { (name, value) ->
                bindings[name] = if (name == "page") value.toIntOrNull() ?: value else value
            }
            bindings["infoMap"] = infoMap
        }
```

| 变量 | 类型 | 语义 | 在搜索中的值 | 在发现中的值 |
|---|---|---|---|---|
| `page` | `Int?` | 当前页码（1 起） | `SearchModel.searchPage` | `ExplorePaginationState.nextPage` |
| `key` | `String?` | 搜索关键词 | 用户输入 | **`null`**（发现流程不传 key） |
| `baseUrl` | `String` | 见 §4；`{{}}` 求值时是**原始 baseUrl**，option `js` 求值时已更新为站点根 | — | — |
| `java` | `AnalyzeUrl` | 提供 `java.url`、`java.headerMap`、`java.get/put`、`java.connect/get/post` | — | — |
| `source` | `BaseSource?` | 书源对象（`source.get/put`、`source.getKey()`） | — | — |
| `book` | `Book?` | 搜索/发现时 `ruleData` 是 `RuleData` 而非 `Book` → **null**；详情/目录/正文时是 `Book` | null | null |
| `cookie` / `cache` | 单例 | `CookieStore` / `CacheManager` | — | — |
| `speakText` / `speakSpeed` | `String?`/`Int?` | 朗读（TTS）场景 | null | null |
| `result` | `Any?` | 随调用点变化：`@js:` 阶段是**累积串**（首个 `@js` 时等于整条原始 ruleUrl，或 `@js` 之前的文本经 `@result` 替换后的结果）；`{{}}` 阶段是 **null**；`option.js` 阶段是**已解析的 url** | — | — |
| `infoMap` | `MutableMap<String,String>?` | 发现筛选控件的值（仅发现流程传入） | null | 有 |
| `extraParams` 的每个 key | 视注入 | 目前只有段评用：`paraIndex`/`paraData`/`page`（其中 `page` 会被转成 Int） | — | — |

**依据**：`model/analyzeRule/AnalyzeUrl.kt:395-412`；`model/webBook/WebBook.kt:67-76,139-150`；`ui/book/read/ReviewDetailDialog.kt:482-495`；`help/source/BookSourceExtensions.kt:59-68`

### 2.3 规则阶段的完整绑定表（`AnalyzeRule.evalJS`）

```kotlin
// app/src/main/java/io/legado/app/model/analyzeRule/AnalyzeRule.kt:896-915
    fun evalJS(jsStr: String, result: Any? = null): Any? {
        val bindings = buildScriptBindings { bindings ->
            bindings["java"] = this
            bindings["cookie"] = CookieStore
            bindings["cache"] = CacheManager
            bindings["source"] = source
            bindings["book"] = book
            bindings["result"] = result
            bindings["baseUrl"] = baseUrl
            bindings["chapter"] = chapter
            bindings["chapters"] = batchContext?.chapters
            bindings["title"] = chapter?.title
            bindings["src"] = content
            bindings["nextChapterUrl"] = nextChapterUrl
            bindings["rssArticle"] = rssArticle
            bindings["fromBookInfo"] = isFromBookInfo
            localBindings["paraIndex"]?.let { bindings["paraIndex"] = it }
            localBindings["paraData"]?.let { bindings["paraData"] = it }
            localBindings["page"]?.let { bindings["page"] = it.toIntOrNull() ?: it }
        }
```

| 变量 | 语义 |
|---|---|
| `java` | `AnalyzeRule` 实例（`java.getString`、`java.ajax`、`java.get/put`…） |
| `src` | 当前待解析内容（HTML 串 / Element / JSON 串 / 列表项） |
| `result` | 上一条规则的中间结果（`&&` 链的上一段） |
| `baseUrl` | 当前文档的基准 URL（`setBaseUrl` 设置） |
| `book` / `chapter` / `chapters` / `title` / `nextChapterUrl` | 书籍上下文 |
| `source` / `cookie` / `cache` | 同 URL 阶段 |
| `rssArticle` / `fromBookInfo` | RSS / 详情页复用标记 |
| `paraIndex` / `paraData` / `page` | **仅段评**（`ReviewRuleParser` 用 `setLocal` 注入） |
| `key` | ❌ **不存在** |

**依据**：`model/analyzeRule/AnalyzeRule.kt:896-915`；`model/analyzeRule/ReviewRuleParser.kt:128-134,183-189`

> ⚠️ **推测**：规则字段里写 `{{key}}` / `{{page}}`，会以「未定义标识符」求值。按标准 Rhino 语义应抛 `ReferenceError`（源码中未找到吞掉该异常的 `try/catch`，`SourceRule.makeUpRule` 直接调用 `evalJS`）。**结论：规则字段不能当 URL 用**，两者变量集不可混用。

### 2.4 `{{page}}` / `{{key}}` 的求值细节

```kotlin
// app/src/main/java/io/legado/app/model/analyzeRule/AnalyzeUrl.kt:216-243
    private fun replaceKeyPageJs() { //先替换内嵌规则再替换页数规则，避免内嵌规则中存在大于小于号时，规则被切错
        //js
        if (ruleUrl.contains("{{") && ruleUrl.contains("}}")) {
            val analyze = RuleAnalyzer(ruleUrl) //创建解析
            //替换所有内嵌{{js}}
            val url = analyze.innerRule("{{", "}}") {
                val jsEval = evalJS(it) ?: ""
                when (jsEval) {
                    is String -> jsEval
                    is Double if jsEval % 1.0 == 0.0 -> String.format("%.0f", jsEval)
                    else -> jsEval.toString()
                }
            }
            if (url.isNotEmpty()) ruleUrl = url
        }
        //page
        page?.let {
            val matcher = pagePattern.matcher(ruleUrl)
            while (matcher.find()) {
                val pages = matcher.group(1)!!.split(",")
                ruleUrl = if (page < pages.size) { //pages[pages.size - 1]等同于pages.last()
                    ruleUrl.replace(matcher.group(), pages[page - 1].trim { it <= ' ' })
                } else {
                    ruleUrl.replace(matcher.group(), pages.last().trim { it <= ' ' })
                }
            }
        }
    }
```

关键点（**每条都要在 ArkTS 侧复刻**）：

1. **`{{}}` 内部是完整 JS 表达式**，不是变量名替换。`{{page}}` ≡ `evalJS("page")`；`{{key}}` ≡ `evalJS("key")`；也可以写 `{{page*20}}`、`{{java.encodeURI(key)}}`、`{{source.get('surl')}}`。
2. **求值结果格式化**：`String` 原样；`Double` 且是整数 → `"%.0f"`；其它走 `toString()`。所以 `{{page}}` 得到 `"3"`（`page` 绑定是 Int，走 `toString()`）；而 `{{page*1.0}}` 这类 JS 计算得到 Double，走 `"%.0f"` 也是 `"3"`，不会出现 `"3.0"`。
3. **大括号平衡** 由 `RuleAnalyzer.innerRule` 完成（`code=false` → `chompRuleBalanced`），支持引号内 `{}` 与嵌套 `{}`：

```kotlin
// app/src/main/java/io/legado/app/model/analyzeRule/RuleAnalyzer.kt:339-365
    fun innerRule(startStr: String, endStr: String, fr: (String) -> String?): String {
        val st = StringBuilder()
        while (consumeTo(startStr)) {
            pos += startStr.length
            val posPre = pos
            if (consumeTo(endStr)) {
                val frv = fr(queue.substring(posPre, pos))
                st.append(queue.substring(startX, posPre - startStr.length) + frv)
                pos += endStr.length
                startX = pos
            }
        }
        return if (startX == 0) queue else st.apply { append(queue.substring(startX)) }.toString()
    }
```

4. 🔶 **求值得到空/null 时的行为**（`AnalyzeUrl` 调的是 `innerRule(startStr, endStr, fr)` 这个重载，`:339-365`；它**无条件** `st.append(前缀 + frv)`，没有「空则跳过」的逻辑）：
   - `fr` 返回 `""`（`evalJS` 返回 null 时会走 `?: ""`）→ 该 `{{...}}` **被替换成空串**，**不是保留原文**。例：`...?page={{page}}` 且 `page` 绑定为 null → `...?page=`。
   - 唯一的「回退」是**整条 URL 变空**：调用方有 `if (url.isNotEmpty()) ruleUrl = url`（`:229`）。若 `mUrl` 只有一个 `{{...}}` 且求值为空，`ruleUrl` 保持原文，字面量 `{{...}}` 会进最终 URL。🔶
   - 另一种「没变」的情况是 `{{` 之后没有配对的 `}}`：`consumeTo(endStr)` 失败 → `startX` 仍为 0 → 返回 `queue` 原串（`:362`），等价于没做替换。
5. **顺序**：先 `{{}}`（JS），后 `<...>`（页码列表）。注释明确说明这样是为了避免 JS 里的 `>`/`<` 被页码规则切断（`:216`）。
6. **任何 URL 都会经过它**：不只 search/explore，详情页 URL、目录页 URL、章节 URL 也走 `AnalyzeUrl`。只是那些场景 `page == null`。

**依据**：`model/analyzeRule/AnalyzeUrl.kt:216-243`；`model/analyzeRule/RuleAnalyzer.kt:308-365`；`model/analyzeRule/RuleAnalyzer.kt:131-159`

### 2.5 `<1,2,3>` 页码列表语法（常被忽略）

```kotlin
// app/src/main/java/io/legado/app/model/analyzeRule/AnalyzeUrl.kt:818
        private val pagePattern = Pattern.compile("<(.*?)>")
```

- 形如 `https://a.com/list/<1,2,3,4>.html`：`page=2` → `.../list/2.html`。
- 页码 **1 起**；`page >= pages.size` 时**截断到最后一个元素**（`pages.last()`）。
- 只有 `page != null` 时生效（`page?.let {}`）。
- 元素会 `trim`（`it.trim { it <= ' ' }`）。

**依据**：`model/analyzeRule/AnalyzeUrl.kt:231-241,818`

### 2.6 `{{searchKey}}` / `{{searchPage}}`：3.x 不存在

全仓搜索仅有「旧版数据迁移」处出现这两个名字：

```kotlin
// app/src/main/java/io/legado/app/help/storage/ImportOldData.kt:346-350
        url = url.replace("{", "<").replace("}", ">")
        url = url.replace("searchKey", "{{key}}")
        url = url.replace("<searchPage([-+]1)>".toRegex(), "{{page$1}}")
            .replace("searchPage([-+]1)".toRegex(), "{{page$1}}")
            .replace("searchPage", "{{page}}")
```
```kotlin
// app/src/main/java/io/legado/app/help/storage/ImportOldData.kt:324-325
            url = url.replace("=searchKey", "={{key}}")
                .replace("=searchPage", "={{page}}")
```

结论：`searchKey`/`searchPage` 是 **legado 2.x 的旧语法**，导入时被重写成 `{{key}}`/`{{page}}`；3.x 运行时没有任何地方把这两个名字当变量注入。顺带可见旧版还支持 `searchPage+1`/`searchPage-1` 这种偏移写法，被翻译成 `{{page+1}}`（JS 表达式，3.x 天然支持）。

**依据**：`help/storage/ImportOldData.kt:320-354`；`AnalyzeUrl.kt:395-412`（无 `searchKey`/`searchPage` 绑定）

### 2.7 各场景下 `page` / `key` 的实际实参

| 场景 | 构造点 | `page` | `key` | `baseUrl` |
|---|---|---|---|---|
| 搜索 | `WebBook.kt:68-76` | `SearchModel.searchPage`（1,2,3…） | 关键词 | `bookSource.bookSourceUrl` |
| 发现 | `WebBook.kt:142-150` | `ExplorePaginationState.nextPage` | **不传（null）** | `bookSource.bookSourceUrl` |
| 详情页 | `WebBook.kt:222-228` | 不传 | 不传 | `bookSource.bookSourceUrl` |
| 目录页 | `WebBook.kt:322-328` | 不传 | 不传 | `book.bookUrl` |
| 正文页 | `WebBook.kt:448-455` | 不传 | 不传 | `book.tocUrl` |
| 目录翻页 / 正文翻页 | `BookChapterList.kt:74-79`、`BookContent.kt:86-91` | 不传 | 不传 | **不传** |
| 段评 | `ReviewDetailDialog.kt:482-495` | 评论页码 | 不传 | `chapter.url` |

```kotlin
// app/src/main/java/io/legado/app/model/webBook/WebBook.kt:68-76
        val analyzeUrl = AnalyzeUrl(
            mUrl = searchUrl,
            key = key,
            page = page,
            baseUrl = bookSource.bookSourceUrl,
            source = bookSource,
            ruleData = ruleData,
            coroutineContext = currentCoroutineContext()
        )
```
```kotlin
// app/src/main/java/io/legado/app/model/webBook/WebBook.kt:142-150
        val analyzeUrl = AnalyzeUrl(
            mUrl = url,
            page = page,
            baseUrl = sourceUrl,
            source = bookSource,
            ruleData = ruleData,
            coroutineContext = currentCoroutineContext(),
            infoMap = exploreInfoMap
        )
```

**依据**：上表各行号。

### 2.8 变量的作用域矩阵（重写时按此分流）

| 写法 | URL 字符串里 | 规则字段里（bookList/name/…） |
|---|---|---|
| `{{page}}` | ✅ 页码 | ❌ 未定义（推测抛错） |
| `{{key}}` | ✅ 关键词 | ❌ 未定义 |
| `{{baseUrl}}` | ✅ 当前 baseUrl | ✅ 文档 baseUrl |
| `{{book.name}}` | 仅详情/目录/正文（`book` 非 null） | ✅ |
| `<1,2,3>` | ✅ 页码选择器 | ❌ 不处理 |
| `@js:...`（整串） | ✅ URL 级 JS | ✅ 规则级 JS |
| `{{ }}` 里调 `java.get('x')` | ✅（跨请求需 `source.put`） | ✅ |

> 🔶 `java.put(k,v)` 的可视范围：`AnalyzeUrl.put` 写入 `chapter` 或 `ruleData`（`AnalyzeUrl.kt:426-433`），而搜索/发现的 `ruleData = RuleData()` 是**每次请求新建**（`WebBook.kt:67,139`；`RuleData.kt:7-9`）。→ **搜索翻页之间想保存状态必须用 `source.put/get`**，这正是官方文档示例的写法：
> ```javascript
> // assets/web/help/md/ruleHelp.md:264-285（摘要）
> if(page==1){ ... return source.put('surl', String(java.connect(url).raw().request().url())); }
> else { return source.get('surl')+'&page='+(page-1) }
> ```

**依据**：`model/analyzeRule/AnalyzeUrl.kt:426-449`；`model/analyzeRule/RuleData.kt:5-9`；`model/webBook/WebBook.kt:67,139`；`data/entities/BaseSource.kt:358-370`；`assets/web/help/md/ruleHelp.md:264-285`

---

## 3. 翻页机制

### 3.1 搜索翻页

页码状态机在 `SearchModel`：

```kotlin
// app/src/main/java/io/legado/app/model/webBook/SearchModel.kt:56-81
    fun search(searchId: Long, key: String) {
        synchronized(pageOwner) {
            if (searchId == mSearchId && pageOwner.isRunning()) return
            if (searchId != mSearchId) {
                if (key.isEmpty()) return
                searchKey = key
                if (mSearchId != 0L) close()
                searchBooks.clear()
                bookSourceParts = callBack.getSearchScope().getBookSourceParts()
                ...
                mSearchId = searchId
                searchPage = 1
                initSearchPool()
            } else {
                searchPage++
            }
            startSearch()
        }
    }
```

- **首次搜索**：`searchId` 变化 → `searchPage = 1`。
- **加载更多**：同一个 `searchId`、`key` 传空串 → `searchPage++`（`:77`）。
- 触发点：列表滑到底且 `hasMore` 时调用 `viewModel.search("")`：

```kotlin
// app/src/main/java/io/legado/app/ui/book/search/SearchActivity.kt:371-381
    private fun scrollToBottom() {
        if (isManualStopSearch) return
        if (viewModel.isSearchLiveData.value == false
            && viewModel.searchKey.isNotEmpty()
            && viewModel.hasMore
        ) {
            viewModel.search("")
        }
    }
```
```kotlin
// app/src/main/java/io/legado/app/ui/book/search/SearchViewModel.kt:130-147
    fun search(key: String) {
        val command = searchCommands.next()
        execute {
            searchCommands.runIfCurrent(command) {
                if ((searchKey == key) || key.isNotEmpty()) {
                    searchModel.cancelSearch(); searchID = command
                    searchBookLiveData.postValue(emptyList()); searchKey = key; hasMore = true
                }
                if (searchKey.isEmpty()) return@runIfCurrent
                searchModel.search(searchID, searchKey)
            }
        }
    }
```

- `hasMore` 由「本页是否有结果」决定：`hasMore = hasMore || items.isNotEmpty()` → `onSearchFinish`（`SearchModel.kt:126,136`；`SearchViewModel.kt:63-67`）。
- 所有书源**共用同一个页码**：`page` 在 `startSearch()` 里捕获一次，然后并发分发给每个书源（`SearchModel.kt:88,109-115`）。

**依据**：`model/webBook/SearchModel.kt:41,56-81,88,109-115,126,136`；`ui/book/search/SearchViewModel.kt:63-67,130-147`；`ui/book/search/SearchActivity.kt:371-381`

### 3.2 发现页翻页

```kotlin
// app/src/main/java/io/legado/app/ui/book/explore/ExploreShowViewModel.kt:359-400
internal class ExplorePaginationState {
    private var requestSequence = 0L
    private var activeRequestId: Long? = null
    val isLoading: Boolean get() = activeRequestId != null
    var nextPage = 1
        private set

    @Synchronized fun skipTo(page: Int): Boolean { ... nextPage = page ... }
    @Synchronized fun startNextPage(): ExplorePageRequest = startRequest(nextPage, advancesNextPage = true)
    @Synchronized fun startPage(page: Int): ExplorePageRequest? = if (page <= 0) null else startRequest(page, advancesNextPage = false)
    ...
    @Synchronized
    fun complete(request: ExplorePageRequest): Boolean {
        if (!isActive(request)) return false
        if (request.advancesNextPage) nextPage = request.page + 1
        activeRequestId = null
        return true
    }
```

- 起点 `1`；**只有「往下翻」成功后**才 `nextPage = page + 1`（失败不推进：`fail()` 只清 `activeRequestId`，`:402-407`）。
- 只有单飞：`if (paginationState.isLoading) return`（`:144,196`）。
- 触发点：

```kotlin
// app/src/main/java/io/legado/app/ui/book/explore/ExploreShowActivity.kt:258-272
    private fun scrollToBottom(forceLoad: Boolean = false) {
        if ((loadMoreView.hasMore && !loadMoreView.isLoading && !loadMoreViewTop.isLoading) || forceLoad) {
            loadMoreView.hasMore()
            viewModel.explore()            // → startNextPage()
        }
    }

    private fun scrollToTop(forceLoad: Boolean = false) {
        if ((oldPage > 1 && !loadMoreView.isLoading && !loadMoreViewTop.isLoading) || forceLoad) {
            loadMoreViewTop.hasMore()
            viewModel.explore(oldPage - 1)  // → startPage(page)，不推进 nextPage
        } else if (oldPage <= 1) viewModel.showPage(1)
    }
```

- 还有「跳页」菜单：`NumberPickerDialog`，范围 1..999，跳到目标页后 `skipPage(it); explore()`（`ExploreShowActivity.kt:70-93`）。

**依据**：`ui/book/explore/ExploreShowViewModel.kt:140-175,192-222,359-413`；`ui/book/explore/ExploreShowActivity.kt:70-93,258-272`

### 3.3 目录分页：`nextTocUrl`

```kotlin
// app/src/main/java/io/legado/app/data/entities/rule/TocRule.kt:8-20
data class TocRule(
    var preUpdateJs: String? = null,
    var chapterList: String? = null,
    ...
    var nextTocUrl: String? = null
)
```

实现：**多页 URL 列表**，逐页抓取后合并、去重。

```kotlin
// app/src/main/java/io/legado/app/model/webBook/BookChapterList.kt:210-226
        val nextUrlList = arrayListOf<String>()
        val nextTocRule = tocRule.nextTocUrl
        if (getNextUrl && !nextTocRule.isNullOrEmpty()) {
            Debug.log(bookSource.bookSourceUrl, "┌获取目录下一页列表", log)
            analyzeRule.getStringList(nextTocRule, isUrl = true)?.let {
                for (item in it) {
                    if (item != redirectUrl) nextUrlList.add(item)
                }
            }
```

```kotlin
// app/src/main/java/io/legado/app/model/webBook/BookChapterList.kt:68-92（单页 → 串行链式翻页，带环检测）
        when (chapterData.second.size) {
            0 -> Unit
            1 -> {
                var nextUrl = chapterData.second[0]
                while (nextUrl.isNotEmpty() && !nextUrlList.contains(nextUrl)) {
                    nextUrlList.add(nextUrl)
                    val analyzeUrl = AnalyzeUrl(mUrl = nextUrl, source = bookSource, ruleData = book, ...)
                    val res = analyzeUrl.getStrResponseAwait()
                    res.body?.let { nextBody ->
                        chapterData = analyzeChapterList(...)
                        nextUrl = chapterData.second.firstOrNull() ?: ""
                        chapterList.addAll(chapterData.first)
                    }
                }
```

- `nextTocUrl` 返回 **1 个 URL** → 链式循环（每页重新求 `nextTocUrl`），`nextUrlList` 防环。
- 返回 **多个 URL** → 并发抓取（`:94-119`）。
- 与 `{{page}}` **完全无关**——这里靠规则从页面里找「下一页」链接。
- `isUrl = true` 会做绝对化（`AnalyzeRule.kt:282-293`）。

**依据**：`data/entities/rule/TocRule.kt:19`；`model/webBook/BookChapterList.kt:68-120,210-226`；`model/analyzeRule/AnalyzeRule.kt:282-293`

### 3.4 正文分页：`nextContentUrl`

```kotlin
// app/src/main/java/io/legado/app/data/entities/rule/ContentRule.kt:13-26（摘要）
    var content: String? = null,
    var subContent: String? = null,
    var title: String? = null,
    var nextContentUrl: String? = null,
    var webJs: String? = null,
```

```kotlin
// app/src/main/java/io/legado/app/model/webBook/BookContent.kt:76-104
        if (contentData.second.size == 1) {
            val webJs = contentRule.webJs
            var nextUrl = contentData.second[0]
            while (nextUrl.isNotEmpty() && !nextUrlList.contains(nextUrl)) {
                if (!mNextChapterUrl.isNullOrEmpty()
                    && NetworkUtils.getAbsoluteURL(redirectUrl, nextUrl)
                    == NetworkUtils.getAbsoluteURL(redirectUrl, mNextChapterUrl)
                ) break                                  // ← 撞到下一章就停
                nextUrlList.add(nextUrl)
                val analyzeUrl = AnalyzeUrl(mUrl = nextUrl, source = bookSource, ruleData = book, ...)
                val res = analyzeUrl.getStrResponseAwait(jsStr = webJs)
                ...
                contentList.add(contentData.first)
```

- 语义同 `nextTocUrl`：正文分页（1 页 → 串行；多页 → 并发，`:106-109`）。
- 终止条件除了环检测，还包含「下一页 == 下一章 URL」（`:80-83`）——这是给「下一章链接长得像翻页」的站点兜底。

**依据**：`data/entities/rule/ContentRule.kt:16`；`model/webBook/BookContent.kt:76-109,262-271`

### 3.5 搜索/发现有没有「下一页」规则字段？→ 没有

- `SearchRule` / `ExploreRule` / `BookListRule` 的字段全集里**没有任何翻页规则**：

```kotlin
// app/src/main/java/io/legado/app/data/entities/rule/ExploreRule.kt:13-22
    override var bookList: String? = null,
    override var name: String? = null,
    override var author: String? = null,
    override var intro: String? = null,
    override var kind: String? = null,
    override var lastChapter: String? = null,
    override var updateTime: String? = null,
    override var bookUrl: String? = null,
    override var coverUrl: String? = null,
    override var wordCount: String? = null
```

- 全仓 `nextPageUrl` 只出现在 **RSS**（`ui/rss/article/RssPaginationState.kt:40`）和 **段评**（`ReviewRule.detailNextPageUrl`，见 `api/controller/ReviewController.kt:255`、`ui/book/read/ReviewDetailDialog.kt:469`），与搜索/发现无关。
- 搜索/发现的「下一页」**完全由 `page` 计数器驱动**：引擎只做 `page++`，把页码交给规则（`{{page}}` / `<1,2,3>`）；页面里没有页码时的翻页只能靠 `@js` 自己维护状态（`source.put/get`）。

**依据**：`data/entities/rule/SearchRule.kt:14-24`；`data/entities/rule/ExploreRule.kt:13-22`；`data/entities/rule/BookListRule.kt:7-16`；`ui/rss/article/RssPaginationState.kt:40`；`ReviewController.kt:255`

### 3.6 🔶 `page == null` 时 `{{page}}` 会怎样

`replaceKeyPageJs()` 中 `page?.let { ... }` 只保护 `<...>` 那一段；`{{}}` 那一段无条件执行，绑定里的 `page` 为 `null`。

- 若 JS 侧把 `page` 视为 `null`：`evalJS("page")` 返回 null → `?: ""` → **替换成空串**（`...?page={{page}}` → `...?page=`）。因为 `innerRule` 的重载是无条件 append（`RuleAnalyzer.kt:350-356`），空串会真的写进 URL。
- 若 JS 侧把 `page` 视为未定义：Rhino 应抛 `ReferenceError`，异常穿出 `replaceKeyPageJs()`，整个请求失败。
- 只有在 `mUrl` 的**全部内容就是这一个 `{{...}}`** 且求值为空时，才会因 `AnalyzeUrl.kt:229` 的 `if (url.isNotEmpty())` 回退成字面量。

⚠️ **推测**：JS 里 `page` 到底是 `null` 还是 `undefined`，取决于 Rhino 对 `put(key, null)` 的处理（`ScriptBindings.kt:48-55` 用 `Context.javaToJS(value, this)`，`javaToJS(null)` 返回 `null`；Rhino 源码不在本仓库，只有 maven 依赖 `libs.htmlunit.core.js`，无法静态确认）。**重写建议**：显式定义为 `undefined` 并在求值时抛错提示「该 URL 不支持 {{page}}」，比默默拼出 `?page=` 更安全；若要与 legado 完全一致需实测。

**依据**：`model/analyzeRule/AnalyzeUrl.kt:216-243`；`model/analyzeRule/RuleAnalyzer.kt:339-365`；`modules/rhino/src/main/java/com/script/ScriptBindings.kt:21-55`

---

## 4. URL 规范化

### 4.1 `AnalyzeUrl` 的完整流水线（顺序极其重要）

```kotlin
// app/src/main/java/io/legado/app/model/analyzeRule/AnalyzeUrl.kt:175-183
    fun initUrl() {
        ruleUrl = mUrl
        //执行@js,<js></js>
        analyzeJs()
        //替换参数
        replaceKeyPageJs()
        //处理URL
        analyzeUrl()
    }
```

```
mUrl
 ├─① analyzeJs()            执行 @js: / <js></js>（整串替换，支持 @result 引用前缀）
 ├─② replaceKeyPageJs()     ①{{JS 表达式}} ②<1,2,3> 页码列表
 ├─③ analyzeUrl()
 │    ├─ 用 paramPattern(\s*,\s*(?=\{) ) 切出「URL 主体」和「URL 选项 JSON」
 │    ├─ url = NetworkUtils.getAbsoluteURL(baseUrl, urlNoOption)   ← 相对→绝对
 │    ├─ baseUrl = NetworkUtils.getBaseUrl(url) ?: 不变            ← baseUrl 被"升级"为站点根
 │    ├─ 解析 UrlOption（method/headers/body/charset/js/…）
 │    ├─ 若 option.js 存在：url = evalJS(js, url) 的结果            ← 第二次 JS 机会
 │    ├─ urlNoQuery = url
 │    └─ GET 时按 '?' 切 query → analyzeQuery() 重新编码
 └─ 结果：url（含 query 原文）/ urlNoQuery（不含 query）/ encodedQuery
```

**依据**：`model/analyzeRule/AnalyzeUrl.kt:175-183,188-211,248-317`

> 🔶 **两个 JS 钩子的区别**（重写时不要合并）：
> - `@js:`（前缀/整串）在 ② 之前，返回值**替换整条 URL**；`bindings.result` 是 `analyzeJs()` 里累积的串（首个 `@js` 时就是整条原始 `mUrl`；若 `@js` 前面有文本，则该文本中的 `@result` 会被替换成上一次的结果）。
> - `{"js":"..."}`（选项）在 ③ 之后，`bindings.result = 已解析的 url`，返回值**覆盖 url**。文档示例：`https://www.baidu.com,{"js":"java.url=java.url+'yyyy'"}`（`ruleHelp.md:234-238`）。

```kotlin
// app/src/main/java/io/legado/app/model/analyzeRule/AnalyzeUrl.kt:188-211
    private fun analyzeJs() {
        var start = 0
        val jsMatcher = AppPattern.JS_PATTERN.matcher(ruleUrl)
        var result = ruleUrl                       // ← result 初值 = 整条原始 URL
        while (jsMatcher.find()) {
            if (jsMatcher.start() > start) {
                ruleUrl.substring(start, jsMatcher.start()).trim().let {
                    if (it.isNotEmpty()) {
                        result = it.replace("@result", result)   // ← @result = 上一次结果
                    }
                }
            }
            result = evalJS(jsMatcher.group(2) ?: jsMatcher.group(1), result).toString()
            start = jsMatcher.end()
        }
        if (ruleUrl.length > start) { /* 尾部文本同样做 @result 拼接 */ }
        ruleUrl = result
    }
```

### 4.2 `getAbsoluteURL`：相对 URL 如何补全

```kotlin
// app/src/main/java/io/legado/app/utils/NetworkUtils.kt:161-190
    fun getAbsoluteURL(baseURL: String?, relativePath: String): String {
        if (baseURL.isNullOrEmpty()) return relativePath.trim()
        var absoluteUrl: URL? = null
        try {
            absoluteUrl = URL(baseURL.substringBefore(","))   // ← baseUrl 自带 ",{...}" 也不影响
        } catch (e: Exception) {
            e.printOnDebug()
        }
        return getAbsoluteURL(absoluteUrl, relativePath)
    }

    fun getAbsoluteURL(baseURL: URL?, relativePath: String): String {
        val relativePathTrim = relativePath.trim()
        if (baseURL == null) return relativePathTrim
        if (relativePathTrim.isAbsUrl()) return relativePathTrim
        if (relativePathTrim.isDataUrl()) return relativePathTrim
        if (relativePathTrim.startsWith("javascript")) return ""
        var relativeUrl = relativePathTrim
        try {
            val parseUrl = URL(baseURL, relativePath)          // ← java.net.URL 的 RFC3986 相对解析
            relativeUrl = parseUrl.toString()
            return relativeUrl
        } catch (e: Exception) {
            AppLog.put("网址拼接出错\n${e.localizedMessage}", e)
        }
        return relativeUrl
    }
```

规则（必须逐条复刻）：

| 输入 | 输出 | 依据 |
|---|---|---|
| baseUrl 为空 | `relative.trim()` | `:162` |
| 相对地址是 `http(s)://…` | 原样 | `:178` + `StringExtensions.kt:38-41` |
| 相对地址是 `data:…;base64,…` | 原样 | `:179` |
| 以 `javascript` 开头 | **空串** | `:180` |
| 其它 | `URL(base, rel)` 的结果 | `:183-185` |
| `URL()` 抛异常 | 记录日志并返回**原始相对串** | `:186-189` |
| baseUrl 形如 `https://a.com,{"headers":…}` | 先 `substringBefore(",")` | `:165` |

> 🔶 `URL(base, rel)` 的语义（不是简单拼接！）：`base=https://a.com/x/y`，`rel=1.html` → `https://a.com/x/1.html`；`rel=/1.html` → `https://a.com/1.html`；`rel=//cdn.a.com/1.jpg` → `https://cdn.a.com/1.jpg`。ArkTS 里不能只做 `base + rel`。

**依据**：`utils/NetworkUtils.kt:161-190`；`utils/StringExtensions.kt:38-46`

### 4.3 `baseUrl` 的来源矩阵（与 `bookSourceUrl` 的关系）

`bookSourceUrl` 同时是**书源主键**和**默认 baseUrl**：

```kotlin
// app/src/main/java/io/legado/app/data/entities/BookSource.kt:31-34
data class BookSource(
    // 地址，包括 http/https
    @PrimaryKey
    var bookSourceUrl: String = "",
```
```kotlin
// app/src/main/java/io/legado/app/data/entities/BookSource.kt:110-112
    override fun getKey(): String {
        return bookSourceUrl
    }
```

| 流程 | 传入的 baseUrl | 依据 |
|---|---|---|
| 搜索 | `bookSource.bookSourceUrl` | `WebBook.kt:72` |
| 发现 | `bookSource.bookSourceUrl` | `WebBook.kt:145` |
| 详情 | `bookSource.bookSourceUrl` | `WebBook.kt:224` |
| 目录 | `book.bookUrl` | `WebBook.kt:324` |
| 正文 | `book.tocUrl` | `WebBook.kt:450` |
| 目录翻页/正文翻页 | **不传**（空串） | `BookChapterList.kt:74-79`、`BookContent.kt:86-91` |
| 段评 | `chapter.url` | `ReviewDetailDialog.kt:490` |

> 🔶 发现/搜索的 `baseUrl` 是 **`bookSourceUrl`（可能是站点根，也可能带路径）**，所以 `exploreUrl` 里写 `/list/1.html` 会基于书源 URL 的 origin 补全。书源里常见的是**绝对 URL**（如内置源的 `https://www.example-source.invalid/...`），此时 `getAbsoluteURL` 直接原样返回。

**依据**：`data/entities/BookSource.kt:31-34,110-112`；`model/webBook/WebBook.kt:72,145,224,324,450`

### 4.4 `baseUrl` 的「升级」与 JS 可见性（易错点）

```kotlin
// app/src/main/java/io/legado/app/model/analyzeRule/AnalyzeUrl.kt:253-256
        url = NetworkUtils.getAbsoluteURL(baseUrl, urlNoOption)
        NetworkUtils.getBaseUrl(url)?.let {
            baseUrl = it
        }
```
```kotlin
// app/src/main/java/io/legado/app/utils/NetworkUtils.kt:192-204
    fun getBaseUrl(url: String?): String? {
        url ?: return null
        // A source may wrap a data URL as `https://host@js:'data:...'`.
        val jsIndex = url.indexOf("@js:", ignoreCase = true)
        val urlToParse = if (jsIndex >= 0) url.substring(0, jsIndex) else url
        if (!urlToParse.startsWith("http://", true) &&
            !urlToParse.startsWith("https://", true)
        ) return null
        val parsed = kotlin.runCatching { URL(urlToParse) }.getOrNull() ?: return null
        if (parsed.host.isEmpty()) return null
        return "${urlToParse.substringBefore("://")}://${parsed.authority}"
    }
```

- `getBaseUrl` = `scheme://authority`（**保留端口**，去路径）。
- `AnalyzeUrl` 在解析出绝对 URL 后，把 `baseUrl` 更新成这个站点根，于是：
  - `{{…}}`（阶段 ②）里的 `baseUrl` 是**传入值**（`bookSourceUrl`）；
  - `{"js":"…"}`（阶段 ③）里的 `baseUrl` 是**刚更新的站点根**。
- 另外构造函数入口会先把 baseUrl 里的 `,{...}` 截掉：

```kotlin
// app/src/main/java/io/legado/app/model/analyzeRule/AnalyzeUrl.kt:137-138
        val urlMatcher = paramPattern.matcher(baseUrl)
        if (urlMatcher.find()) baseUrl = baseUrl.substring(0, urlMatcher.start())
```

**依据**：`model/analyzeRule/AnalyzeUrl.kt:137-138,253-256,398,401`；`utils/NetworkUtils.kt:192-204`

### 4.5 URL 选项（`,{...}`）的切分规则

```kotlin
// app/src/main/java/io/legado/app/model/analyzeRule/AnalyzeUrl.kt:250-252
        val urlMatcher = paramPattern.matcher(ruleUrl)
        val urlNoOption =
            if (urlMatcher.find()) ruleUrl.substring(0, urlMatcher.start()) else ruleUrl
```
```kotlin
// app/src/main/java/io/legado/app/model/analyzeRule/AnalyzeUrl.kt:817
        val paramPattern: Pattern = Pattern.compile("\\s*,\\s*(?=\\{)")
```

- 分隔符 = **逗号 + 后面紧跟 `{`**（允许逗号两侧空白）。
- 选项 JSON 从 `urlMatcher.end()` 开始（即 `{` 处），**不参与** `getAbsoluteURL`。
- 常用字段：`method`/`headers`/`body`/`charset`/`retry`/`webView`/`webJs`/`bodyJs`/`timeout`/`followRedirects`/`dnsIp`/`js`/`serverID`/`webViewDelayTime`/`origin`（`AnalyzeUrl.kt:828-884`）。
- `charset` 影响 query/form 编码（`escape` 是特殊值）。

**依据**：`model/analyzeRule/AnalyzeUrl.kt:817,250-252,257-300,828-884`

### 4.6 query 重编码（`{{key}}` 之后才会做，含中文关键词必须注意）

```kotlin
// app/src/main/java/io/legado/app/model/analyzeRule/AnalyzeUrl.kt:309-316
            else -> {
                val pos = url.indexOf('?')
                if (pos != -1) {
                    analyzeQuery(url.substring(pos + 1))
                    urlNoQuery = url.substring(0, pos)
                }
            }
```
```kotlin
// app/src/main/java/io/legado/app/model/analyzeRule/AnalyzeUrl.kt:333-345
    private fun encodeParams(params: String, charset: String?, isQuery: Boolean): String {
        val checkEncoded = charset.isNullOrEmpty()
        val charset = when {
            charset.isNullOrEmpty() -> Charsets.UTF_8
            charset == "escape" -> null
            else -> charset(charset)
        }
        if (isQuery && charset != null) {
            if (NetworkUtils.encodedQuery(params)) {
                return params
            }
            return queryEncoder.encode(params, charset)
        }
```
```kotlin
// app/src/main/java/io/legado/app/model/analyzeRule/AnalyzeUrl.kt:819-820
        private val queryEncoder =
            RFC3986.UNRESERVED.orNew(PercentCodec.of("!$%&()*+,/:;=?@[\\]^`{|}"))
```

行为：

1. 整条 query（`?` 之后全部）做一次「是否已编码」判断；已编码则**原样返回**。
2. 否则用「RFC3986 UNRESERVED + 这串字符」作为「不转义字符集」重编码（即 `+`、`&`、`=`、`?`、`/`、`:` 等保持原样，空格与中文被 `%XX`）：``!$%&()*+,/:;=?@[\]^`{|}``
3. 「是否已编码」判定：白名单 ``a-zA-Z0-9 !$&()*+,-./:;=?@[]^_`{|}~``，且 `%` 后必须跟两位 hex（`NetworkUtils.kt:59-123`）。

> 🔶 这就是为什么 `{{key}}` 里含中文/空格不需要书源自己 encode，但**含 `&`、`=` 的关键词会直接改变 query 结构**（不会被转义）。

**依据**：`model/analyzeRule/AnalyzeUrl.kt:309-316,333-345,819-820`；`utils/NetworkUtils.kt:59-123`

### 4.7 `bookUrlPattern` 的作用

**声明**：

```kotlin
// app/src/main/java/io/legado/app/data/entities/BookSource.kt:42-43
    // 详情页url正则
    var bookUrlPattern: String? = null,
```

**用途 1：搜索时判定「搜索 URL 其实是详情页」**（仅 `isSearch` 分支）：

```kotlin
// app/src/main/java/io/legado/app/model/webBook/BookList.kt:62-81
        if (isSearch) bookSource.bookUrlPattern?.let {
            currentCoroutineContext().ensureActive()
            if (baseUrl.matches(it.toRegex())) {
                Debug.log(bookSource.bookSourceUrl, "≡链接为详情页")
                getInfoItem(bookSource, analyzeRule, analyzeUrl, body, baseUrl, ...)?.let { searchBook ->
                    searchBook.infoHtml = body
                    bookList.add(searchBook)
                }
                return bookList
            }
        }
```

> 注意这里的 `baseUrl` 是**最终响应的 URL**（`res.url`），不是书源 URL（`WebBook.kt:107`）。即：带重定向的搜索，判定的是重定向后的地址。

**用途 2：列表为空时的兜底**：

```kotlin
// app/src/main/java/io/legado/app/model/webBook/BookList.kt:100-101
        if (collections.isEmpty() && bookSource.bookUrlPattern.isNullOrEmpty()) {
            Debug.log(bookSource.bookSourceUrl, "└列表为空,按详情页解析")
```

即：**配了 `bookUrlPattern` 的书源，列表为空时不会兜底当详情页**（避免把详情页误当列表重复解析）。

**用途 3：按书籍链接反查书源（加书架）**：

```kotlin
// app/src/main/java/io/legado/app/ui/main/bookshelf/BookshelfViewModel.kt:90-100
                if (source == null) {
                    for (bookSource in hasBookUrlPattern) { //在所有启用的书源中查找
                        try {
                            val bs = bookSource.getBookSource()!!
                            if (bookUrl.matches(bs.bookUrlPattern!!.toRegex())) {
                                source = bs
                                break
                            }
                        } catch (_: Exception) {
                        }
                    }
                }
```
```sql
-- app/src/main/java/io/legado/app/data/dao/BookSourceDao.kt:180-188
    @get:Query(
        """select bp.* 
        from book_sources b join book_sources_part bp on b.bookSourceUrl = bp.bookSourceUrl
        where b.enabled = 1 
        and trim(b.bookUrlPattern) <> '' 
        and trim(b.bookUrlPattern) <> 'NONE' 
        order by b.customOrder"""
    )
    val hasBookUrlPattern: List<BookSourcePart>
```

**注意**：`bookUrlPattern` **不参与** URL 补全，也不影响 `baseUrl`；它只是「正则字符串」，用 `String.matches(regex)`（**全串匹配**）。另外 `"NONE"` 是「显式声明没有详情页」的约定值（DAO 里被排除）。

**依据**：`data/entities/BookSource.kt:42-43`；`model/webBook/BookList.kt:62-81,100-108`；`ui/main/bookshelf/BookshelfViewModel.kt:90-100`；`data/dao/BookSourceDao.kt:180-188`；`ui/association/AddToBookshelfDialog.kt:131-134`

### 4.8 `{"origin": "..."}`：URL 里指定书源

`UrlOption` 有 `origin` 字段，用于「这条书籍链接属于哪个书源」：

```kotlin
// app/src/main/java/io/legado/app/model/analyzeRule/AnalyzeUrl.kt:834-837
        /**
         * 源Url
         **/
        private var origin: String? = null,
```
```kotlin
// app/src/main/java/io/legado/app/ui/main/bookshelf/BookshelfViewModel.kt:71-83
                val urlMatcher = AnalyzeUrl.paramPattern.matcher(bookUrl)
                if (urlMatcher.find()) { //指定书源
                    val origin = GSON.fromJsonObject<AnalyzeUrl.UrlOption>(
                        bookUrl.substring(urlMatcher.end())
                    ).getOrNull()?.getOrigin()
                    try {
                        origin?.let {
                            appDb.bookSourceDao.getBookSource(it)?.let { bs ->
                                if (bookUrl.matches(bs.bookUrlPattern!!.toRegex())) source = bs
                            }
                        }
                    } catch (_: Exception) {
                    }
                }
```

**依据**：`model/analyzeRule/AnalyzeUrl.kt:834-837,902-908`；`ui/main/bookshelf/BookshelfViewModel.kt:71-86`

---

## 5. 给 ArkTS + V8 重写的等价实现

### 5.1 必须实现的接口（最小集）

```ts
interface AnalyzeUrlInput {
  mUrl: string;                      // searchUrl / explore 的 kind.url / bookUrl / tocUrl / chapterUrl
  key?: string | null;               // 仅搜索
  page?: number | null;              // 仅搜索/发现/段评
  baseUrl: string;                   // 见 §4.3 矩阵
  source: BookSource;                // JS 绑定 source；也提供 getKey()/get/put
  ruleData?: RuleData | Book;        // JS 绑定 book（仅 Book 时非 null）
  chapter?: BookChapter;             // JS 绑定 chapter + java.get('title')
  infoMap?: Map<string,string>;      // 仅发现
}
interface ParsedUrl {
  url: string;          // 已绝对化，含 query 原文
  urlNoQuery: string;   // 不含 query
  encodedQuery?: string;
  encodedForm?: string;
  method: 'GET'|'POST'|'HEAD';
  headerMap: Map<string,string>;
  body?: string;
  charset?: string;
  type?: string;
  webJs?: string; bodyJs?: string; retry: number;
  readTimeoutMs?: number; followRedirects?: boolean; dnsIp?: string;
  ruleUrl: string;      // 替换后的规则串（调试日志用）
}
```

### 5.2 伪代码（严格按 legado 顺序）

```ts
function initUrl(input: AnalyzeUrlInput): ParsedUrl {
  let ruleUrl = input.mUrl;

  // ① @js: / <js></js>   AppPattern.JS_PATTERN
  ruleUrl = analyzeJs(ruleUrl, input);      // 支持 @result 前缀引用

  // ② {{...}} 内嵌 JS（page/key/baseUrl/source/book/infoMap 可见）
  ruleUrl = replaceBraces(ruleUrl, (expr) => {
    const v = evalJs(expr, buildUrlBindings(input));   // 结果: string 原样 / 整数 Double → "%.0f"
    return (v === null || v === undefined) ? '' : String(v);
  });

  // ②.b <1,2,3> 页码列表（page != null 才做；1 起；越界取最后一个）
  if (input.page != null) ruleUrl = replaceAngleBrackets(ruleUrl, input.page);

  // ③ 切 URL 选项：/\s*,\s*(?=\{)/ ，只切第一个
  const { urlPart, optionJson } = splitUrlOption(ruleUrl);
  const option = optionJson ? parseJsonLenient(optionJson) : null;

  // ③.b 绝对化
  let baseUrl = stripUrlOption(input.baseUrl);
  let url = getAbsoluteURL(baseUrl, urlPart);
  baseUrl = getBaseUrl(url) ?? baseUrl;

  // ③.c 应用选项
  let method = mapMethod(option?.method);
  const headerMap = new Map([...sourceHeaders(), ...(option?.headers ?? {})]);
  ...
  if (option?.js) url = String(evalJs(option.js, { ...buildUrlBindings(input), baseUrl, result: url }));

  // ③.d query 重编码（GET/HEAD）
  let urlNoQuery = url, encodedQuery;
  const q = url.indexOf('?');
  if (q !== -1) {
    encodedQuery = encodeQueryIfNeeded(url.slice(q + 1), option?.charset);
    urlNoQuery = url.slice(0, q);
  }
  return { ... };
}
```

### 5.3 移植时最容易踩的 12 个坑

| # | 坑 | 依据 |
|---|---|---|
| 1 | `{{}}` 是**求值 JS**，不是变量替换；`{{page+1}}`、`{{java.encodeURI(key)}}` 必须能跑 | `AnalyzeUrl.kt:218-229` |
| 2 | 整数结果格式化成 `"3"` 而不是 `"3.0"` | `AnalyzeUrl.kt:225` |
| 3 | 空/null 求值结果是**替换成空串**（`innerRule` 无条件 append），不是保留原文；只有「整条 URL 变空」才回退 | `RuleAnalyzer.kt:350-356`、`AnalyzeUrl.kt:229` |
| 4 | 先 `{{}}` 后 `<...>`；`<...>` 只在有 page 时处理 | `AnalyzeUrl.kt:216,231` |
| 5 | URL 选项切分是 `\s*,\s*(?=\{)`，不是「最后一个逗号」 | `AnalyzeUrl.kt:817` |
| 6 | `getAbsoluteURL` 用 `URL(base, rel)` 语义，不是字符串拼接；`javascript:` 返回空串 | `NetworkUtils.kt:175-190` |
| 7 | baseUrl 在解析后会被「升级」为 `scheme://authority`，且两个 JS 钩子看到的 baseUrl 不同 | `AnalyzeUrl.kt:253-256,398` |
| 8 | query 会整体重编码（白名单见 §4.6），含 `&`/`=` 的关键词会破坏参数结构 | `AnalyzeUrl.kt:819-820` |
| 9 | 搜索翻页状态在**引擎**（`searchPage++`），不在规则；翻页失败也要能重试（`fail()` 不推进） | `SearchModel.kt:77`、`ExploreShowViewModel.kt:397,403-407` |
| 10 | `exploreUrl` 文本解析**不 trim、只取前两段、`&&` 也算换行、`\r` 不处理** | `BookSourceExtensions.kt:92-95` |
| 11 | 规则字段里的 `{{...}}` 是另一套（无 `page/key`），不要复用 URL 阶段的求值器 | `AnalyzeRule.kt:896-915,1028-1029` |
| 12 | JS 源（`mainJs` 非空）走完全不同的路径：`{{page}}` **不替换**，`page` 作为函数参数传入 | `WebBook.kt:60-62,136-138`；`JsSourceBook.kt:34,51`；`jsHelp.md:770` |

```kotlin
// app/src/main/java/io/legado/app/model/webBook/WebBook.kt:60-62
        if (bookSource.isJsSource()) {
            return@withContext JsSourceBook.searchAwait(bookSource, key, page, filter)
        }
```
```kotlin
// app/src/main/java/io/legado/app/model/jsSource/JsSourceBook.kt:34
        val json = engine.callFunction("search", listOf("key" to key, "page" to (page ?: 1)))
```

**依据**：见各行号。

---

## 6. 附录：本文引用的源码索引

| 主题 | 文件:行号 |
|---|---|
| exploreUrl 解析（核心） | `app/src/main/java/io/legado/app/help/source/BookSourceExtensions.kt:43-105` |
| ExploreKind 结构 | `app/src/main/java/io/legado/app/data/entities/rule/ExploreKind.kt:6-26` |
| 书源实体字段 | `app/src/main/java/io/legado/app/data/entities/BookSource.kt:31-104` |
| 发现页 DAO | `app/src/main/java/io/legado/app/data/dao/BookSourceDao.kt:86-90` |
| 发现页列表视图 | `app/src/main/java/io/legado/app/data/entities/BookSourcePart.kt:11-26` |
| URL 解析主流程 | `app/src/main/java/io/legado/app/model/analyzeRule/AnalyzeUrl.kt:82-99,135-152,175-183,188-211,216-243,248-317` |
| URL 阶段 JS 绑定 | `app/src/main/java/io/legado/app/model/analyzeRule/AnalyzeUrl.kt:395-424` |
| URL 阶段 get/put | `app/src/main/java/io/legado/app/model/analyzeRule/AnalyzeUrl.kt:426-449` |
| URL 选项结构 | `app/src/main/java/io/legado/app/model/analyzeRule/AnalyzeUrl.kt:828-1031` |
| 正则常量 | `app/src/main/java/io/legado/app/model/analyzeRule/AnalyzeUrl.kt:817-820` |
| 内嵌规则扫描 | `app/src/main/java/io/legado/app/model/analyzeRule/RuleAnalyzer.kt:91-159,300-365` |
| 规则阶段 JS 绑定 | `app/src/main/java/io/legado/app/model/analyzeRule/AnalyzeRule.kt:896-936` |
| 规则阶段 `{{}}`/`@get` | `app/src/main/java/io/legado/app/model/analyzeRule/AnalyzeRule.kt:698-734,776-822,1028-1029` |
| 规则 URL 绝对化 | `app/src/main/java/io/legado/app/model/analyzeRule/AnalyzeRule.kt:282-293,374-380` |
| `URL(...)` 语义 | `app/src/main/java/io/legado/app/utils/NetworkUtils.kt:161-204` |
| 编码判定/白名单 | `app/src/main/java/io/legado/app/utils/NetworkUtils.kt:59-123` |
| `isAbsUrl`/`isDataUrl` | `app/src/main/java/io/legado/app/utils/StringExtensions.kt:38-46` |
| 搜索/发现/详情/目录/正文入口 | `app/src/main/java/io/legado/app/model/webBook/WebBook.kt:53-114,131-185,202-265,297-367,395-509` |
| 列表解析 + bookUrlPattern | `app/src/main/java/io/legado/app/model/webBook/BookList.kt:35-151,165-169,271` |
| 搜索页码 | `app/src/main/java/io/legado/app/model/webBook/SearchModel.kt:41,56-81,88` |
| 发现页码 | `app/src/main/java/io/legado/app/ui/book/explore/ExploreShowViewModel.kt:140-222,359-413` |
| 发现页交互 | `app/src/main/java/io/legado/app/ui/book/explore/ExploreShowActivity.kt:70-93,258-272` |
| 目录翻页 | `app/src/main/java/io/legado/app/data/entities/rule/TocRule.kt:19`；`BookChapterList.kt:68-120,210-226` |
| 正文翻页 | `app/src/main/java/io/legado/app/data/entities/rule/ContentRule.kt:16`；`BookContent.kt:76-109,262-271` |
| 章节 URL 绝对化 | `app/src/main/java/io/legado/app/data/entities/BookChapter.kt:176-187` |
| 旧版变量迁移 | `app/src/main/java/io/legado/app/help/storage/ImportOldData.kt:306-367` |
| JS 源旁路 | `app/src/main/java/io/legado/app/model/jsSource/JsSourceBook.kt:27-57`；`JsSourceConfig.kt:245-260` |
| 官方文档 | `app/src/main/assets/web/help/md/debugHelp.md:7-10`；`ruleHelp.md:234-285`；`jsHelp.md:757-770` |
| 脚本绑定实现 | `modules/rhino/src/main/java/com/script/ScriptBindings.kt:21-55`；`ScriptBindingsExtensions.kt:5-14` |

---

## 7. 明确的「未找到/推测」清单

| 项 | 状态 |
|---|---|
| `{{searchKey}}` / `{{searchPage}}` 在 3.x 运行时的支持 | **未找到**。仅存在于旧数据迁移代码（`ImportOldData.kt:324-325,347-354`）。推测：写在新书源里会被当作未定义 JS 标识符。 |
| 规则字段里的未定义变量行为 | **推测**：Rhino 抛 `ReferenceError`（未见 `try/catch`）。未经运行时验证。 |
| `page == null` 时 JS 里 `page` 是 `null` 还是 `undefined` | **推测**：`javaToJS(null)` → `null`（Rhino 源码不在本仓库，仅有 maven 依赖）。若为 `null` → `{{page}}` 被替换成空串；若为 `undefined` → 抛错。需实测。 |
| `exploreUrl` 是否支持「分组前缀」 | **未找到**任何分组字段/解析；`split("::")` 只取前两段。 |
| `exploreUrl` 文本行是否 trim | **未找到** trim 调用（对比 RSS 有 trim）。 |
| 搜索/发现是否有 `nextPageUrl` 规则 | **未找到**（字段不存在；`nextPageUrl` 仅 RSS/段评）。 |
| `AnalyzeUrl` 对 `urlNoQuery` 是否再做规范化（如合并 `//`、去掉默认端口） | **未找到**。除 query 重编码外无其它规范化。 |
