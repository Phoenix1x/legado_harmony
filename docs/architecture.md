# legado → HarmonyOS 架构设计

> **状态**：参考 · 有效 ｜ 最后核对 2026-10-23

> **本文只回答「怎么做」。**
> 范围、优先级、路线图 → [scope-locked.md](legado-harmony-scope-locked.md)
> 验证体系与实测记录 → [verification-plan.md](verification-plan.md) / [p0-verification-log.md](p0-verification-log.md)
>
> 本文由原 v4.2 设计拆分而来，并吸收了早期的 TTS SDK 核验与工程调研中仍然有效的结论。
> 被删的历史版本见 git 历史。

---

## 0. 技术定位

| 维度 | 结论 |
|---|---|
| **JS 规则引擎** | JSVM-API（`libjsvm.so`，底层 **V8**），纯解释执行零权限 → 存量书源 JS 可原样跑 |
| **同步 JS 语义** | 官方 `requestSync`（API 26 同步阻塞 HTTP）→ 同步/异步阻抗失配由官方接口化解 |
| **UI** | 零复用。KMP/CMP 官方无 OHOS target，102k 行必须重写 |
| **数据层** | Room → RelationalStore（RDB），无 ORM 框架，手写 DAO |
| **TTS** | 系统 `@kit.CoreSpeechKit`（中英文 / 3 音色 / `isBackStage` 后台播放） |
| **HTML 与正则** | 全部下沉 V8（ArkTS 正则对非 ASCII 有缺陷，官方标注"规避方案：暂无"） |
| **后台** | 长时任务 `audioPlayback` + AVSession |

### 0.1 三个决定性的技术事实

1. **JSVM-API 底层是 V8** —— 官方 FAQ 崩溃栈含 `libjsvm.so(v8::internal::Builtin_HandleApiCall...)`、`libv8_shared.so(v8::internal::MarkCompactCollector::...)`
2. **`requestSync` 是官方同步阻塞接口** —— 书源同步语义不需要自建桥（限制：单次 ≤ 50MB、需 `INTERNET`、阻塞当前线程）
3. **系统 TTS 能力比预期强** —— 4 项旧判断被 API 26 SDK 原文推翻（并非仅 zh-CN / 并非单音色 / 有 `onData` / `isBackStage` 是官方参数），详见 §4.7

---

## 1. 项目定位与前提

### 1.1 范围

个人开发与技术验证，**不发布、不上架**。因此：
- 无上架审核约束（在线书源订阅等此前标记的审核红线不再约束设计）
- 无商业合规约束
- **可只针对自己的设备与 API 等级优化**，不必做向下兼容 ← 这是最大红利

⚠️ 若日后对外分享：原 `gedoor/legado` 两名开发者已因侵犯著作权罪被判刑、罚金超 100 万，生态内仓库成片清空（`gedoor/legado` 只剩公告、`Legado-Tauri` 只剩 `rm` 分支）。请自行评估。

### 1.2 基线（✅ 已切换）

