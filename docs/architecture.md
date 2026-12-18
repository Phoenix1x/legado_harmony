# 架构与关键机制

本文说明项目**当前**如何分层、关键流程如何协作，面向需要修改代码的人。它不写构建操作（见 [AGENTS.md](../AGENTS.md)）、规则语法细节（见 [规则引擎](rules-engine.md)）或 TTS 验证清单（见 [TTS 与媒体卡片](tts-media-card.md)）。

## 1. 模块与构建隔离

```
entry (HAP: UIAbility + 8 个页面)    probe (feature HAP: 仅 debug 验证台)
         │                                   │
         └──────────────┬────────────────────┘
                        ▼
                 appcore (HAR)
       engine / workers / data / service / reader
       common / components / test / native + JS rawfile
```

| 模块 | 类型 | 职责 |
|---|---|---|
| `appcore` | HAR | 业务核心：JSVM 规则引擎与同步 HTTP、RDB 与偏好、搜索/书源/备份服务、TTS/后台/AVSession、阅读纯逻辑与通用组件；被 `entry`、`probe` 和单测消费 |
| `entry` | HAP（entry） | `EntryAbility`、`EntryBackupAbility`、8 个业务页面和 `ohosTest` 单测；**不包含探针页面或代码** |
| `probe` | HAP（feature） | `ProbeAbility`、`ProbePage`、`ProbeRunner` 与平台能力探针；只挂在 debug product |

- `appcore/Index.ets` 是跨模块唯一导出面；`appcore` 不得反向 import `entry` / `probe`。
- 产品隔离是纯构建配置：`default` 引用 `entry` + `appcore` + `probe`；`release` 只引用 `entry` + `appcore`（probe 的 `applyToProducts` 仅 `default`）。书架上的「验证台」入口由产品级 `ENABLE_PROBE` 字段控制为 `false`。`probe` 的 `ProbeAbility` 用独立窗口，不依赖主 App 的 `Immersive` / `ThemeSync`，退出后主窗口状态不受影响。
- 应用包名 `com.legado.probe`，请求 `ohos.permission.INTERNET` 与 `KEEP_BACKGROUND_RUNNING`，`backgroundModes: ["audioPlayback"]`；书源/备份文件读写走系统文件选择器，不申请存储权限。

## 2. 分层与运行主线

```
pages/*.ets（@State + 绑定 + build）
        │ 调用
service/*（BookService / MultiSearch / SourceService / BackupService / TtsService ...）
        ├── data/*（Db / Models / Settings） ── RDB（legado.db）
        ├── engine/JsEngine ── Worker（JsvmWorker）── C++ JSVM ── rules.js + minidom.js
        └── kit APIs：http / textToSpeech / AudioRenderer / AVSession / 后台任务 / 文件选择器
```

- 页面不直接写 SQL 或拼规则；业务状态由服务层返回，页面只维护渲染所需的 `@State`。
- 阅读页的算法和会话尽量做成不依赖 UI 的类（`reader/*`），通过回调钩子（`SpeakerHooks`、`TypoHooks`、`NavHooks` 等）读写页面状态。ArkUI 的 `@State` 不能搬出 `@Entry` 组件，因此页面层保留状态与接线是刻意设计，不是未拆完。
- 全局信号（`common/Signals.ets`）集中传递深色、内外边距、窗口宽度和前后台状态，避免各页各自订阅系统配置。

## 3. 规则引擎与网络

### 3.1 单 Worker JSVM 门面

`engine/JsEngine.ets` 是唯一引擎入口：单例、独占一个 `ThreadWorker`，所有请求按 FIFO 串行排队。Worker 启动时注入 `minidom.js` 与 `rules.js` 一次；之后只传书源 JSON、参数和请求头。原生 `libp0jsvm.so`（`appcore/src/main/cpp/napi_init.cpp`）通过 JSVM-API 提供脚本求值和宿主同步回调；上层 JS 里的 `java.ajax` 经同步回调再进入 ArkTS 的同步 HTTP。

