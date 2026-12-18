# AGENTS.md

面向在本仓库改代码的 AI agent 与贡献者。这里只写**操作约定、硬约束、代码地图和排障**；项目介绍与使用方式见 [README.md](README.md)，架构与专题见 [README.md §4 文档导航](README.md#4-文档导航)。

> 本仓库是公开脱敏版本：不含真实书源、抓取样本、内置示例源、签名证书或本机路径。所有示例、夹具和文档只使用合成数据（如 `demo.invalid` / `fixture.invalid`）与占位符。

## 0. 30 秒上下文

| 项 | 值 |
|---|---|
| 工程目录 | `legado-harmony/`（bundleName `com.legado.probe`） |
| 目标 | HarmonyOS 7 / API 26；ArkTS + C++ JSVM + 纯 JS 规则引擎 |
| 模块 | `appcore`（HAR，业务核心）/ `entry`（HAP，主 App）/ `probe`（feature HAP，仅 debug 验证台） |
| 主 App 页面 | 书架、搜索、书籍详情、目录、阅读、换源、书源、备份（共 8 个，位于 `entry/src/main/ets/pages/`） |
| 探针 | 以 `probe/src/main/ets/probe/ProbeRunner.ets` 的 `buildProbes()` 为准（当前 15 项）；只保留单测覆盖不了的平台能力 |
| 测试 | hypium 单测位于 `entry/src/ohosTest/ets/test/`，数量以实际运行输出为准；不使用真实书源或用户数据 |
| 设备 | 折叠屏模拟器上验证通用逻辑与宽屏适配；真机只完成过安装 + 快速集，不等于听书验收 |

## 1. 七条硬约束

### 1.1 引擎只能独占一个 Worker

两个 Worker 同时使用 JSVM 会因 C++ 侧进程级静态状态互相覆盖而 **SIGTRAP 崩溃**。所有 JSVM 调用必须走 `JsEngine` 单例（内部串行队列）；**不要新建第二个 Worker 碰 JSVM**。初始化失败也必须先收掉旧 Worker 再重试。

### 1.2 `requestSync` 默认不带 User-Agent

不少站点对无 UA 请求返回**空内容且 HTTP 200**。`engine/HttpFetch.ets` 已统一加 UA，**不要删**。同步请求也没有响应头可读，主路径用 `ARRAY_BUFFER` 自行嗅探 charset，失败时退回 `STRING` 兜底，两条路径都保留。

### 1.3 JSVM 的 V8 没有 ICU

不可用：`\p{L}` / `\p{Script=Han}`（编译期失败）、`Intl`、`String.normalize`。中文范围用 `[\u4e00-\u9fa5]`，数字格式手写。

### 1.4 `@js:` 脚本必须用 `with + return eval`

`new Function('__scope__', '__code__', 'with(__scope__){ return eval(__code__); }')`。直接用 `new Function(code)` 拿不到最后一行表达式的值。宿主对象叫 `java` 是 legado 书源脚本的历史命名，不是 Java 运行时。

### 1.5 ArkTS 不能用 `get` 访问器做派生状态

`@State` 变化时 getter 不会重新求值，会返回 `undefined` 并向下游算出 `NaN`（曾导致正文整段消失）。派生态写成普通静态方法或普通方法，例如 `fontSize()` 而不是 `get fontSize()`；`ReaderTheme` / `AppTheme` 的 token 访问器同理。

### 1.6 `ForEach` / `LazyForEach` 的 key 必须包含所有影响渲染的字段

key 只含 `id` 时数据变化后 ArkUI 可能复用旧节点不重算。书架 key 需含阅读进度 / 布局模式等渲染字段；阅读窗口 key 含章内页号、内容指纹和标题。`@Builder` 的**参数是值传递**，会变化的选中态/数值不能只靠参数传入，要直接读 `this.xxx` 或用 `@Component`；`bindSheet` 内 `Row.onClick` 不触发，可点行用 `Text.onClick` 或 `Button({ type: ButtonType.Normal })` 包裹。

### 1.7 阅读页分页必须按实测高度，不能按字数估算

正确路径：`UIContext.getMeasureUtils().measureTextSize()` 测真实高度 + 二分找断点，`reader/Paginator.ets` 是算法本体。四个必踩点：

- `measureTextSize` 返回值是 **px**，`constraintWidth` 输入是 vp，中间要 `px2vp()`；
- 含 `\n` 的多行文本会多算高度，按段拆分测量再累加（`measurePara`）；
- 正文 `Text` 撑满后默认垂直居中，容器要 `.align(Alignment.TopStart)`；
- 不要在页边界回退找标点，段落允许在页边界截断顺延；页首要先跳过换行。

可用高度从正文区 `onAreaChange` 取，**不要预留顶栏/底栏**（屏幕不显示常驻栏），也不要在 `onAreaChange` 里把面板放进布局流，否则改字号/开面板会反复重排。

## 2. 命令速查

### 2.1 构建、签名与部署

```powershell
cd legado-harmony
devecocli auth login
devecocli signature generate --force
devecocli build                        # debug product：entry + probe
devecocli run --module entry probe     # 装机并启动；探针台是独立 HAP
```

**签名注意**：仓库不包含 `signingConfigs`。`signature generate` 把签名材料写入本机 `build-profile.json5`，但不会替 product 自动补引用；如果产物是 `*-unsigned.hap`，检查 `products[].signingConfig` 是否已指向生成的方案。签名文件、口令与本机路径**不要提交**。

**release 构建**（不构建 probe，也不打进包）：

```powershell
cd legado-harmony
devecocli build --product release --build-mode release
# 产物在 build/outputs/release/，只含 entry + appcore
```

产品隔离完全由 `build-profile.json5` 决定：`products[].buildOption.arkOptions.buildProfileFields.ENABLE_PROBE`（default=true / release=false）控制书架入口显示；`probe` 模块 `applyToProducts: ['default']`。已经装过 debug 包的设备，旧的 probe HAP 不会自动删除，必要时用 `devecocli run --uninstall` 重装。

### 2.1b 跑单元测试（优先用这个）

```bash
tools/run-tests.sh                    # 编译 entry@ohosTest → 装机 → aa test → 汇总
tools/run-tests.sh --device <序列号>
tools/run-tests.sh --case <用例名片段>
```

退出码：`0` 通过、`1` 有失败、`2` 环境未就绪。脚本会先把当前 `rules.js` / `minidom.js` 复制到测试 HAP 的 rawfile（副本被 `.gitignore` 忽略）；**改规则引擎后跑单测，不要读已安装主 App 的 rawfile**。

- 测试文件放在 `entry/src/ohosTest/ets/test/`，并在 `ets/test/List.test.ets` 中 import + 调用，否则不会被发现。
- 业务模块统一 `import { … } from 'appcore'`；新增跨模块导出同步加到 `appcore/Index.ets`。
- 涉及 DB / Settings 用隔离库（如 `Db.init(ctx, 'p0-test-*.db')`），结束后 `Db.close()` + `relationalStore.deleteRdbStore(ctx, name)`；context 用 `getAbilityDelegator().getAppContext().getApplicationContext().createModuleContext('entry')`，不要直接传 `getAppContext()`。
- hypium 断言方法名是 `assertLarger` / `assertLessOrEqual` 等，不是 `assertGreaterThan` 系。
- **全新模拟器首次跑会碰 RDB 的单测前，先手动启动一次主 App**：el2 应用数据目录未初始化时，测试进程可能静默退出且没有崩溃转储。
- 只改注释/文档也跑文档检查：`python tools/check_docs.py --strict-budget`。

### 2.1c 测试数据

书、章节、正文一律由 `appcore/src/main/ets/test/Fixture.ets` 合成（假域名 `fixture.invalid`），或由引擎探针内联合成。探针台的「造测试夹具」/「清理测试夹具」只操作夹具数据；**不要拿真实书源、用户书架或真实进度做测试**。

### 2.2 改完代码必须强制重启

`devecocli run` 不重启已经在运行的进程，会看到旧行为。代码改动验证前执行：

```powershell
hdc shell "aa force-stop com.legado.probe"
hdc shell "aa start -b com.legado.probe -a EntryAbility"
```

### 2.3 设备、日志与取证

```powershell
hdc list targets                          # 模拟器与真机序列号以实际输出为准
hdc shell hilog | Select-String legado    # 实时日志；环形缓冲会冲掉早期日志
```

折叠模拟器可切换形态，切换后分辨率变化，UI 坐标要重取：

```powershell
devecocli emulator fold close --target <序列号>   # 折叠态
devecocli emulator fold open  --target <序列号>   # 展开态
```

取证优先用 App 内「导出」落盘的报告（probe HAP 的沙箱）：

```powershell
hdc file recv /data/app/el2/100/base/com.legado.probe/haps/probe/files/p0-report.txt .\p0-report.txt
```

### 2.4 真机连不上

```powershell
pwsh -File tools/check-device.ps1
```

脚本按 hdc 可用性 → targets → USB 枚举 → 厂商 VID → 驱动问题码 → PnP 插入事件逐层排查。

## 3. 代码地图

```text
legado-harmony/
├── build-profile.json5             产品 default / release 与模块 entry / appcore / probe
├── AppScope/                       应用级配置
├── appcore/                        HAR：业务核心（entry、probe、单测共用）
│   ├── Index.ets                   跨模块唯一出口；新增对外符号必须导出
│   ├── src/main/cpp/napi_init.cpp  JSVM 原生桥接（libp0jsvm.so 的 NAPI 实现）
│   ├── src/main/ets/
│   │   ├── engine/                 JsEngine（单 Worker + 串行队列）、HttpFetch（同步 HTTP/编码）
│   │   ├── workers/JsvmWorker.ets  唯一允许碰 JSVM 的线程；search/searchHtml/bookInfo/toc/content 等命令
│   │   ├── data/                   Db（6 张表与迁移）、Models、Settings（内存缓存 + 异步落库）
│   │   ├── service/                BookService、MultiSearch、SearchMerge、SourceService、SourceCheck、ContentCache、BackupService、TtsService、BackgroundService、AvSessionService
│   │   ├── reader/                 纯逻辑与可注入钩子的阅读模块：Paginator / ReaderTypographer / ParaSplitter / ReaderWindow / BodyTap / ReaderFoot / ReaderNavigator / ReaderSpeaker / Prefetch / NeighborLoader / ReaderTrace
│   │   ├── common/                 主题 token、布局、信号、沉浸式、章号/进度、FileUri、ReaderPrefs
│   │   ├── components/             公共按钮、顶栏、弹窗、空态、阅读页组件、书源添加面板
│   │   └── test/Fixture.ets        合成夹具
│   ├── src/main/resources/rawfile/
│   │   ├── rules.js                书源规则引擎（纯 JS，单文件；语义见 docs/rules-engine.md）
│   │   └── minidom.js              HTML 解析 + CSS 选择器（纯 JS）
│   └── build-profile.json5         sourceOption.workers 必须声明 ./src/main/ets/workers/JsvmWorker.ets
├── entry/                          HAP：主 App + 单测
│   ├── src/main/ets/entryability/EntryAbility.ets、pages/（8 页）、entrybackupability/
│   ├── src/ohosTest/ets/test/      hypium 测试与 List.test.ets
│   └── src/ohosTest/resources/     测试 rawfile 副本（由 run-tests.sh 同步，不入库）
├── probe/                          feature HAP：仅 debug product
│   └── src/main/ets/probe/         ProbeAbility、ProbePage、ProbeRunner、EngineProbe、TtsSelfRenderProbe 等
└── test/                           入库的测试证据（logs/、shots/）；cases/ 为旧 UI 自动化用例，入口已变化
```

**模块边界（违反会编译错或把探针带进 release）：**

- `appcore` 不能 import `entry` / `probe`；`entry`、`probe`、单测都只用 `from 'appcore'`。
- Worker 必须在 `appcore/build-profile.json5` 的 `sourceOption.workers` 声明，`JsEngine` 内用**相对路径** `../workers/JsvmWorker.ets`；开启 `useNormalizedOHMUrl` 时 HAR 内只能相对加载且创建方与 Worker 同包。
- `probe` 的 `ProbeAbility` 与权限由 `probe/src/main/module.json5` 自行声明，不放进 entry 的页面与模块清单；探针台用独立窗口，不 import `Immersive` / `ThemeSync`，避免窗口级静态状态污染主 App。
- 文件上限 800 行（`rules.js` 例外）。算法搬到 `reader/` 或 `service/`，界面搬到 `components/`；页面只留 `@State`、接线与 `build()`，逻辑类通过回调钩子读写页面状态（ArkUI `@State` 只能留在 `@Entry` 组件，不能为搬逻辑而破坏状态观测）。

## 4. 改完怎么验

### 4.0 修 bug 的固定顺序

1. **钉死现象**：写清「操作 → 实际结果 → 期望结果」，能数值化就数值化（页码/字数/毫秒/错误码）；先看日志、报告、`ReaderTrace` 与 §5，区分逻辑错、时序错、视觉错。
2. **读代码定位根因**：从数据/纯逻辑/平台回调/渲染逐层反推；说不出「哪行导致现象」就继续查，别猜。
3. **先写会红的单测**：放在 `entry/src/ohosTest/ets/test/` 并注册；覆盖本次现象与必要边界，不顺手重构。单测覆盖不了的层（平台、时序、视觉）在测试注释或提交说明里写清原因。
4. **验证再提交**：先跑 `tools/run-tests.sh` 全绿，再按需 `devecocli build` + 强制重启 + 模拟器/探针/截图验证；文档改动跑文档检查。**没验证不要写「已修复」。**

### 4.1 按改动范围选择验证

| 改动范围 | 最少验证 |
|---|---|
| 纯文案 / 颜色 / 文档 | 文档跑 `tools/check_docs.py --strict-budget`；界面改动需 `devecocli build` + 强制重启 + 眼看 |
| `reader/` 纯逻辑（分页、窗口、切段、分区、页脚） | `tools/run-tests.sh`（必要时同时跑相关界面走查） |
| `data/` 的 DB / Settings 读写 | 隔离库单测；涉及真实业务链路时自备合法书源回归 |
| `Models` / 表结构 / 迁移 | 单测 + 强制重启后确认数据仍在；同步检查 DDL、迁移、`sourceToJson`、ForEach key |
| `rules.js` / `minidom.js` | 规则引擎单测（基础/内容/分页/缺口）；再自备合法书源做搜索→详情→目录→正文回归；`CACHE_VERSION` 按需 +1 |
| `napi_init.cpp` / Worker / JsEngine | 平台探针 `jsvm`、`v1-engine`；涉及真实网络时自备合法书源回归 |
| TTS / 后台 / 媒体会话 | 探针 `tts-*`、`bg-*`、`tts-self-render`（15 号单跑），并在阅读页走朗读/暂停/继续/停止/换章；真机能力需真机复验 |
| 文件选择器 / 备份恢复 | 手工走：备份到文件 → 检查 JSON → 恢复 → 确认书架/进度；或补对应隔离单测 |
| 交互 / 布局 | 装机肉眼 + 折叠/展开两态 + 截图；这类断言单测盖不住 |

### 4.2 探针台

App 启动进书架，右上角 **「⋯ → 验证台」**（仅 debug product）。搜索框按编号/名称过滤；「快速」跑 `env` / `http-sync` / `v1-engine`（设备环境、同步网络、离线解析 + 串行队列）；「全部」顺序执行并自动跳过标为单跑的项；「停止」在当前项结束后生效；每行「跑」单项重跑；「导出」写 `p0-report.txt`；「书架」结束 `ProbeAbility` 回到主 App。

- `tts-self-render`（当前编号 15）独占音频流，约 30 秒，**只点单行「跑」，不要和其它项同批**。
- 第 9 项后台朗读会主动切后台，屏幕停住是预期。
- 纯逻辑能写单测就不要加探针；新增探针先问能不能放进 `hypium`，平台能力才进 `ProbeRunner.buildProbes()` 并同步 `dispatch()`。

### 4.3 取证纪律

PASS 只给正向证据（回调到达、字节数 >0、时间戳连续）；FAIL 带错误码/原始消息；WARN 用于「系统受理但未证明业务成立」；结论写实测数值，不写「看起来正常」。

## 5. 症状 → 原因 → 解法

| 症状 | 原因 | 解法 |
|---|---|---|
| 改了代码行为没变 | `run` 不重启进程 | `aa force-stop` + `aa start`（§2.2） |
| 搜索 0 条但网络/HTML 正常 | 书源字段未落库、规则收到 `undefined`、legado 方言 `class.` / `tag.` / `id.` 或 `bookList` 的 `@` 链未被识别 | 查 Models / DDL / `sourceToJson`；`evalSingle/resolve/runList` 先 guard；引擎已转换选择器前缀并逐级下钻；补单测 |
| 整页报 `Cannot read property length of undefined` | `JSON.parse` 结果不会补默认值，规则未命中时字段不存在 | 结果一进 ArkTS 就 `BookService.normalizeItem` 补默认值；搜索、并发搜索、换源走同一入口 |
| 正文尾部缺失 / 刷新后旧缓存仍是旧的 | `nextContentUrl` 失效、站点换页或旧缓存不清 | `collectContent` 在规则空/自环/抓取失败时用页面「下一页」链接兜底；抓取或清洗逻辑变了就递增 `ContentCache.CACHE_VERSION`（当前值见源码），并写单测 |
| 朗读高亮漂移、串段、暂停失败或后台停读 | 高亮按时间估算、旧 requestId 的 PCM 串到下一段、暂停中发起 `write()`、后台预取占用长时任务 | 按段 `speak` + 段完成才推进高亮；所有回调校验 `requestId`；`CHANNEL_1` 固定；暂停期间不发起新 `write`；后台不预取；细节改前必读 [docs/tts-media-card.md](docs/tts-media-card.md) |
| 切主题/深色当前页不变，或「深空」要点两遍 | `AppTheme` 颜色藏在静态 getter 中，ArkUI 看不到 `darkSignal` 依赖；主题回调回读尚未落库的 DB | 页面根用 `if (this.ui.dark) { this.pageBody() } else { this.pageBody() }` 强制重建；`ThemeSync.currentTheme()` 的内存态作为唯一事实源，不在同步回调回读 DB |
| 弹窗/选项按钮选中态不刷新，或子组件按钮无反应/报 `this is undefined` | `@Builder` 参数值传递；`@BuilderParam` 直接传方法丢失父上下文；`bindSheet` 内 `Row.onClick` 不触发 | 可变的选中态/数值直接读 `this.xxx`；`@BuilderParam` 用尾随闭包 `Child(){ this.builder() }`；可点行用 `Text.onClick` 或 `Button(Normal)` 包一层 |
| 列表数据变了不更新、行闪烁/错位、体检结果刷错行 | key 缺少渲染字段；异步结果用旧行下标；`ForEach` 全量建节点 | key 含所有渲染字段（含标题/布局模式）；用 `LazyForEach` + 稳定 key；异步结果先校验对象仍是当前行再 `notify` |
| 阅读页留白、末行被裁/被遮、点翻页分区错 | 用字数估算；`measureTextSize` px/vp 混用；含 `\n` 多行多算；容器垂直居中；浮条放进外层 Column；九宫格分母只用了纯正文高度 | 按 §1.7 实测；正文容器 `.align(TopStart)`；浮条放进正文区 `Stack`；九宫格分母 = 正文区高度 + 上下 pad；`clip(true)` 兜底 |
| 跨章滑动闪烁、快速连滑卡住、短章后页面不更新 | 窗口长度会变导致下标平移；用时间窗挡回声会吞真实滑动；短章换章前后目标 index 相同，ArkUI 不重定位 | 保持 `ReaderWindow` 恒长双槽 `[头槽] + 本章页 + [尾槽]` 与 `index = pageIndex + 1`；换章后用 `SwiperController.changeIndex(pageIndex+1,false)`；不要用 `.duration(0)` 改曲线 |
| 弹窗里跳页后旧弹窗压在新页面上 | `bindSheet` 是窗口级 OVERLAY，页面切换时还在收起动画中 | 先关弹窗，延迟约 260ms 等收起结束再 `pushUrl`（`Reader.closeSheetThen`） |
| Worker 启动报文件找不到，或初始化失败一次后进程崩 | HAR 没声明 Worker/用了非相对路径；失败重试前旧 Worker 未终止 | `appcore/build-profile.json5` 声明 `sourceOption.workers`；`JsEngine` 写 `../workers/JsvmWorker.ets`；`terminateWorker()` 先收旧句柄再起新实例 |
| 搜索/体检/换源慢或越搜越卡 | 同步兜底占住唯一引擎队列；全量拷贝/重建；逐条写库；`List+ForEach` 全量建节点 | `MultiSearch` 异步预取 + 增量批次；换源/体检按策略关闭或限制 fallback（搜索页上限见 `Search.ets`）；`Db.batchInsert` 分片事务；`LazyForEach` + 轻量列查询；切换中禁用重搜 |
| 重导同 URL 书源后书架空了 | 旧实现的 DELETE + INSERT 换了 source id，书架 `source_id` 全成孤儿 | `BookService.saveSource` 按 URL 原地 UPDATE，保留 id；不要再改成重建行 |
| 文件选择器选完报 `No such file or directory`，或备份体积偏小 | picker 返回 `file://…` URI，不是普通路径；UTF-16 `length` 不等于 UTF-8 字节数 | 用 `common/FileUri` 的 `openSync/read/stat`；体积用 `util.TextEncoder` 编码后长度；文件名从返回 URI 取 |
| 恢复备份后偏好还是旧的，或单行写库失败/丢数据 | Settings 有内存缓存；RDB 单行上限约 2MB；非事务写入中断无法回滚 | 恢复事务成功后 `Settings.invalidate()`；超过 1.5MB 的正文不缓存但仍返回；批量写用 `Db.batchInsert`/事务；切表结构同步迁移 |
| 改完 PowerShell/源码后中文乱码或脚本语法错误 | PS 5.1 按 ANSI 读无 BOM UTF-8；`Get-Content`/`Set-Content` 会破坏 `.ets` | `.ps1` 存 UTF-8 with BOM；`.ets` / `.js` / `.md` 存 UTF-8 无 BOM；源码用编辑器/写文件工具改，不用 shell 文本替换 |
| `devecocli` 输出大量红字/提示新版，以为失败 | 进度行与 `New version available` 写到 stderr，但退出码是 0 | 看 `$LASTEXITCODE` 或输出里的 `successfully` / `BUILD SUCCESSFUL`；看到成功就停止重试 |
| 冷启动模拟器跑 DB 单测时进程静默退出 | 应用数据目录未初始化，`getRdbStore` 触发底层断言退出（退出码 0、无崩溃转储） | 先启动一次主 App，再跑 `tools/run-tests.sh`；测试用隔离库并正确清理 |

## 6. 禁区

1. **不要写「同步书源 → 异步书源」的自动转换器**：缺一个 `await` 就是静默错误。
2. **不要开第二个 Worker 跑 JSVM**，也不要把 TTS 放进 Worker（后台挂起后会断声）。
3. **不要删 `HttpFetch` 的 UA，不要把 `requestSync` 放到 UI 主线程。**
4. **不要用 `\p{…}` 正则或 `any` / `unknown`**：前者编译期失败，后者违反 ArkTS 规范。
5. **不要把探针代码/页面放回 `entry` 或 `appcore`**：`probe` 只在 debug product 的 feature HAP 中构建。
6. **不要让 `appcore` 反向 import `entry`/`probe`**，新增跨模块符号不要漏 `appcore/Index.ets`。
7. **不要把单行超过约 2MB 的数据写进 RDB**；正文缓存超过上限就不缓存。
8. **不要把真实书源、抓取样本、账号 Cookie、签名文件、口令或本机绝对路径写进代码、测试、文档、截图或提交。** 示例只用 `.invalid` 域名与合成夹具。
9. **不要凭记忆写 HarmonyOS API**：先查 SDK `.d.ts`；语义/参数/错误码查 `devecocli docs search` / `docs read`；查不到就标「待验证」，不要编。
10. **不要把「安装成功 + 快速集通过」表述成「真机听书已验证」**；锁屏/通知卡片、线控、人耳出声、焦点和长时稳定性仍待真机验收。
11. **不要在截图/日志里带用户数据或密钥**；调试临时截图不入库，`legado-harmony/test/` 只保留脱敏证据。
12. **不要提交构建产物或依赖目录**（`build/`、`.hvigor/`、`.cxx/`、`oh_modules/` 等已在 `.gitignore`）。

## 7. 编辑约定与文档维护

| 项 | 约定 |
|---|---|
| 语言与编码 | 对话、注释、文档、提交信息用简体中文；`.ets` / `.js` / `.md` UTF-8 无 BOM；`.ps1` UTF-8 with BOM |
| 提交 | 一次相关改动一次提交；格式 `<类型>: <一句话>`，类型用 `feat` / `fix` / `docs` / `refactor` / `test` / `chore`，说明为什么与影响；提交前自查 `git status`、无密钥/真实数据/构建产物，并按 §4 验证 |
| 代码结构 | 单文件建议不超过 800 行（`rules.js` 例外）；新增业务符号从 `appcore/Index.ets` 导出；页面只保留状态与接线 |
| 规则引擎 | 改 `rules.js` / `minidom.js` 同步更新单测与 [docs/rules-engine.md](docs/rules-engine.md)；改变正文抽取/清洗结果时递增 `ContentCache.CACHE_VERSION` |
| 数据模型 | 改 Models 必须同步 DDL、迁移、`sourceToJson`、ForEach key；改设置项同步 `ReaderPrefs`/`Settings` 的默认值与备份恢复路径 |
| 新增依赖/能力 | 优先用 HarmonyOS 官方 Kit；导入跨层资源注意模块边界；不凭猜测引入外部库 |

### 7.1 文档归属矩阵（唯一维护表）

| 改动 | 必须同步更新的文档 |
|---|---|
| 入口/安装/用户可见功能/已知限制 | [README.md](README.md) |
| 命令/代码地图/硬约束/验证约定/编辑规范 | 本文 `AGENTS.md` |
| 模块边界/数据流/关键设计/缓存与布局机制 | [docs/architecture.md](docs/architecture.md) |
| 书源语法/规则兼容/`exploreUrl`/分页语义 | [docs/rules-engine.md](docs/rules-engine.md) |
| TTS 播放链路/朗读会话/后台/AVSession/验证状态 | [docs/tts-media-card.md](docs/tts-media-card.md) |
| 阶段性排障、评审、性能测量、一次性验证过程 | 不建长期报告文件；结论并入对应主题文档，过程看 `git log` |

当前文档共 5 份（README、AGENTS 与 `docs/` 下 3 份专题）；新增文档必须能说明为何不能并入现有文档。提交前运行：

```bash
python tools/check_docs.py --strict-budget
```

检查器会验证相对链接、Markdown 标题锚点与行数预算（配置见 `docs-check.json`）。链接规范：相对路径 + 锚点；跨文档先给一句话结论再给链接，不复制整段内容。