基线为 **[`LegadoTeam/legado`](https://github.com/LegadoTeam/legado)** @ `master`（GPL-3.0，2026-09-21 推送），已落盘 `<legado 参考仓库>`。

**规模对比（按源码集，实测）**

| 源码集 | 旧基线 `gfhhhg/legados` | **新基线 LegadoTeam** | 变化 |
|---|---|---|---|
| **`src/main`（正式源码）** | 1018 文件 / 173,217 行 | **1054 文件 / 171,315 行** | 文件 +3.5%，行 −1.1% |
| `src/test`（单元测试） | 3 文件 / 643 行 | **399 文件 / 37,639 行** | **+37,000 行** |
| `src/androidTest` | 6 文件 / 295 行 | **54 文件 / 19,626 行** | +19,300 行 |
| 合计 | 1027 / 174,155 | 1510 / 229,050 | — |

⚠️ **重要纠正**：整体 +47% 文件 / +32% 行**几乎全部来自测试代码**（新增约 450 个测试文件 / 56,000 行）。**正式源码规模基本没变**（甚至略减）。

→ **这意味着移植工作面与旧基线基本相同，但新基线有近 400 个单测可作行为参照** —— 对「功能一致」这个目标极有价值。

**⚠️ Compose 已被完全移除（对本项目是利好）**

| | 旧基线 | **新基线** |
|---|---|---|
| 含 `@Composable` 的文件 | **67** | **0** |
| 引用 `androidx.compose` 的文件 | **81** | **0** |

新基线**回退到 Android View + XML** 体系（`activity-compose` 仍留在版本目录里，但已无实际引用）。

**为什么这对我们是利好**：XML 布局是**声明式树**，与 ArkUI 的声明式结构**同构**，可以较机械地翻译（`Column`/`Row`/`Text` 等一一对应）；而 Compose 是带副作用与重组的命令式模型，转换难度大得多。**新基线的 XML UI 比 Compose 更容易移植到 ArkUI。**

**TTS / 音频子系统（本项目最关心的部分）**

| 文件 | 旧 | **新** |
|---|---|---|
| `HttpReadAloudService.kt` | 23.2 KB | **34.5 KB**（+49%） |
| `TTSReadAloudService.kt` | 8.6 KB | **12.6 KB**（+47%） |
| `AudioPlayService.kt` | 26.2 KB | **35.7 KB**（+37%） |
| `BaseReadAloudService.kt` | 39.9 KB | 37.2 KB（重构） |

`app/service/` 从 12 个文件增至 **21 个**，新增：`AudioCacheService`、`AudioSkipPolicy`、`SpeechFollowState`、`ChapterStopTimer`、`AutoTaskScheduler`、`AutoTaskJobService`、`VideoPlayService`、**`McpService`（MCP/AI）**、`ExportContentSanitizer`、`CheckSourceChapterSelection`。

**⚠️ JS 引擎已更换（重要）**

新基线把 JS 引擎从 `org.mozilla:rhino:1.8.1` 换成了**自行定制的 htmlunit-core-js**：

```toml
# HtmlUnit fork of Rhino
htmlunitCoreJs = "5.3.0-legado.4"
```

- 二进制来自 `mgz0227/htmlunit-core-js` + `mgz0227/htmlunit-rhino-fork`
- 以本地 Maven 形式内置：`third_party/maven/org/htmlunit/htmlunit-core-js/5.3.0-legado.4/`（jar 1.9 MB）
- ⚠️ **`mgz0227` 正是鸿蒙版 legado 的作者** —— 同一个人在维护自定义 Rhino fork

**补丁性质已核实**（`app/src/main/assets/licenses/.../rhinoDiff.txt`）：9 个文件 / +135 −18 行，改动集中在 `MemberBox`、`JavaMembers`、`Context`、`ContextFactory`、`JSFunction`、`BaseFunction`、`NativeGlobal` —— **全是 Java 互操作与 Android API 兼容补丁，零语言特性改动**（无 Parser/Token/Lexer/RegExp/Promise 相关）。

**对本项目的意义**：这些补丁是为 Rhino 的 `java.*`/`Packages.*` Java 反射互操作服务的。**我们走 JSVM(V8) 路线，没有 Java 互操作，这些补丁与我们完全无关——V8 在 JS 语言层面严格更强**，书源脚本只会跑得更好。

**依赖版本升级**（新基线）

| 依赖 | 旧 | **新** |
|---|---|---|
| kotlin | 2.3.10 | **2.4.10** |
| okhttp | 5.3.2 | **5.4.0** |
| jsoup | 1.16.2 | **1.23.2** ⚠️ |
| media3 | 1.8.0 | **1.10.1** |
| room | 2.7.1 | **2.8.4** |
| jsonPath | 2.10.0 | **3.0.0** |
| minSdk | 21 | **23** |

⚠️ **jsoup 从 1.16.2 跳到 1.23.2** —— 旧版本目录原本标注「不要更新版本」并注明原因（上游 [PR #2017](https://github.com/jhy/jsoup/pull/2017) 有破坏性变更，影响 `AnalyzeByJSoup.kt` 与 JsoupXpath）。**新基线已跨过这个变更**，移植时需注意 DOM 解析行为可能有差异。

### 1.3 重要参照：鸿蒙版已存在

[`mgz0227/legado-Harmony`](https://github.com/mgz0227/legado-Harmony)（2181★，v1.0.6.158，2026-09 发布）：**功能完整但源码已闭源**，公开仓库只分发 HAP。

**但它的工程配置仍在仓库里**，本文 §5 的工程结构即参考其逆向结果。关键情报：

- 模块结构：`entry` + `commons/colorLibrary` + `readerLibrary`
- **`compatibleSdkVersion: "5.0.4(16)"` —— 只用到 API 16**
- 依赖仅 3 个：`@ohos/axios`、`dayjs`、`@pura/harmony-utils`

→ **标定意义**：他们在 API 16 上就做出了动态书源/漫画/WebDAV/仿真翻页，而 API 16 连 `MediaSourceLoader`(18+) 都没有。**我们目标 API 26，所有高版本 API 都是净增量。**

---

## 2. 源项目解构

### 2.1 规模

```
正式源码 src/main：1054 个 Kotlin 文件 / 171,315 行
57 Activity · 25 Fragment · 92 Dialog · 0 Compose（Compose 已移除）
```

**顶层包分布**（`io.legado.app`，合计 1053 文件 / 171,058 行）

| 包 | 文件 | 行数 | 占比 | 策略 |
|---|---:|---:|---:|---|
| `ui` | 473 | 92,766 | **54%** | 🔴 全部重写 |
| `help` | 146 | 22,357 | 13% | 🟡 含 JS 桥 |
| `model` | 66 | 17,722 | 10% | 🟡 规则引擎 |
| `utils` | 108 | 10,839 | 6% | 🟢 多为纯逻辑 |
| `lib` | 95 | 7,528 | 4% | 🔴 Android 专用 |
| `service` | 21 | 7,239 | 4% | 🟡 TTS/音频 |
| `data` | 76 | 6,239 | 4% | 🟡 无 ORM |
| `web` | 12 | 1,904 | 1% | 🟡 内置 Web 服务 |
| `api` | 11 | 1,819 | 1% | 🟢 |
| `base` | 19 | 1,561 | 1% | 🟢 |
| `constant` | 14 | 772 | 0.5% | 🟢 |
| `receiver` | 4 | 270 | 0.2% | 🟢 |
| `exception` | 8 | 42 | 0.0% | 🟢 |

**结论：这是重写而非移植。**

**`ui/book` 子域 Top 10**（阅读器是核心中的核心）

| 子域 | 文件 | 行数 |
|---|---:|---:|
| **`read`（阅读器）** | 86 | **22,758** |
| `changesource` | 10 | 3,461 |
| `source`（书源管理） | 13 | 3,306 |
| `toc`（目录） | 20 | 3,097 |
| `manga`（漫画） | 21 | 2,525 |
| `info`（书籍详情） | 6 | 2,424 |
| `import`（导入） | 13 | 1,738 |
| `search` | 7 | 1,365 |
| `manage`（书架管理） | 4 | 1,145 |
| `audio`（音频书） | 5 | 962 |

### 2.2 依赖栈映射

| Android | HarmonyOS 方案 | 难度 |
|---|---|---|
| **Mozilla Rhino** | **JSVM-API（V8）via NAPI** | ✅ 已解 |
| **Jetpack Compose** | ArkUI 声明式（V2 范式） | 🔴 |
| **Room** | `relationalStore`，**无 ORM** | 🟡 脚本生成 |
| **OkHttp** | `@ohos.net.http`（含 `requestSync`/`customMethod`） | 🟢 |
| **Jsoup + JsoupXpath** | **JSVM 内跑 cheerio** | ✅ 零成本 |
| **json-path** | JS 侧 `jsonpath-plus` | ✅ 零成本 |
| **Media3/ExoPlayer** | `AVPlayer`（API 26 有完整播放列表） | ✅ |
| **libarchive** | NAPI + libarchive（或砍掉 rar/7z） | 🟡 |
| **nanohttpd** | 自研或砍掉 | 🟡 |
| **soraEditor** | 普通输入框 | 🟢 |
| **Firebase** | 移除 | 🟢 |

### 2.3 功能全景

**书源类型（9 种位标志）**：视频 · **文本** · 更新失败 · 音频 · **图片（漫画）** · 下载服务 · **本地** · 压缩包 · 临时

**翻页模式（5 种）**：覆盖 · 滑动 · 仿真 · 滚动 · 无动画

**本地格式（5 种）**：TXT · EPUB · MOBI · PDF · UMD

**阅读排版配置（~35 维）**：背景(日间/墨水屏/夜间) · 文字色 · 字号 · 行距 · 字距 · 段首缩进 · 段间距 · 四边内边距 · 页眉/页脚(模式+4边距+3提示位) · 标题字号/模式 · 加粗 · 强调色 · 6 套预设主题

**功能域规模 Top**：`book`(47,005) · `widget`(13,219) · `rss`(6,773) · `main`(5,576) · `debuglog`(5,167)
**`book` 子域 Top**：`read`(20,365) · `source`(5,512) · `readRecord`(3,100) · `manga`(2,718) · `toc`(2,194)

### 2.4 规则引擎的复杂度（核心）

**实测文件规模**（`app/src/main/java/io/legado/app/model/analyzeRule/`）

| 文件 | 新基线 | 旧基线 | 说明 |
|---|---:|---:|---|
| `AnalyzeRule.kt` | **38.1 KB** | 48.4 KB | 规则分发核心（已重构瘦身） |
| `AnalyzeUrl.kt` | **35.4 KB** | 33.4 KB | URL/模板解析 |
| `QueryTTF.java` | 37.9 KB | 37.9 KB | 字体反爬 |
| `AnalyzeByJSoup.kt` | 17.9 KB | 17.9 KB | CSS 选择器 |
| **`ReviewRuleParser.kt`** | **16.3 KB** | — | 🆕 书评规则解析 |
| `RuleAnalyzer.kt` | 14.5 KB | 14.5 KB | 规则求值 |
| `AnalyzeByJSonPath.kt` | 6.1 KB | 6.0 KB | JSONPath |
| `AnalyzeByXPath.kt` | 4.9 KB | 4.9 KB | XPath |
| **`AnalyzeUrlNetworkOptions.kt`** | **4.8 KB** | — | 🆕 URL 网络选项 |
| `AnalyzeByRegex.kt` | 1.9 KB | 1.9 KB | 正则（需下沉 JSVM） |

**JS 桥（`help/JsExtensions.kt`）**

| 指标 | 旧基线 | **新基线** |
|---|---:|---:|
| 文件大小 | 41.5 KB | **45.7 KB** |
| **对外宿主 API** | ~66 | **77** |
| `evalJS` 调用点 | 76 | **80** |
| 含 `@js:` 的文件 | 19 | 18 |

**新增的 11 个 API**：`cacheContent` · `getBatchContext` · `getSourceNavigationContext` · **`lock`** · `readTxtFile` · `refreshBookInfo` · `refreshBookToc` · `refreshContent` · `showBrowser` · **`singleFlight`** · **`tick`**

⚠️ **注意 `lock` / `singleFlight` / `tick` / `cacheContent`** —— 这些是**并发与缓存原语**，说明书源已开始做更复杂的并发协作。它们与 §4.2 的同步桥设计**直接耦合**（`lock` 意味着 JS 侧存在阻塞/协调语义），实现时必须一并考虑。

**其他**

- `BookSource` **27 个字段**（未变），6 组规则：`ruleSearch`/`ruleBookInfo`/`ruleToc`/`ruleContent`/`ruleExplore`/`ruleReview`
- 规则字段：`SearchRule` 11 · `TocRule` 11 · `ContentRule` 12

**规则里嵌着一门小语言**，转换器必须实现完整解析器：

| 语法 | 含义 |
|---|---|
| `\|\|` | 多规则并联取首个非空 |
| `&&` | 多规则串联 |
| `##` | 替换：`规则##正则##替换##` |
| `@CSS:` `@XPath:` `@Json:` `@js:` `@get:` | 定位方式前缀 |
| `$.` `$[` `//` | 自动识别 JSONPath / XPath |
| `{{...}}` | JS 模板插值（可出现在任意字段） |
| `:` 前缀 / `@@` | allInOne 等特殊模式 |

---

## 3. 平台能力映射（Android → HarmonyOS）

| 能力 | Android | HarmonyOS（API 26） | 状态 |
|---|---|---|---|
| **执行书源 JS** | Rhino 1.8.1 | **JSVM-API（V8）**，`libjsvm.so`，API 11+ | ✅ |
| **同步 HTTP** | OkHttp `execute()` | **`requestSync`**，API 26 | ✅ |
| **HTML 解析** | Jsoup | JSVM 内 cheerio | ✅ |
| **数据库** | Room | `relationalStore`（无 ORM） | 🟡 |
| **音频播放** | Media3 ExoPlayer | `AVPlayer` | ✅ |
| **播放列表** | `ConcatenatingMediaSource` | `addPlaybackMediaSource`，API 26 | ✅ |
| **连续倍速** | `PlaybackParameters` | `setPlaybackRate`，API 20+，[0.125,4.0] | ✅ |
| **媒体缓存** | `CacheDataSource` | `enableOfflineCache`(23+) / `MediaSourceLoader`(18+) | ✅ |
| **媒体控制** | `MediaSessionCompat` | `AVSession` | ✅ |
| **后台常驻** | `Service` + 前台通知 | `ContinuousTask` + `AVSession` | ✅ |
| **音频焦点** | `requestAudioFocus` | **无此 API**，改用 `on('audioInterrupt')` + `STREAM_USAGE_AUDIOBOOK` | 🟡 模型不同 |
| **系统 TTS** | `android.speech.tts` | `@kit.CoreSpeechKit`（仅 zh-CN/1 音色/离线） | 🟡 受限 |
| **Cookie** | OkHttp `CookieJar` | **无自动 Jar**，需自建 | 🟡 |
| **WebDAV** | OkHttp 自定义方法 | **`customMethod`**，API 23+（官方明示支持 WebDAV） | ✅ |
| **定时任务** | WorkManager | `workScheduler`（约束严）/ `reminderAgent` | 🟡 |
| **文件访问** | SAF | Picker + `persistPermission` + 每次启动 `activatePermission` | 🟡 |
| **UI** | Compose | ArkUI（V2 范式） | 🔴 重写 |

---

## 4. 关键技术方案（逐难点）

### 4.1 ⭐ JS 规则引擎：JSVM-API（V8）

#### 官方能力

> 通过 JSVM-API，**可以在应用运行期间直接执行动态加载的 JS 代码**。
> —— `napi/jsvm-introduction.md`

| 项 | 值 |
|---|---|
| 头文件 | `<ark_runtime/jsvm.h>` |
| 库 | **`libjsvm.so`** |
| syscap | `SystemCapability.ArkCompiler.JSVM` |
| 起始版本 | **API 11** |

**是 V8 的硬证据**（官方 FAQ 崩溃栈）：
`libjsvm.so(v8impl::...FunctionCallbackWrapper::SetReturnValue...)`、`libjsvm.so(v8::internal::Builtin_HandleApiCall...)`、`/system/lib64/libv8_shared.so(v8::internal::MarkCompactCollector::...)`

**集成架构**（官方确证唯一路径）：
```
ArkTS → import libjsruntime.so → NAPI → C++ → JSVM-API → V8
```

#### 硬约束

| 约束 | 说明 | 对策 |
|---|---|---|
| JIT 默认关闭 | 需 AGC 申请 ACL `ohos.permission.kernel.ALLOW_EXECUTABLE_FORT_MEMORY`；**未获批却声明会导致安装失败** | 🟢 **纯解释零权限**，不申请 |
| WASM 需 JIT | 坚盾模式下全局禁用 | ❌ 排除 |
| syscap 不在 Phone 最小集 | 不在 `phone-syscap-list.md` | `canIUse()` 守卫 |

#### 生命周期硬规范（违反即崩溃）

- `JSVM_Value` **必须在 HandleScope 打开后创建**
- Scope **逆序关闭**；资源顺序 **锁 → VMScope → EnvScope → HandleScope**
- **禁止跨 VM 实例访问 JS 对象**
- 多线程共享 VM **必须** `AcquireLock/ReleaseLock`
- **所有 JSVM-C-API 必须在同一个 js 线程调用**（FAQ §6a）；其他线程须把任务抛到该线程

#### 为什么"自研 ArkTS 解释器"不可行

`arkts-limited-stdlib`（错误码 10605144）禁用：`eval`、`Object.assign/create/defineProperty/defineProperties/freeze/getOwnPropertyDescriptor/getPrototypeOf/hasOwnProperty/is/isExtensible/isFrozen/isSealed/preventExtensions/seal/setPrototypeOf`、`Reflect.*`(9 个)、`Proxy` handler 全部 13 个方法。另不支持 `Symbol()`、`globalThis`、`with`、动态字段声明/访问。

→ **原型链与属性描述符全不可用**。此禁令反向证明 JSVM 是唯一路径。

#### 实测数据（2026-10-18，模拟器 API 26）

| 项 | 实测值 |
|---|---|
| 引擎版本 | **V8 14.4.258.16**，`apiVersion=1` |
| `new Function` / `eval` | **均可用** ✅（JSVM 没有禁掉动态代码） |
| HTML 解析 | 128 KB / 2,753 个标签 → **73 ms** |
| 常驻 VM 1000 次 eval | PSS **+1.3%**（稳态），**0.03 ms/次** |

⚠️ **修正：JSVM 的 V8 被裁掉了 ICU**

| 能力 | 结果 |
|---|---|
| `/\p{L}/u`、`/\p{Script=Han}/u` | ❌ **编译失败**（`GENERIC_FAILURE`） |
| `Intl` 对象 | ❌ 不可用 |
| `String.prototype.normalize` | ❌ 不可用 |
| `Number.toLocaleString` | ✅ 可用（降级实现） |

→ 中文匹配只能用 `[\u4e00-\u9fa5]`；含 `\p{...}` 的书源会**编译期直接失败**，
不是运行时降级，整条规则报废。加载书源时应做语法预检。

**`@js:` 脚本必须借 `eval` 的语义**：

```js
// ❌ 错：函数体没有 return，永远返回 undefined（且不报错，极难定位）
new Function('result', 'java', code)

// ✅ 对：eval 返回最后一行表达式的值，与 legado 行为一致
new Function('__scope__', '__code__', 'with(__scope__){ return eval(__code__); }')
```

### 4.2 ⭐ 同步/异步阻抗失配：用官方 `requestSync` 化解

#### 问题

legado 存量书源是**同步**写法：
```js
var html = java.ajax(url);   // 期望立即返回字符串
```
Android 侧 Rhino 跑在 JVM 上，OkHttp 有 `execute()` 直接阻塞即可。鸿蒙侧 `rcp`/`@ohos.net.http` 常规接口全是 Promise。

#### 官方答案

```ts
requestSync(url: string, options?: HttpRequestOptions): HttpResponse
```
> 发起HTTP网络请求，**同步返回响应结果**。
> (4) 此接口为**同步接口，会阻塞当前线程**直到返回HTTP请求响应结果或错误码。
> **起始版本：26.0.0**

**「同步阻塞」在鸿蒙上是官方认可的模式。**

#### 方案 A ⭐（推荐）：JSVM 在 Worker 内 + 同线程调 `requestSync`

```
[Worker 线程]  ← UI 主线程不受影响
  ArkTS (worker.ets):
    jsruntime.setHttpBridge((url, opts) => http.createHttp().requestSync(url, opts))
    jsruntime.runBookSource(src)
  C++ (同一线程):
    java.ajax 回调 → napi_call_function(httpBridge, url)
      → ArkTS requestSync → 阻塞 Worker 线程 → 返回
    → OH_JSVM_CreateStringUtf8 → 返回 JS
```

**优点**：完全同步、不阻塞 UI、**复用系统网络栈**（代理/DNS/DoH/TLS/`certificatePinning`/`customMethod` 全白送）、无额外依赖。

⚠️ **必须用裸 `@ohos.net.http`** —— 参照工程用的 `@ohos/axios` 封装大概率没有 `requestSync`。

#### 方案 B（退路）：JSVM 在 Worker + C++ libcurl 同步

NDK 明确「**没有提供 ArkTS/JS API 的完整能力**」，不含网络库 → 需自行用 OHOS NDK 工具链交叉编译 libcurl，并自管代理/DNS/TLS/Cookie。

#### 方案 C（备选）：自建阻塞桥

若 A/B 均不可行，回退到专用 JS 线程 + 条件变量。**官方线程规范支持**：

| 官方规则 | 对阻塞桥的意义 |
|---|---|
| 所有 JSVM-C-API 必须在同一 js 线程；其他线程把任务抛过去（FAQ §6a） | HTTP 线程只传 `std::string`，不碰 VM ✅ |
| 「**`OH_JSVM_AcquireLock` 在同一线程中嵌套使用不会造成死锁**」 | 回调内阻塞安全 ✅ |
| 官方给出 `LockWrapper` RAII 封装（`IsLocked` 判断避免重复加锁） | 可直接用 |
| 资源顺序：锁 → VMScope → EnvScope → HandleScope | 严格照做 |

**另**：`callGlobalCallObjectMethod<sup>11+</sup>` 可让 Worker 同步调宿主线程方法（"对Worker线程同步"），但 **timeout 上限 5000ms** 且"方法不能使用 async 修饰"，书源请求常超时 → **不宜作主方案**。

#### 不需要转换书源

既然走同步桥，**存量书源零改动**。写转换器（同步→异步）只在走异步格式路线时才需要，且有两处硬伤：
- **漏加 `await` 是静默错误**（`Promise.length === undefined` → 条件恒为 false，不报错）
- **并行退化**（两个独立请求朴素转换后变串行）

→ **转换器只应作为方案 A/B/C 全部失败后的退路。**

#### 实测数据（2026-10-18）

| 项 | 实测值 |
|---|---|
| `requestSync` 耗时 | **31 ms**（同一 URL 走异步 `request` 是 137 ms） |
| 方法归属 | ⚠️ **`HttpRequest` 的实例方法**，不是 `http.requestSync()` |
| `HttpResponse` 字段 | `result` / `resultType` / `responseCode` —— **没有 headers** |

```ts
// ✅ 正确用法：每个请求自己 createHttp，用完 destroy
const client: http.HttpRequest = http.createHttp();
const resp: http.HttpResponse = client.requestSync(url, { method: http.RequestMethod.GET });
client.destroy();
```

**跨层同步调用已验证**：`JS → C++ → ArkTS requestSync → 真实网络 → 返回` 全链路通，
2,349 字节 HTML、耗时 211 ms、无死锁。书源里的 `java.ajax(url)` 可以按原样同步返回。

**没有 headers 的后果**：拿不到 `Content-Type: charset`，GBK 站点必须用
`expectDataType: ARRAY_BUFFER` → 从 `<meta charset>` 嗅探 → `util.TextDecoder` 解码。
实测 GBK / GB18030 / Big5 / UTF-8 四种解码全部可用（`gb2312` 归一成 `gbk` 更稳）。

### 4.3 HTML 解析与正则：全部下沉 V8

**统一机制**：JSVM 已在手，加载 JS 库只是 `RunScript` 一个 bundle，**零新增架构成本**。

| 需求 | 方案 |
|---|---|
| CSS 选择器 | JSVM 内跑 **cheerio** / css-select / htmlparser2 浏览器版 bundle |
| XPath | libxml2(NAPI) 或 JS 侧 `xpath` 库 |
| JSONPath | JS 侧 `jsonpath-plus` |
| 正则 | **规则里的正则原样跑在 V8 上** |

**为什么正则必须下沉**——ArkTS 引擎有官方记录的缺陷（`arkts-runtime-faq.md`）：

| # | 缺陷 | 后果 |
|---|---|---|
| 1 | **`\b` 对非 ASCII 处理错误** | 🔴 中文场景直接命中，**官方标注"规避方案：暂无"** |
| 2 | **具名捕获组取值错误**：`/(a)(?<b>b)/.exec('ab').groups.b` 得 `'a'` 而非 `'b'` | 🔴 静默错误 |
| 3~7 | 后行断言嵌套、`i` 标志折叠、`lastIndex`、字符类 `-`、`\|` 空匹配 | 🟠 |

**另需注意 Java regex → ECMAScript 不兼容清单**（会让存量规则失效，需**导入期静态扫描**）：

占有量词 `X++`/`*+`/`?+` · 原子组 `(?>X)` · `\Q...\E` · 字符类交/减 `[a-z&&[^bc]]` · 内联标志 `(?i)` · POSIX 类 `\p{Lower}` · `\A`/`\z`/`\Z`/`\G`/`\R`/`\h` · `String.matches()` 整体匹配 vs JS `test()` 部分匹配
⚠️ **高危静默错误**：JS 的 `\v` 是"垂直制表符"，Java 的 `\v` 是"垂直空白类"

→ 需实现 **`RuleNormalizer`**：扫描 + 报告 + 可选自动改写。

#### 实测数据（2026-10-18）

**V8 正则行为（与 ArkTS 对比）**：

| 测试 | V8 结果 | 说明 |
|---|---|---|
| `/(?<year>\d{4})/.exec('年份2026').groups.year` | `2026` | 命名捕获组取值正确（ArkTS 有错值 bug） |
| `/(?<=\u00a5)\d+/.exec('¥99')` | `99` | 后行断言可用 |
| `'a中b文'.match(/[\u4e00-\u9fa5]+/g)` | `中文` | 传统中文区间可用 |
| `'中文中文'.match(/\b中文\b/g)` | `null` | 符合 ECMAScript（`\b` 只认 ASCII 词字符） |
| `/\p{Script=Han}+/gu` | ❌ **编译失败** | ICU 被裁（见 §4.1） |

**书源规则引擎实测覆盖**（自研 `rules.js` + `minidom.js`，跑在 V8 里）：

| 语法 | 实测 |
|---|---|
| `@css:` / 多段下钻 `div.list@li@a@href` | ✅ |
| 索引选择器 `a.1`、`span.3:7:-1`、`span.-1:-3` | ✅ |
| `[attr$=v]` / `[attr~=regex]`（legado 正则语义，非 CSS 单词匹配） | ✅ |
| `##` 正则替换（含捕获组 `$1`） | ✅ |
| `\|\|` 备选 | ✅ |
| `{{page}}` 模板 | ✅ |
| `@json:` + JSONPath `$.a.b[0]` | ✅ |
| `@js:` + `java.get/put` + `result` | ✅ |

端到端实测（某真实书源，真实站点）：
搜索 **100 条** → 详情（`og:novel:*` 属性选择器）→ 目录 **601 章** → 正文 **2,922 字**。
解析耗时：搜索 73 ms（128 KB）、详情 10 ms、目录 68 ms（154 KB）、正文 14 ms。

⚠️ **MiniDom 的一个真实教训**：tokenizer 遇到未闭合标签就 `break`，导致 128 KB 的 HTML
只解析出 46 个标签（期望 2,753）。改成「跳过这个 `<` 继续解析」后修复。
**人工样本永远暴露不了，只有真实站点会触发。**

### 4.4 77 个宿主 API 的落地策略

从 `JsExtensions.kt`(45.7 KB) 实测提取，去重后 **77 个 API 名称**。按难度分四档：

> ⚠️ **新基线新增的 11 个 API 需要额外注意**：`lock` · `singleFlight` · `tick` · `cacheContent` · `getBatchContext` · `getSourceNavigationContext` · `readTxtFile` · `refreshBookInfo` · `refreshBookToc` · `refreshContent` · `showBrowser`
>
> 其中 **`lock` 与 `singleFlight` 是并发原语**，与 §4.2 的同步桥**直接耦合**（`lock` 意味着 JS 侧存在阻塞/协调语义）。实现同步桥时必须一并考虑，不能只做单请求的同步封装。

#### A 档：直通原生（~13 个）
`log`/`logType`/`toast`/`longToast` · `base64Encode`/`base64Decode`/`base64DecodeToByteArray` · `hexEncodeToString`/`hexDecodeToString`/`hexDecodeToByteArray` · `randomUUID` · `encodeURI` · `timeFormat`/`timeFormatUTC` · `androidId`(语义替换) · `getTag`

#### B 档：网络（~7 个）— 含最大陷阱
| API | 方案 |
|---|---|
| `ajax`/`post`/`head` | **同步阻塞桥**（§4.2） |
| `ajaxAll` | 并发批量，全部完成后唤醒 |
| `ajaxTestAll(urlList, timeout, skipRateLimit)` | 并发测速取最快，**须保留 `callTime()` 语义** |
| `connect` | 裸 socket |
| `getCookie` | 自建 `CookieStore`（无自动 Jar） |

#### C 档：编解码/压缩/工具（~16 个）
`strToBytes`/`bytesToStr`（⚠️ **`buffer` 不含 GBK**，中文走 `util.TextDecoder`）· `htmlFormat` · `s2t`/`t2s`(简繁，OpenCC 或自研映射) · `toNumChapter` · `toURL` · `getWebViewUA` · `readFile`/`getFile`/`deleteFile`/`cacheFile` · `downloadFile` · `getTxtInFolder` · `unzipFile`/`getZip*Content`（`@ohos.zlib`，⚠️ 要求 `.zip` 后缀）· `unrarFile`/`un7zFile`/`unArchiveFile`/`getRar*`/`get7z*`（🔴 NAPI + libarchive，**可砍**）

#### D 档：重量级（~10 个）
| API | 难点 | 方案 |
|---|---|---|
| `queryTTF`/`queryBase64TTF`/`replaceFont` | 字体反爬，`QueryTTF.java` **37.9 KB** | 直译 ArkTS，约 **1200~1500 行**（**建议后置**） |
| `webView`/`webViewGetSource`/`webViewGetOverrideUrl` | 需真实 WebView + 跨线程 | ArkWeb + `javaScriptProxy`（**第一版不实现**） |
| `startBrowser`/`startBrowserAwait`/`getVerificationCode` | 交互 | ArkUI 弹窗 |
| `importScript` | 动态加载 JS | JSVM 内递归 `RunScript` |
| `getSource`/`getReadBookConfig*`/`getTheme*` | 宿主状态回读 | 注入只读对象 |
| `openVideoPlayer`/`openUrl` | 播放/跳转 | `AVPlayer`/`want` |

**性能提醒**：每次 JS↔C++↔ArkTS 往返都有数据编组开销，`ajax` 这类高频调用**应在 C++ 侧直接发请求**，不要绕回 ArkTS 层（若走方案 A 则天然同线程，开销可控）。

### 4.5 数据层：Room → RelationalStore

**无 Room 等价物**——ArkTS 装饰器是 ArkUI 专用、**不是注解处理器**，无法编译期生成 DAO；运行时动态映射又被 `Proxy`/`Object.defineProperty` 禁令封死。第三方成熟 ORM 未找到。

**方案：脚本从 Room 实体生成 ArkTS 实体 + DAO 骨架**

```kotlin
// 输入：Kotlin Room 实体
@Entity(tableName = "books")
data class Book(@PrimaryKey var bookUrl: String = "", ...)
```
↓ 脚本生成
```typescript
// 输出：ArkTS 实体 + DAO
export class Book {
  bookUrl: string = '';
  static fromResultSet(rs: relationalStore.ResultSet): Book { /* ... */ }
}
export class BookDao {
  async getByKey(bookUrl: string): Promise<Book | null> {
    const predicates = new relationalStore.RdbPredicates('books');
    predicates.equalTo('bookUrl', bookUrl);
    const rs = await this.store.query(predicates);
    try { return rs.goToFirstRow() ? Book.fromResultSet(rs) : null; }
    finally { rs.close(); }   // 必须手动 close
  }
}
```

| 项 | 说明 |
|---|---|
| **无迁移框架** | `store.version` + 手写 `ALTER TABLE`；无 `RdbOpenCallback`、无 schema 校验 |
| ✅ **个人自用可跳过全部 75 个 schema 版本** | 只建最终态 schema，**省 ~70% 数据层工作量** |
| **单条 < 2MB 硬限制** | 超限后 `getString` 取不到 → 章节内容需分片 |
| **事务** | 「优先用 `createTransaction`(API 14)，不再推荐 `beginTransaction`」 |
| **FTS5 可用** | `pluginLibs`(12+) + `tokenizer`(17+)；⚠️ 中文分词需自编译分词器 `.so` |
| **C++ 标准库隔离** | 系统 `libc++.so`(ns `__h`) vs 应用 `libc++_shared.so`(ns `__n1`) **不可混用** |

### 4.6 网络

**统一用 `@ohos.net.http`**（不必用 rcp）：

| 能力 | 起始版本 | 说明 |
|---|---|---|
| **`requestSync`** | **26** | 同步阻塞请求 ← 同步桥依赖 |
| **`customMethod`** | **23** | **官方明示"例如实现 WebDAV 扩展协议"** |
| `dnsOverHttps` / `dnsServers` | **11** | DoH 与自定义 DNS（**此前误判只有 rcp 支持**） |
| `resumeFrom`/`resumeTo` | 11 | 断点续传 |
| `clientCert` / `certificatePinning` | 11 / 12 | 客户端证书 / 证书锁定 |
| `PATCH` | 26 | 新增方法 |
| `maxLimit` | 11 | 响应上限（默认 5MB，最大 100MB） |

**WebDAV gap 已解决**——此前标记的"首要风险"（`RequestMethod` 枚举不含 PROPFIND/MKCOL/MOVE/COPY）被 `customMethod` 化解，**不必自研 libcurl 兜底**。

**Cookie 仍需自建**：`@ohos.net.http` 只返回原始 `cookies` 字符串（官方明说"开发者可自行处理"）。可用 `WebCookieManager` 与 ArkWeb 共享登录态。

### 4.7 TTS / 朗读子系统

#### 4.7.1 TTS 方案：系统 CoreSpeechKit 为主

**决策**：优先用系统 TTS，不自建 HTTP TTS。以下能力表来自 **API 26 SDK 类型定义原文**核验（非文档推断）。

```typescript
import { textToSpeech } from '@kit.CoreSpeechKit';
```

系统 TTS 是华为闭源 Kit，**不在 OpenHarmony 里**（OpenHarmony 45 个 Kit 无 speech kit）。

**实际能力（API 26 SDK 原文，非文档推断）**：

| 项 | 实际 |
|---|---|
| 语言 | `zh-CN` / `zh_CN`、`en-US` / `en_US` |
| 音色 | `13` 凌晓山女声（推荐，`0` 也可）、`21` 凌飞哲男声（需下载）、`8` Laura 英文女声（需下载） |
| 模式 | 仅离线（`online: 0` 当前不支持） |
| 后台播放 | `extraParams['isBackStage'] = true` |
| 单次长度 | ≤ 10,000 字符 |
| 引擎实例 | 同设备**所有应用合计** ≤ 3 个 |
| 进度回调 | 无字符级；`onComplete` 只有「合成完成 / 播放完成」 |
| 权限 | 公开 API（`isSystemApi: false`），**无 ACL、无需系统签名** |
| 设备 | phone / tablet / 2in1（**不含 wearable / tv**） |
| 模拟器 | **不支持** → TTS 调试必须真机 |

⚠️ **三个官方 FAQ 里的坑（SDK d.ts 未写）**：

- **音量走小艺通道**：只在播报过程中可用音量键调 → 不要试图用 `AudioManager` 预设
- **引擎必须长生命周期**：在 `aboutToDisappear()` 里 `shutdown()` 后再 `createEngine` 会报引擎未初始化（`1002300...`）
- **男声音色 `status: 'GA'` 表示未下载**，直接用会失败 → 先 `listVoices` 查状态，非 `INSTALLED` 则 `downloadVoice`

**引擎方法与回调（API 表面速查）**：

| 方法 | 说明 |
|---|---|
| `setListener(listener: SpeakListener)` | **必须先调**，否则收不到任何回调 |
| `speak(text, params)` | 合成并播放，`text ≤ 10,000` 字符 |
| `stop()` / `isBusy()` / `shutdown()` | 停止 / 忙否 / 释放 |
| `listVoices(params)` | 查询音色与下载状态 |

| 回调 | 关键字段 |
|---|---|
| `onStart` | `audioType='pcm'`、`sampleRate=16000`、`sampleBit=16` |
| `onComplete` | `type`：**0=合成完成 / 1=播放完成** |
| `onStop` | `type`：0=停止合成+播放 / 1=只停播放 |
| `onData` | PCM 块，`SynthesisResponse.sequence` 递增（IPC 可能乱序，官方要求自行排序） |

错误码：`1002300001` 文本超长/为空 · `1002300002` 语言不支持 · `1002300003` 音色不支持 ·
`1002300005` 创建引擎失败 · `1002300008/9/10` 音色下载失败 / 参数错 / 已下载。

#### 实测数据（2026-10-18，模拟器 API 26）

| 项 | 实测值 |
|---|---|
| `createEngine` 耗时 | **644 ms / 901 ms / 1243 ms**（多次测量，冷启动） |
| `speak` → `onStart` | **51~71 ms**（首字延迟，可忽略） |
| 音色状态 | person 13 = **`INSTALLED`**（免下载）、person 21 / 8 = **`GA`**（需下载） |
| `onStart.audioChannel` | 返回 **3**（实际是 16 kHz/16 bit 单声道，体积对得上 32 KB/s；3 的含义待查） |

⚠️ **原估被证伪：「模拟器不支持 TTS」不成立**

实测模拟器上 TTS **完整可用**，且**真的出声**（验证时宿主扬声器能听到中文朗读）。
真机复测的目的因此从「能不能响」变成「音量/音质/耳机切换/锁屏」。

⚠️ **修正：`listVoices` 返回的语言是下划线形式**

| 场景 | 形式 |
|---|---|
| `listVoices` 返回 | `zh_CN` / `en_US`（**下划线**） |
| `createEngine` 入参推荐 | `zh-CN` / `en-US`（**连字符**） |

→ 做音色列表 UI 时必须归一化，否则字符串比较对不上。

⚠️ **`stop()` 与 `speak()` 是竞态**

实测 `onStop` 会**晚于下一次 `speak()` 到达**：

```
+00:20.955 [tts] stop() called
+00:21.026 [tts] onStart rid=pt0-1      ← 新请求已开始
+00:21.023 [tts] onStop rid=short-1     ← 旧请求的停止回调才到
```

→ 朗读控制器**必须串行化**：收到 `onStop` 之后才能发下一段。
且 `onStop` 可能**重复触发**（同一次停止收到 3 个回调），回调要幂等。

#### 4.7.2 两条播放路径互斥：`playType` 决定

`SpeakParams.extraParams['playType']`：

- **`0`** = 仅合成不播报，返回音频流（`onData` 才有数据）
- **`1`** = 合成与播报不返回音频流（**默认值**）

| | **路径 A：`playType:1` 系统播报** | **路径 B：`playType:0` 自播** |
|---|---|---|
| 出声音 | 系统 TTS 经小艺通道 | 自己用 `AudioRenderer` 播 |
| `onData` PCM | ❌ 不返回 | ✅ 16kHz/16bit/mono，带 `sequence` |
| 后台播放依据 | `isBackStage` 参数 | 自己进程播音频 + 长时任务 |
| AVSession | 待验证能否挂上 | 原生适配 |
| 进度控制 | 只能块级 | 精确到毫秒 |
| 缓存 | 不可 | 可（但 PCM 1 小时 = 115 MB，须转码） |

> **切换不是改一个参数，是换一整套播放实现**（+3~4 人日）。
> P0 先验路径 A；失败才投入路径 B。路径 B 的播放器工具箱见 §4.7.3。

**跟随高亮怎么做**：legado 原版本来就是**插值算出来的**，不是真实词边界（源码实测见 §4.7.7）。
系统 TTS 虽无字符回调，但按句/块 `speak()` + `onComplete` 拿块时长后，块内仍可插值
→ **效果不比 Android 原版差**，且实现比"逐句高亮"更平滑。

#### 实测数据（2026-10-18）

**`playType:0` 确认生效**：

```json
{"chunks":38,"bytes":432000,"seqHead":[0,1,2,3,4,5,6,7],"orderOk":true,
 "synthDone":1,"playDone":0}
```

- 38 个分片、432,000 字节 —— 确实有音频流出
- `playDone=0` —— 确实没有播放，符合「只合成不播报」语义
- **`sequence` 实测有序**（38 个分片全有序）；FAQ 警告的乱序本轮未复现，但长文本仍需排序

**路径 A 的实测性能**：

| 指标 | 实测 |
|---|---|
| 播放速度 | 57 字 / 12.3 s ≈ **4.6 字/秒**（≈277 字/分钟） |
| PCM 体积 | 432,000 字节 / 13.5 s = **32 KB/s**（16 kHz/16 bit/单声道） |
| 合成速度 | 60 字 → 13.5 s 音频，耗时 730 ms ≈ **18× 实时** |
| 段间衔接间隙 | **0~1 ms**（串行播放无需额外缓冲） |

→ 4.6 字/秒可直接用于「剩余时间估算」与「逐字高亮插值」（§4.7.7）。

**后台播放实测（路径 A 成立）**：切后台后连续播完 6 段，播放时长与前台几乎一致（偏差 <2%）：

| 段 | 字数 | 前台 | 后台 |
|---|---:|---:|---:|
| 0 | 45 | 10,278 ms | 10,253 ms |
| 1 | 57 | 12,529 ms | 12,490 ms |
| 2 | 57 | 12,135 ms | 12,344 ms |
| 3 | 57 | 12,187 ms | 12,060 ms |
| 4 | 57 | 12,523 ms | 12,547 ms |
| 5 | 27 | 6,534 ms | 6,552 ms |

→ `isBackStage:true` + `AUDIO_PLAYBACK` 连续任务 + AVSession 这套组合**足以支撑后台朗读**，
**不需要回退路径 B**（省下原估的 3~4 人日）。

⚠️ **新增事实：长时朗读的内存模型（30 分钟实测）**

| 指标 | 实测 |
|---|---|
| 连续朗读 | **144/144 段成功、零中断、零超时** |
| PSS | 68.8 MB → **305.7 MB**（+344%） |
| 曲线形状 | **两段式**：前 50 段涨 204 MB（容量扩张），之后稳态 **0.34 MB/段** |
| `shutdown()` 释放 | **−3 MB（等于不释放）** → 泄漏不在引擎内 |
| 分项归因 | ArkTS VM 堆只涨 **+1.1 MB**；增长在 **native 匿名内存**（`RssAnon` 190 MB） |

**修正原判断**：这不是"泄漏"，是「容量扩张后的稳定占用」。
真实模型：**约 280 MB 高原底 + 0.3 MB/段**。

| 连续朗读 | 预计 PSS |
|---|---:|
| 30 分钟 | ~306 MB ✅ 可接受 |
| 1 小时 | ~350 MB ⚠️ |
| 2 小时 | ~440 MB ❌ 接近上限 |

→ **"定期重建引擎"这个对策无效**（`shutdown()` 不释放）。
正确做法是：监控 PSS、超 1 小时给用户提示，而不是盲目重建。

#### 4.7.3 AVPlayer（API 26 能力完整）

| API | 起始版本 |
|---|---|
| **`addPlaybackMediaSource` / `advanceToNextMediaSource` / `advanceToPrevMediaSource` / `clearPlaybackList` / `getMediaSources` / `getCurrentMediaSource` / `onPlaybackContentChanged`** | **26.0.0** |
| `playlistLoopMode` | 26+ |
| `setPlaybackRate(rate: number)` **[0.125, 4.0]** | **20+** |
| `setSpeed(PlaybackSpeed)`（5 档离散） | 9+ |
| `getLoadedTimeRanges` / `getSeekableTimeRanges` | 26.0.0 |
| `onTimedMetaData` | 26.0.0 |
| `getCurrentPresentationTimestamp` | 23+ |
| `setLoudnessGain` | 21+ |

**→ v3.0 里"必须自己管队列"的设计整段删除。** 逐段 mp3 可直接加入播放列表，段间无缝性更好。

**SoundPool 出局**：解码后 **1MB 截断**（≈5.6 秒），且官方明确**不支持后台播放**。

#### 4.7.4 音频焦点

🔴 **`AudioManager` 上不存在 `requestAudioFocus`/`abandonAudioFocus`**。官方原文：

> **当应用开始播放或录制音频时，系统将自动为相应的音频流申请音频焦点。**

由 **`StreamUsage` + 启动顺序**决定。

- 监听：`avPlayer.on('audioInterrupt', (e: audio.InterruptEvent) => {})`，按 `forceType`(FORCE/SHARE) + `hintType`(PAUSE/RESUME/STOP/DUCK/UNDUCK) 分支
- **来电场景系统会给 RESUME（一定 SHARE）** → 「接完电话自动续播」是原生行为
- 有声书设 `usage: audio.StreamUsage.STREAM_USAGE_AUDIOBOOK`（值 12，10+，**只在 initialized 态可设、须在首次 prepare 前**）
- **API 12 就有 AudioSession**：`activateAudioSession({concurrencyMode})`，官方定位正是「**只申请一次焦点、连续播放多条音频流不被中断**」，恰好适配逐段播 mp3

#### 4.7.5 长时任务

✅ **好消息**：`ohos.permission.KEEP_BACKGROUND_RUNNING` 是 **normal + system_grant，不属于受限权限 → 无需 ACL、无需人工审批**。

```json5
// module.json5
"abilities": [{
  "backgroundModes": ["audioPlayback"]   // 小驼峰配置项，非枚举名
}]
```

**约束**：
- Stage 模型**仅 UIAbility 可申请**；**API 20 及以前一个 UIAbility 同时仅 1 个**
- ⚠️ **必须有前台通知，用户删通知即自动停止**
- ⚠️ **系统做业务一致性校验，类型不符会被挂起/终止**
- ⚠️ **停止长时任务时必须同时暂停音频，否则应用被强制终止**
- **API 19 及以前长时任务不发通知**，媒体通知由 AVSession 负责
- 建议把申请推迟到 `onBackground`，避免前台就出现通知

**实测数据（2026-10-18）**：

| 项 | 实测 |
|---|---|
| `startBackgroundRunning(AUDIO_PLAYBACK)` | **34 ms 受理成功** |
| 重复申请 | 返回 **`9800005 Continuous Task verification failed`** |

→ **幂等语义**：同一 UIAbility 只能有一个连续任务，重复申请不是"失败"而是"已存在"，
代码里应当作成功（复用它），否则会被误判成权限问题。

实测后台朗读 30 分钟（144 段），连续任务全程未被取消，
说明 `AUDIO_PLAYBACK` + AVSession 组合通过了系统业务一致性校验。

#### 4.7.6 AVSession

- `createAVSession(context, tag, 'audio')`（10+）：**context 必须是 `UIAbilityContext`**；**一个进程仅允许一个会话**
- `AVMetadata` 的 **`assetId` 必填**，变化会刷新全部元数据、**设空值报 6600101**；`mediaImage` 是 `PixelMap | string`；`duration` 单位 ms
- 回调：`on('play'|'pause'|'stop'|'playNext'|'playPrevious'|'seek'|'setSpeed'|'setLoopMode'|'handleKeyEvent')`
- ✅ **锁屏/通知中心/蓝牙按键自动到位，媒体通知由系统自动生成**

**实测数据（2026-10-18）**：

| 项 | 实测 |
|---|---|
| `createAVSession` + `setAVMetadata` + `activate` | **35 ms** |
| 重复创建 | 返回 **`6600101 session is existed`** |

→ **幂等语义**：一个进程只能有一个会话，重复创建要当"已存在"处理。

⚠️ **补充（SDK 枚举里的硬约束）**：`SYSTEM_CANCEL_AUDIO_PLAYBACK_NOT_USE_AVSESSION = 5` ——
API 20+ 的 `AUDIO_PLAYBACK` 连续任务若**不同时持有 AVSession**，会被系统判定并取消。
两者必须成对申请，缺一不可。

#### 4.7.7 ⭐ 逐字高亮：可实现（源码实测更正）

`HttpReadAloudService.upPlayPos()` 的真实实现是**纯插值估算**：

```kotlin
val sleep = exoPlayer.duration / speakTextLength          // 每字符耗时 = 总时长/文本长度
val start = speakTextLength * exoPlayer.currentPosition / exoPlayer.duration
for (i in start..contentList[nowSpeak].length) {
    ...
    delay(sleep)                                           // 每 sleep 毫秒推进一步
}
```

**Android 的"逐字高亮"本来就是算出来的，不是真实词边界。** → 鸿蒙用 AVPlayer 的 `timeUpdate`（默认 100ms）+ 定时器可完全复现。

**且在 API 26 上有升级空间**：`onTimedMetaData` 若配合带词边界的 TTS 服务，可做到**比 Android 原版更准**。


#### 4.7.8 建议顺手修掉源设计的两个缺陷

**缺陷 1：本地 TTS 一次性灌满队列** → 暂停/切段响应迟钝（`pauseReadAloud` 只能 `stop()` 清空整队列）
→ **改滑动窗口**：只入队「当前段 + 下一段」，用 `onDone` 推进

**缺陷 2：进度同步靠 seek 反推**（语速变化或长句时误差明显）
→ **改按段粒度记录** `(chunkIndex, startOffset, endOffset)`

### 4.8 后台与系统集成

| 能力 | 方案 |
|---|---|
| 长时任务 | `backgroundTaskManager.startBackgroundRunning(context, bgMode, wantAgent)` |
| 媒体控制 | `AVSession` |
| 定时 | `reminderAgentManager`（对齐"自动更新书架"） |
| 后台批处理 | `workScheduler`（⚠️ 约束严，见下） |

⚠️ **`workScheduler` 约束极严**（与 Android WorkManager 差距巨大）：单应用最多 10 个；执行频率按活跃分组（活跃 ≥2h、极少使用 ≥48h、**受限/从未使用禁止**）；**单次回调最长 2 分钟**；Extension 内禁用 backgroundTaskManager/相机/音频/媒体接口。
→ 「缓存全本」必须拆批或改用长时任务。

⚠️ **Worker 会在应用挂起时暂停**（官方原文）→ **后台朗读不能放 Worker**，必须长时任务 + AVPlayer。

⚠️ **文件持久化授权**（与 Android SAF 关键差异）：Picker 只给**临时授权，应用退出或设备重启即清除**。需 `fileShare.persistPermission`（API 11）+ 每次启动对每个 URI 调 `activatePermission`，否则不能用。

---

## 5. 目标架构与工程结构

### 5.1 工程结构

```
legado-harmony/
├── AppScope/app.json5                # bundleName / version / icon
├── hvigor/hvigor-config.json5
├── hvigorfile.ts
├── build-profile.json5               # 模块 + 编译目标
├── oh-package.json5                  # 依赖
│
├── entry/                            # ★ 主 HAP
│   └── src/main/
│       ├── module.json5              # abilities / backgroundModes / 权限
│       ├── ets/
│       │   ├── entryability/EntryAbility.ets
│       │   ├── pages/                # 书架 / 阅读器 / 发现 / 设置
│       │   ├── viewmodel/            # MVVM V2
│       │   └── workers/engine.ets    # ★ 书源引擎 Worker
│       ├── cpp/                      # ★ NAPI：JSVM
│       │   ├── CMakeLists.txt
│       │   ├── napi_init.cpp
│       │   ├── jsvm/                 # VM 生命周期 / LockWrapper
│       │   ├── bridge/               # 77 个宿主 API
│       │   ├── asyncpool/            # 请求池（方案 C 才需要）
│       │   └── types/libjsruntime/index.d.ts
│       └── resources/
│           ├── base/{element,media,profile}/
│           ├── dark/element/         # 深色模式
│           └── rawfile/
│               ├── defaultData/      # ★ httpTTS.json 等可直接搬，零改动
│               └── engine_runtime.js # 注入 java.*/source.*
│
├── core/                             # HAR：领域层（无 UI，可单测）
│   └── src/main/ets/
│       ├── engine/                   # RuleAnalyzer / AnalyzeUrl / RuleNormalizer
│       ├── book/
│       ├── tts/
│       └── parser/
│
├── data/                             # HAR：数据层
│   └── src/main/ets/{rdb,entities,sync}/
│
└── reader/                           # HAR：阅读器
```

**与参照工程的差异**：参照是 `entry` + `commons/colorLibrary` + `readerLibrary`；我们额外拆出 `core`/`data`，因为**规则引擎与数据层希望可单测、不依赖 UI**。

### 5.2 分层原则

```
UI (entry)  ──→  core / data (HAR)  ──→  jsruntime (NAPI) / 系统 Kit
                     ↑ 不依赖 UI，可单测
```

UI 返工不污染业务逻辑——个人项目里这条尤其重要。

### 5.3 关键配置文件

**根 `build-profile.json5`**
```json5
{
  "app": {
    "signingConfigs": [ /* DevEco 生成 */ ],
    "products": [{
      "name": "default",
      "signingConfig": "default",
      "compatibleSdkVersion": "7.0.0(26)",   // ⚠️ 格式按 "5.0.4(16)" 推断，以 DevEco 生成为准
      "runtimeOS": "HarmonyOS"
    }]
  },
  "modules": [
    { "name": "entry", "srcPath": "./entry",
      "targets": [{ "name": "default", "applyToProducts": ["default"] }] },
    { "name": "core", "srcPath": "./core" },
    { "name": "data", "srcPath": "./data" },
    { "name": "reader", "srcPath": "./reader" }
  ]
}
```

**`entry/src/main/module.json5`**
```json5
{
  "module": {
    "name": "entry",
    "type": "entry",
    "abilities": [{
      "name": "EntryAbility",
      "srcEntry": "./ets/entryability/EntryAbility.ets",
      "backgroundModes": ["audioPlayback"]
    }],
    "requestPermissions": [
      { "name": "ohos.permission.INTERNET" },
      { "name": "ohos.permission.KEEP_BACKGROUND_RUNNING" }
    ]
  }
}
```

**`appcore/src/main/cpp/CMakeLists.txt`**（2026-12-11 拆模块后；下为早期原型示意）
```cmake
cmake_minimum_required(VERSION 3.4.1)
project(LegadoJSRuntime)

set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})
add_definitions("-DLOG_DOMAIN=0xd0d0")
add_definitions("-DLOG_TAG=\"legadoJsruntime\"")
include_directories(${NATIVERENDER_ROOT_PATH} ${NATIVERENDER_ROOT_PATH}/include)

add_library(jsruntime SHARED
    napi_init.cpp
    jsvm/vm_manager.cpp
    jsvm/lock_wrapper.cpp
    bridge/net_bridge.cpp
    bridge/codec_bridge.cpp
    bridge/dom_bridge.cpp
)

target_link_libraries(jsruntime PUBLIC
    libace_napi.z.so      # NAPI
    libjsvm.so            # ★ JSVM-API（V8）
    libhilog_ndk.z.so     # 日志
)
```

**`appcore/src/main/ets/types/libp0jsvm.d.ts`**（早期原型为 `libjsruntime`，现实际声明见该文件）
```typescript
export const initEngine: () => void;
export const setHttpBridge: (fn: (url: string, opts: string) => string) => void;
export const runBookSource: (src: string, fnName: string, argsJson: string) => string;
export const destroyEngine: () => void;
```

### 5.4 MVVM V2：ViewModel 移植范式

官方**专门有 MVVM V2 指南**（`ui__state-management__arkts-mvvm-v2.md`），明确用 `@ComponentV2` + V2 装饰器实现 ViewModel。

| Android / Compose | ArkTS V2 |
|---|---|
| `ViewModel` + `StateFlow` | `@ObservedV2` class + `@Trace` |
| `remember { mutableStateOf() }` | `@Local` |
| 构造参数 | `@Param` / `@Once` |
| 回调上抛 | `@Event` |
| `CompositionLocal` | `@Provider` / `@Consumer` |
| `LaunchedEffect` | `@Monitor` / `@Computed` |
| 全局状态 | `AppStorageV2` / `PersistenceV2`（本项目改用自建 `Signal` 观察者，见 `common/Signals.ets`） |

⚠️ **陷阱**：`@Reusable` 与 `@ComponentV2` **混用会导致渲染异常**（触发 `onAppear` 但不触发 `aboutToAppear`）；V2 下 `animateTo` 部分场景异常。

**导航**：`@ohos.router` 已不推荐。官方原文「**从 API version 10 开始，更推荐使用 `NavPathStack`**」。路由表 `resources/base/profile/router_map.json` + `module.json5` 的 `"routerMap": "$profile:router_map"`。

**长列表**：`List` + `LazyForEach` + `IDataSource`。
- **仅 List/ListItemGroup/Grid/Swiper/WaterFlow 支持懒加载**
- **`onDataReloaded` 会重建全部子节点，与 `onScrollIndex` 同用会闪屏 → 官方推荐改用 `onDatasetChange`**
- 子组件尺寸缺失会导致**懒加载失效**

### 5.5 引擎 Worker 骨架

```typescript
// entry/src/main/ets/workers/engine.ets
import { ErrorEvent, MessageEvents, ThreadWorkerGlobalScope, worker } from '@kit.ArkTS';
import { http } from '@kit.NetworkKit';
import jsruntime from 'libjsruntime.so';

const workerPort: ThreadWorkerGlobalScope = worker.workerPort;

// ★ 把同步 HTTP 能力注入 native 层（同线程，同步返回）
jsruntime.setHttpBridge((url: string, opts: string): string => {
  const req = http.createHttp();
  try {
    const resp = req.requestSync(url, JSON.parse(opts));   // API 26，同步阻塞本 Worker 线程
    return JSON.stringify(resp);
  } finally {
    req.destroy();
  }
});

jsruntime.initEngine();

workerPort.onmessage = (e: MessageEvents) => {
  const { src, fn, args } = e.data as Record<string, string>;
  try {
    workerPort.postMessage({ ok: true, result: jsruntime.runBookSource(src, fn, args) });
  } catch (err) {
    workerPort.postMessage({ ok: false, error: (err as Error).message });
  }
};
workerPort.onerror = (err: ErrorEvent) => console.error('engine worker error: ' + err.message);
```

⚠️ 此骨架的**核心假设**（ArkTS 回调注入 native 后同线程同步调用）**必须先 PoC 验证**。

### 5.6 Android → HarmonyOS 工程概念映射

| Android / Gradle | HarmonyOS / hvigor |
|---|---|
| `settings.gradle` | `build-profile.json5` 的 `modules[]` |
| `app/build.gradle` 的 android 块 | `build-profile.json5` 的 `products[]` |
| `gradle/libs.versions.toml` | `oh-package.json5` 的 `dependencies` |
| `AndroidManifest.xml` | **拆两个**：`AppScope/app.json5` + `<module>/src/main/module.json5` |
| `app/src/main/java/**` | `<module>/src/main/ets/**` |
| `app/src/main/res/**` | `<module>/src/main/resources/**` |
| `app/src/main/assets/**` | `<module>/src/main/resources/rawfile/**` |
| `jniLibs`/`cpp` | `<module>/src/main/cpp/**` |
| `./gradlew assembleDebug` → APK | `hvigorw assembleHap` → **HAP** |
| AAR | **HAR**（静态）/ **HSP**（动态） |

---


## 6. 功能一致性设计

> **已并入范围文档**：[scope-locked.md](legado-harmony-scope-locked.md) §六 —— 82 项逐项清单，按 A~T 模块分组。
>
> 本节的「🟢 可省 / 🟡 可降级 / 🔴 不可省」三分法**已被逐项决策取代**：实际做法是每个功能单独判断
> 「删了会不会牵连已有代码」，而不是按"严谨程度"分类。原三分法见 git 历史。

## 7. 实施路线图

> **已并入范围文档**：[scope-locked.md](legado-harmony-scope-locked.md) §五 —— P0 平台验证 / P1 书源核心 / P2 阅读闭环 / P3 听书 / P4 顺手化。
>
> ⚠️ **本节原内容已全部作废**：
>
> | 原内容 | 现状 |
> |---|---|
> | P0 = 数据层 + **AVPlayer 播放列表** + 长时任务 + JSVM | AVPlayer 播放列表**已砍**，改为「系统 TTS 后台验证」 |
> | P2 = **HTTP TTS 全链路**（分段 + AVPlayer 播放列表 + 预取） | 改为**系统 TTS**；书源从 P3 **提到 P1** |
> | 初期范围「地基 3 项」含「TTS 播放链路（AVPlayer + 长时任务 + AVSession）」 | TTS 链路保留，但 AVPlayer 换成 CoreSpeechKit |
> | 合计 **11~14 人周** | N1 86.2 人日（~15~17 周）/ 全程 **173.2 人日** |

---

## 8. 风险登记册

| 风险 | 概率 | 影响 | 对策 |
|---|---|---|---|
| **同步桥在 Worker 内不可行** | 中 | 🔴 致命 | P0 第 1、2 项优先验证；退方案 B（libcurl）或 C（阻塞桥） |
| **UI 102k 行重写** | 确定 | 🔴 高 | 无技术解法；只能砍范围 + 接受 L2/L3 一致度 |
| JSVM 在目标机型不可用 | 低 | 🔴 致命 | `canIUse()` 守卫 + 实测 |
| 系统 TTS 后台无保证 | 高 | 🟡 中 | 以 HTTP TTS 为主路径；TTS 仅产 PCM |
| 存量书源正则不兼容 | **高** | 🟡 中 | `RuleNormalizer` 静态扫描 + 迁移指南 |
| 数据层工作量超预期 | 中 | 🟡 中 | 脚本生成 + 只建用到的表 |
| 2MB 单条限制 | 中 | 🟡 中 | 章节内容分片 |
| `webView.*` 跨线程桥复杂 | 高 | 🟡 低 | 第一版不实现 |
| 应用挂起暂停 Worker | 确定 | 🟡 中 | 后台逻辑不放 Worker |

---

## 9. 待实测清单（文档无法回答）

| # | 项 | 影响 |
|---|---|---|
| 1 | **Worker 内 `@ohos.net.http` / `requestSync` 可用性** | 决定同步桥走 A 还是 B |
| 2 | **JSVM 回调内同线程 NAPI 调 ArkTS 的行为** | 方案 A 的地基 |
| 3 | `requestSync` 在 Worker 内的超时/QoS 行为 | 稳定性 |
| 4 | `enableOfflineCache` 实际缓存粒度 | 缓存方案选择 |
| 5 | `onTimedMetaData` 能否承载 TTS 词边界 | 逐字高亮精度 |
| 6 | `customMethod` 发 PROPFIND 实测 | WebDAV 可用性 |
| 7 | **API 26 的 `compatibleSdkVersion` 确切字符串** | 工程配置（`"7.0.0(26)"` 为推断） |
| 8 | API 26 对应 DevEco / SDK 是否已正式发布 | 能否开工 |
| 9 | `@ohos/axios` 是否也提供同步接口 | 若有不一定要用裸 http |
| 10 | 应用挂起暂停 Worker 对前台朗读的影响 | 边缘场景 |

---

## 附录 A：源工程关键文件索引

> 数值为新基线 `LegadoTeam/legado @ master` 实测

| 文件 | 大小 | 说明 |
|---|---|---|
| `model/analyzeRule/AnalyzeRule.kt` | 38.1 KB | 规则分发核心（旧 48.4 KB，已重构） |
| `model/analyzeRule/AnalyzeUrl.kt` | 35.4 KB | URL/模板解析 |
| `model/analyzeRule/QueryTTF.java` | 37.9 KB | 字体反爬 |
| `model/analyzeRule/AnalyzeByJSoup.kt` | 17.9 KB | CSS 选择器 |
| `model/analyzeRule/ReviewRuleParser.kt` | 16.3 KB | 🆕 书评规则解析 |
| `model/analyzeRule/RuleAnalyzer.kt` | 14.5 KB | 规则求值 |
| `model/analyzeRule/AnalyzeUrlNetworkOptions.kt` | 4.8 KB | 🆕 URL 网络选项 |
| `help/JsExtensions.kt` | **45.7 KB** | **77 个宿主 API** |
| `service/BaseReadAloudService.kt` | 37.2 KB | 朗读基类 |
| `service/HttpReadAloudService.kt` | **34.5 KB** | HTTP TTS（旧 23.2 KB） |
| `service/TTSReadAloudService.kt` | **12.6 KB** | 系统 TTS（旧 8.6 KB） |
| `service/AudioPlayService.kt` | **35.7 KB** | 音频播放（旧 26.2 KB） |
| `assets/defaultData/httpTTS.json` | 10.5 KB | 默认 TTS 引擎 |
| `modules/rhino/` | 32 文件 | JS 引擎封装（鸿蒙侧 → **JSVM/V8**） |
| `third_party/maven/.../htmlunit-core-js/` | 1.9 MB | 🆕 定制 JS 引擎 jar（见 §1.2） |
| `app/src/test/` | 399 文件 / 37,639 行 | 🆕 单元测试（**可作行为参照**） |

## 附录 B：证据材料（可 grep 复核）

| 路径 | 内容 |
|---|---|
| `<本地文档快照>\ohdocs\*.md` | OpenHarmony 官方 API 参考（**159 个**） |
| `<本地文档快照>\hos-docs\*.md` | OpenHarmony 开发指南（**40 个**） |
| `<本地文档快照>\hos-research\` | 华为 Core Speech Kit 官方指南 PDF + TTS codelab 源码 |
| `<本地文档快照>\harmonyos-next-porting-report.md` | 平台能力调研全文（137 KB，含 22 条未证实清单） |
| `<本地文档快照>\hos-research\HarmonyOS-NEXT-有声书-TTS-API调研报告.md` | TTS/音频调研全文（61 KB） |
| `mgz0227/legado-Harmony` 仓库配置 | `build-profile.json5`、`oh-package.json5`、`AppScope/app.json5` 等（**源码已删，配置仍在**） |

## 附录 C：重点官方文档

| 主题 | 文件 |
|---|---|
| JSVM 简介 | `napi__jsvm-introduction.md` |
| **JSVM 线程规范 + LockWrapper** | `napi__jsvm-guidelines.md` |
| **JSVM FAQ（含 §6a 线程约束）** | `napi__jsvm-frequently-questions.md` |
| JSVM 多引擎/Promise/任务队列 | `napi__use-jsvm-runtime-task.md` |
| JSVM 完整 C API（225 个） | `reference__common__capi-jsvm-h.md` |
| **http（requestSync/customMethod）** | `js-apis-http.gitee.md` |
| **AVPlayer（播放列表/倍速）** | `arkts-apis-media-AVPlayer.gitee.md` |
| MediaSource / 缓存 | `arkts-apis-media-MediaSource.gitee.md` |
| Worker 约束 | `reference__apis-arkts__js-apis-worker.md` |
| **MVVM V2 指南** | `ui__state-management__arkts-mvvm-v2.md` |
| 长时任务 | `task-management__continuous-task.md` |
| NAPI 工程结构 | `napi__native-bundle-guidelines.md` |

## 附录 D：参考资料

- [LegadoTeam/legado](https://github.com/LegadoTeam/legado) — 建议基线（活跃维护 fork）
- [mgz0227/legado-Harmony](https://github.com/mgz0227/legado-Harmony) — 已实现的鸿蒙版（闭源，HAP 分发）
- [docs.legadoteam.org 鸿蒙兼容性与异步语义](https://docs.legadoteam.org/advanced/harmony-async.html) — 另一条路线（异步书源格式）的公开架构
- [JSVM-API 简介（华为）](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides-V14/jsvm-introduction-V14)