Worker 初始化必须去重（并发 `init` 共享同一个”进行中”Promise），失败重试前先终止旧 Worker。任何模块都不得另开 Worker 使用 JSVM，原因与约束见 [AGENTS §1.1](../AGENTS.md#11-引擎只能独占一个-worker)。

### 3.2 HTTP 抓取

`engine/HttpFetch.ets` 负责在 Worker 侧同步取书源页面：统一带上 User-Agent，主路径用 `requestSync` 的 `ARRAY_BUFFER` 返回并按字节嗅探 charset，处理 GBK/GB18030/Big5 等编码；`ARRAY_BUFFER` 拿不到数据时退回 `STRING`。同步 API 不能读取响应头、也不跟随 301 换域；异步 HTTP 则会跟随重定向。

单源操作（搜索、详情、目录、正文）由 Worker 内的 `java.ajax` 同步抓取后解析。多源并发搜索把流程拆成两段：

1. ArkTS 用异步 `http` 并发抓取各源搜索页（默认 8 路，单页上限 5 MB，超时 12 秒）；
2. 抓到的 HTML 交给唯一 Worker 的 `searchHtml` 串行解析（每源约 10–50 ms）。

这样网络等待彼此重叠，同时不违反单 Worker 约束。搜索页以 80 ms 合并批次刷新 UI，`SearchMerge` 按「书名 + 作者」增量合并并累计来源数。

### 3.3 兜底与限流

`MultiSearch` 对不符合异步预取条件或抓取失败/解析为空的源提供同步兜底，但同步回退会占用唯一引擎队列：

- 搜索页与书源体检：`FALLBACK_RULE_ONLY`（只兜底「规则内自己发请求」的来源），`maxFallback=8`；
- 换源：`FALLBACK_NEVER`，避免候选切换排在长同步兜底后面；
- 取消控制用 `cancelled` 与 `runSeq` 双重判断，新一轮运行开始后旧轮不会继续排队。

`SourceCheck` 的「体检」只检查搜索级可用性（非 200、0 条为垃圾源）；详情/目录/正文的可用性不在这项体检里。

规则引擎的语法范围、`exploreUrl` 与分页算法详见 [规则引擎](rules-engine.md)。

## 4. 数据与持久化

数据库为 `legado.db`（`data/Db.ets`），启动时幂等建表并补迁移列：

| 表 | 主键 / 唯一约束 | 内容 |
|---|---|---|
| `book_source` | `id`；`url UNIQUE` | 书源名称、入口/搜索/发现 URL、四组规则的 JSON 文本、自定义请求头、启用位 |
| `book` | `id`；`UNIQUE(source_id, book_url)` | 书籍信息、封面、简介、最新章、来源与时间戳 |
| `chapter` | `(book_id, idx)` | 章节目录（标题、章节 URL、库内序号） |
| `progress` | `book_id` | 当前章序号、章内字符偏移与更新时间 |
| `settings` | `key` | 键值偏好（字号、行距、段距、边距、主题、语速、翻页区等） |
| `content_cache` | `url` | 已清洗的章节正文、来源书 ID、字节数、创建/最近使用时间 |

**写入与缓存约定：**

- 单条 RDB 行有约 2 MB 限制。章节等批量写入用 `Db.batchInsert()` 分片，并在事务中执行；`addToShelf`、目录刷新和备份恢复都避免逐条等待。
- `Settings` 用「内存唯一事实源 + 异步落库」：首次 `init` 预载整表，写先更新内存，`flush()` 等待在途写完成；整表恢复后调用 `invalidate()` 清空缓存，让后续读取回源。
- `ContentCache` 缓存完整章节正文（明文，最多 500 条，按最近使用淘汰），单条超 1.5M 字符则跳过缓存但仍返回正文。`CACHE_VERSION` 存在 `settings`；启动或进入阅读时版本不一致会清空正文缓存，抓取/清洗语义变化时必须递增版本。
- 备份（`BackupService`）覆盖 `book_source`、`book`、`chapter`、`progress`、`settings` 五张表，**不含可再生的 `content_cache`**。书源/书籍按原 `id` 保存与恢复，避免联查断裂；用户二次确认后恢复流程先清空再写入，整个恢复包在事务中，失败回滚；成功后作废 `Settings` 内存缓存。

## 5. 书源、搜索与换源

- **导入**：`SourceService` 接受单个书源对象、数组、`{"bookSources":[…]}`；逐条校验 `bookSourceName` / `bookSourceUrl` 并跳过非文本书源。规则对象存为 JSON 文本；`ruleContent` 为字符串时归一成 `{"content": …}`；`header` 兼容字符串和对象。导入整包放入一个事务，同一 URL 由 `BookService.saveSource` **原地 UPDATE**，保留书源 `id` 与书架关联。动态请求头的归一化在 Worker 的规则引擎里执行。
- **搜索**：范围三档（本源 / 前 30 启用源 / 全部启用源），并发抓取 + 单 Worker 解析，结果由 `SearchMerger` 增量合并。点击结果先 `BookService.addToShelf`（详情 + 目录一起入库），再进详情页。
- **换源**：`ChangeSource` 复用 `MultiSearch` 并发搜其它全部启用源，只保留书名匹配候选，由用户选择，不自动换源。切换时抓取新源详情与目录，事务替换书目与章节，优先按章节名（精确 → 去空格 → 包含）映射进度，匹配不到再退回原序号；随后通过进程内信号通知阅读/详情页重新读取本地库。
- **书源体检**：`SourceCheck` + `MultiSearch` 在书源页逐源搜索，不阻塞页面；体检结果按行增量通知。停用/删除垃圾源只作用于当前可见列表口径。

## 6. 阅读器

### 6.1 组成

`pages/Reader.ets` 保留 `@State`、事件接线和构建逻辑，核心逻辑按职责拆分在 `reader/`：

| 模块 | 职责 |
|---|---|
| `ReaderTypographer` / `Paginator` / `ParaSplitter` / `TextMeasure` | 切段、实测段落高度、按可用高度二分分页、按字符偏移重定位 |
| `ReaderWindow` | 恒长双槽页窗口模型（纯函数，invariant 由单测覆盖） |
| `ReaderNavigator` / `NeighborLoader` / `ReaderFetch` | 装章、当前章分页、相邻章预取/抓取、跨章接力与缓存写入 |
| `Prefetch` / `ReaderFetch` | 预取排队与取消；手动刷新/缓存前先取消在途预取 |
| `ReaderSpeaker` | 逐段朗读、高亮、自动翻页、暂停/恢复/停止、定时停止、媒体会话元数据 |
| `BodyTap` / `ReaderFoot` / `ReaderTrace` | 点击分区、页脚进度定位、有限环形事件轨迹（排障用） |
| `components/Reader*` | 正文页、页脚、遮罩、状态占位、书源菜单等 UI |

### 6.2 分页与重排

1. 可用宽高来自正文区域的布局与实际 `onAreaChange`，宽高任一变化都会使段落高度缓存失效并重排；
2. 文本按段落切分，每段用 `measureTextSize` 实测行高（把 px 换算为 vp），二分找到当前页能容纳的最大终点；
3. 段落允许跨页截断，余下文字顺延到下一页，**不在页边界回退找标点**；页面顶部先跳过换行；
4. 正文 `Text` 使用顶对齐，底部不预留常驻栏，分页结果只由当前正文区尺寸决定；朗读进度线/提示条放在正文区的 `Stack` 内，不参与布局高度。

因此在阅读菜单里改字号、行距、段距、边距或旋转/折叠/展开窗口，都会在当前阅读位置附近重新分页；正文不被裁切由 `.clip(true)` 和实测高度共同保证。

### 6.3 恒长双槽与跨章滑动

页面窗口始终由 `ReaderWindow` 构造成：

```
[ 头槽 = 上一章末页 ] + [ 当前章页 0..N-1 ] + [ 尾槽 = 下一章首页 ]
长度恒为 N + 2，Swiper 的 index 恒为 pageIndex + 1
```

槽位内容只由当前章在可读章节中的位置决定。滑入头槽/尾槽后等翻页动画结束（`onAnimationEnd`）再按目标章换窗，不需要搬运旧页或做下标平移，因此从根上避免了跨章闪一帧错位页。相邻章尚未备好时槽位显示提示页（「正在加载… / 已经是最后一章」），不重复本章页面。`ForEach` key 由槽位身份/章内页号 + 内容指纹 + 标题组成，与窗口下标解耦。

换章还负责：当短章前后目标 `index` 恰好相同，ArkUI 不会因 `.index()` 变化重定位，所以换章后由 `ReaderNavigator` 调用 `SwiperController.changeIndex(pageIndex + 1, false)` 强制对齐；自动朗读翻页用 `autoPage` 标记忽略动画中间态，防止与用户翻页/页码回写互相打架。

### 6.4 章节口径与可读序列

- 目录数据保留全部行，但 `common/ChapterIndex` 按标题识别卷名等不可读章节，构建只含可读章节的序列。安全阀：只有全量目录里至少一章能解析出章号才启用过滤；过滤后为空则回退全量目录。目录里卷名显示为「卷名」且不可点，阅读页的窗口、页脚、预取、朗读只使用可读序列。
- 展示「读到哪」时统一用 `common/ChapterNo` 解析标题里的实际章号，`common/ChapterProgress` 拼装文案，详情/书架/阅读菜单/目录共用，避免把数据库行号当作书内章号。
- 失效或无法抓取的正文章会留在本次会话的失败集里，错误页提供重试和跳到下一章。预取抓取前后章优先；手动「刷新本章」用 `force` 绕过缓存重新抓取，供书源规则或站点修正后使用。

## 7. 朗读、后台与媒体会话

TTS 采用 **`playType=0` 只合成 + 应用进程 `AudioRenderer(STREAM_USAGE_AUDIOBOOK)` 自渲染**。原因是通知栏/锁屏媒体卡片由应用进程的媒体音频流触发，AVSession 单独激活只能产生播控中心条目。`ReaderSpeaker` 负责逐段朗读、高亮、自动翻页与定时停止；`TtsService` 负责合成、PCM 队列、渲染、暂停与失败回收；`BackgroundService` 申请和重新申请 `AUDIO_PLAYBACK` 长时任务并注册取消/挂起回调；`AvSessionService` 提供元数据、播放状态（带 position）与播放/暂停/停止/上一章/下一章控制。音频焦点被打断时自动暂停，打断结束只恢复因焦点暂停的朗读。App 进入后台后停止正文预取，避免后台负载与音频长时任务不匹配。

具体链路、不变量与待真机验证项见 [TTS 与媒体卡片](tts-media-card.md)。

## 8. 界面、主题与宽屏

- `common/ReaderTheme.ets` 定义四套阅读主题（纸白 / 暖褐 / 深空 / 竹青）和全 App 中性色的双值 token；字号、行距、段距、边距、主题等偏好存于 `ReaderPrefs` / `Settings`。
- 深色主题是全 App 单一状态：`ThemeSync` 根据系统深浅、用户三态选择（跟随系统 / 开 / 关）与阅读主题推导 `darkSignal`；`EntryAbility` 调 `Immersive.setup`，系统栏图标颜色只由 `ThemeSync.push` 更新，各业务页不分别设置。
- 页面根采用 `if (this.ui.dark) { this.pageBody() } else { this.pageBody() }`，利用条件分支切换触发整棵子树重建，弥补静态 token 方法不建立依赖追踪的问题（见 [AGENTS §5](../AGENTS.md#5-症状-原因-解法)）。
- `common/Layout.ets` 统一宽屏规则：正文铺满窗口可用宽，内容页约 760 vp、弹窗约 620 vp 限宽居中；书架按可用宽计算列数，1 列用横排行卡、`≥2` 列用竖排封面网格。`onAreaChange` 同时监测宽高，供阅读页重排和布局决定。
- 公共组件统一使用 `components/` 下的按钮、顶栏、确认框、提示条、空态、步进行；弹窗里可点行用 `Text.onClick` 或 `Button(Normal)` 包裹，避开 `bindSheet` 的 `Row.onClick` 限制。

## 9. 验证与文档边界

当前验证以模拟器上的 hypium 单测、平台探针和真机快速集为主；具体命令、测试放置规则、探针操作与判据见 [AGENTS.md](../AGENTS.md)。本文只描述已实现的机制；已验证到哪一步、哪些真机项未验以 README 的「验证边界」和 TTS 专题为准。
