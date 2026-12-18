# 书源规则兼容性矩阵

> **状态**：参考 · 有效 ｜ 最后核对 2026-10-18

> 把 legado 的规则语法全集与我们已实现的能力逐项对照。
> 数据来源：baseline 源码（`AnalyzeRule.kt` / `AnalyzeByJSoup.kt` / `AnalyzeByJSonPath.kt`）
> + 本项目实测结果（[p0-verification-log.md](p0-verification-log.md)）。
>
> **用途**：判断"还需要补什么才能读更多书源"，避免凭感觉开工。

---

## 0. 一句话结论

**核心链路（搜索→详情→目录→正文）已完全兼容**，在真实书源上跑通。
缺口集中在三类：**逻辑操作符**（`&&`/`%%`）、**动态变量求值**（`{{}}` 当 JS 跑、`@get:`）、
**少数形态**（`@XPath:`、`exploreUrl` 的 `@js:`、`webJs`）。

按真实书源的出现频率，这些缺口预计影响 **10~20%** 的书源（属长尾）。

---

## 1. 规则前缀

| 语法 | legado 语义 | 依据 | 我们 | 影响 |
|---|---|---|---|---|
| `@CSS:` | CSS 选择器（默认类型） | `AnalyzeRule.kt:665` | ✅ | — |
| `class.xxx` / `tag.xxx` / `id.xxx` | legado 的 JSoup 风格选择器前缀 | `AnalyzeByJSoup` | ✅ **2026-10-18 新增** | 真实书源绝大多数用这个方言；不转换时会被当标签名查，永远 0 条 |
| `bookList` 带 `@` 链（`class.bookbox@class.p10`） | 列表规则也走 `@` 逐级下钻 | `AnalyzeByJSoup.kt` | ✅ **2026-10-18 新增** | 之前整串丢给 CSS 引擎 → 非法选择器 → 0 条 |
| `@Json:` | JSONPath | `AnalyzeRule.kt:680` | ✅ | — |
| `@js:` | 执行 JS 脚本 | `AnalyzeRule.kt` | ✅ | — |
| `@XPath:` | XPath | `AnalyzeRule.kt:675` | ❌ **明确拒绝** | 低（书源里很少用） |
| `@get:key` | 从**上下文变量表**取 `key` 的值 | `AnalyzeRule.kt:718,814` | ✅ | — |
| `@@` | 显式声明"默认模式"，等价去掉 `@@` | `AnalyzeRule.kt:670` | ✅ | — |
| `{{expr}}` | **求值 JS 表达式** | `AnalyzeRule.kt:722` | ✅ 纯标识符走快捷路径，其余跑 JS | — |

> `@get:` 的实现是 `infoVal.insert(0, get(ruleParam[index]))`——直接查变量，不求值。
> 与 `{{}}` 的区别：`@get:` 是**查表**，`{{}}` 是**跑 JS**。

---

## 2. 逻辑操作符

`RuleAnalyzer.splitRule("&&", "||", "%%")` 一次性支持三个（`AnalyzeByJSoup.kt:84`）。

| 操作符 | legado 语义 | 依据 | 我们 | 影响 |
|---|---|---|---|---|
| `\|\|` | **短路**：第一个非空结果就用，后面的不再算 | `AnalyzeByJSoup.kt:100` | ✅ | — |
| `&&` | **顺序拼接**：所有规则的结果依次累加（`addAll`） | `AnalyzeByJSoup.kt:106-109` | ✅ | — |
| `%%` | **按索引交错合并**：`r1[0], r2[0], r1[1], r2[1]…` | `AnalyzeByJSoup.kt:101-106` | ❌ | 低（用法冷门） |

`%%` 的实际代码：

```kotlin
if ("%%" == elementsType) {
    for (i in results[0].indices)
        for (temp in results) if (i < temp.size) textS.add(temp[i])
} else {
    for (temp in results) textS.addAll(temp)
}
```

---

## 3. 取值与替换

| 语法 | legado 语义 | 我们 | 说明 |
|---|---|---|---|
| `@text` / `@html` / `@href` / `@src` | 取节点值 | ✅ | |
| `@attr.xxx` / `@attr(xxx)` | 取属性 | ✅ | |
| 简写 `text` / `href`（无 `@`） | 同上 | ✅ | `ruleToc.chapterUrl = "href"` 靠它 |
| `##正则##替换` | 正则替换，支持 `$1` 捕获组 | ✅ | |
| 索引 `.N` / `.N:M:O` / `.-1:-3` | 按索引取节点 | ✅ | 实测 `span.3:7:-1` 正确 |
| `[attr$=v]` / `[attr~=regex]` | 后缀 / 正则属性匹配 | ✅ | |
| `!` 取反 | 排除某节点 | ❌ 未实现 | 少见 |

---

## 4. 分页与 URL

| 能力 | legado | 我们 | 说明 |
|---|---|---|---|
| `{{page}}` 替换 | ✅（内嵌 JS） | ✅（字符串替换） | 简单变量够用 |
| `nextTocUrl`（目录分页） | ✅ | ✅ | 链式 + 环检测 |
| `nextContentUrl`（正文分页） | ✅ | ✅ | 同上 |
| 「撞到下一章就停」 | ✅ `BookContent.kt:80-83` | ❌ | 兜底保护，缺了可能多抓一页 |
| `exploreUrl` 文本形态 | ✅ `名称::URL`，`&&`/换行 | ✅ | |
| `exploreUrl` JSON 形态 | ✅ `[{title,url}]` | ✅ | |
| `exploreUrl` `@js:` 形态 | ✅ | ❌ | 需真实用例驱动 |
| 相对 URL 补全 | ✅ `getAbsoluteURL`，基准是**当前页** | ✅ | 曾踩过用起始页做基准的 bug |
| 站点 301 换域名（`.org` → `.la`） | ✅ OkHttp 自动跟随 | ❌ | `requestSync` 返回 `code=0` 且无 body（无 headers 可读 `Location`），详情页抓不到；搜索页若本身 200 不受影响 |

---

## 5. 宿主对象（`java` / `source` / `book` / `chapter`）

> 注意：这里的 `java` 是 legado 书源脚本的宿主对象名，**不是 Java 运行时**（见 p0 log §8C.0）。

| API | legado | 我们 | 影响 |
|---|---|---|---|
| `java.get` / `java.put` | 会话变量 | ✅ | |
| `java.ajax(url)` | 同步 HTTP | ✅ | 走 C++ → ArkTS `requestSync` |
| `java.connect(url, opts)` | 带 body 的 POST | ❌ 桩 | **中**（API 型书源常用） |
| `java.md5Encode` | MD5 | ❌ 桩 | 低（个别站点签名用） |
| `source.getLoginHeader` / `putLoginHeader` | 登录态 | ⚠️ 内存态可用 | 缺持久化与真实登录流程 |
| `book.getName` / `getCoverUrl` / `getTotalChapterNum` / `getVariableMap` | 书籍上下文 | ❌ | 中（`@js:` 里常用） |
| `chapter.getIndex` | 章节序号 | ❌ | 低 |
| `cookie.*` | Cookie 管理 | ❌ | 中（需登录的站点） |
| `webJs` | 打开正文前先跑一段 JS（如解密） | ❌ | 低（极少数站点） |

---

## 6. 缺口优先级

按「覆盖书源数 × 实现成本」排序：

| 优先级 | 缺口 | 理由 | 预估成本 |
|---|---|---|---|
| ~~P0~~ | ~~`{{}}` 求值 JS 表达式~~ | ✅ **已完成**（2026-10-18） | — |
| ~~P0~~ | ~~`&&` 顺序拼接~~ | ✅ **已完成** | — |
| ~~P0~~ | ~~`@get:` 上下文变量~~ | ✅ **已完成** | — |
| **P1** | `java.connect`（POST body） | API 型书源必需 | 1~2 天 |
| **P1** | `book.*` / `chapter.*` 上下文对象 | `@js:` 脚本里高频 | 1 天 |
| **P2** | `%%` 交错合并 | 冷门语法 | 2 小时 |
| **P2** | 「撞到下一章就停」 | 兜底保护 | 2 小时 |
| **P3** | `@XPath:` | 书源里极少 | 1~2 天（要写 XPath 引擎） |
| **P3** | `exploreUrl` 的 `@js:` | 需真实用例 | 半天 |
| **P3** | `cookie.*` 持久化 | 需登录的站点占比小 | 2~3 天 |

**P0 三项已全部完成**（连同顺手做的 `@@` 前缀），实测 9/9 断言通过，见
[p0-verification-log.md](p0-verification-log.md) §8K。

剩下的 P1 两项（`java.connect` + `book.*/chapter.*`）主要服务 **API 型与重脚本书源**，
加起来约 2~3 人日，可覆盖剩下的长尾。

---

## 7. 已验证通过的部分（不用再看）

| 能力 | 实测证据 |
|---|---|
| 搜索（HTML + JSON 两种） | 真实书源 100 条结果，字段全对 |
| 详情（含 `[property$=]` / `[property~=]`） | 书名/作者/类别/封面正确 |
| 目录（601 章 + 正则替换） | 章节名带捕获组替换正确 |
| 正文（+ `replaceRegex` 剔广告） | 2,922 字，广告已剔除 |
| 发现页（11 分类） | 15 本书，翻页 URL 正确 |
| 单章多页 / 目录分页 | 链式 3 页 + 环检测 |
| GBK / Big5 编码 | 4 种编码解码正确 |
| `@js:` 脚本（`result` 传递、`java.get/put`） | 4/4 断言 |
| 跨层同步回调（JS→C++→ArkTS→网络） | 2349 字节 HTML |

---

## 8. 维护方式

这份矩阵应该**随实现推进持续更新**：

- 每补一个缺口，把对应行改成 ✅，并在 [p0-verification-log.md](p0-verification-log.md) 里加一条实测
- 新增语法发现时，先在这里记一行（标"待确认语义"），再决定做不做
- **不要凭记忆改这张表**——每条都要有源码行号或实测日志撑着
