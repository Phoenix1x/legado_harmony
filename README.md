# legado-harmony

把 [legado](https://github.com/LegadoTeam/legado)（Android 开源阅读器）的书源阅读体验移植到 **HarmonyOS 7 / API 26** 的个人开发项目，非商用。

本文面向使用者与第一次接手项目的人：说明现在能做什么、不能做什么、如何构建运行。开发约定、代码地图与排障查 [AGENTS.md](AGENTS.md)；系统设计查 [docs/architecture.md](docs/architecture.md)。

> **仓库不携带真实书源、内置示例书源或抓取样本，也不包含签名证书、口令或本机绝对路径。** 请自行导入有权限使用的 legado 书源，并遵守其许可与站点条款。

## 1. 当前能力

| 领域 | 已具备的能力 |
|---|---|
| 书源 | 通过粘贴 JSON、订阅链接或本地 JSON 文件导入；接受单个对象、数组和 `{"bookSources":[…]}` 三种形态，只接收文本书源（`bookSourceType=0`）。支持启用/停用、删除（连带清理该书源下书籍）、同一 URL 覆盖，以及按搜索成功率体检和批量停用/删除垃圾源。 |
| 搜索 | 多个启用书源并发抓取、单 Worker 串行解析，范围可选「本源 / 前 30 源 / 全部源」；结果边搜边出，同名同作者合并并标注命中源数，可中途停止。点结果会加入书架并打开详情。 |
| 书架与详情 | 书架展示阅读进度、支持本地筛选和可见的「⋯」菜单；详情页读取本地库，展示简介与目录入口，可开始/继续阅读、打开目录、换源，刷新详情/目录与移除书籍收在菜单中。 |
| 目录与阅读 | 目录懒加载、本地筛选、定位当前章并标记已缓存章节，卷名/空标题章不可点；正文按实测高度分页，支持左右滑动跨章、点击分区翻页（九宫格 / 左侧回翻）、四套阅读主题，以及字号、行距、段距、页边距调节。 |
| 缓存与预取 | 章节正文缓存、双向预取、手动缓存和「刷新本章」；抓取/清洗逻辑升级后按缓存版本自动失效旧正文。 |
| 朗读 | 系统 TTS 合成、应用自渲染；逐段朗读并高亮当前段、自动翻页、定时停止、真暂停/继续和停止。接入后台长时任务、音频焦点和 AVSession 媒体会话。 |
| 换源与备份 | 换源按书名并发搜索候选，切换后优先按章节名恢复进度；备份把书源、书架、目录、进度和设置写成 JSON 文件，恢复需二次确认并以事务覆盖。 |
| 折叠屏与宽屏 | 正文不限宽，内容页/弹窗限宽居中；书架按可用宽度切换列数与卡片形态；布局随窗口宽度变化重排。 |

### 验证边界

- 主要能力已在**折叠屏模拟器**上验证；开发期真机完成过安装和当时版本的快速集。公开版改用离线引擎探针的新快速集尚未在真机复跑。
- **真机听书链路仍未验收**：通知栏/锁屏媒体卡片、锁屏与耳机线控、人耳出声、来电焦点和长时后台稳定性需要真机实测，快速集通过不等于听书可用。
- 语速控件与偏好已持久化并传入引擎，但 `playType=0` 下系统 TTS 是否响应 `speed` 尚未实证；详见 [TTS 文档](docs/tts-media-card.md)。

### 尚未实现或已知限制

- 没有发现页 UI、搜索历史、独立设置页、底部导航和欢迎页；`exploreUrl` 目前只是规则解析能力。
- 没有书签、笔记、划线、替换净化、词典、字体导入、页眉页脚、字距、亮度、进度条拖拽、选中复制、音量键翻页和翻页动画。
- 书源只支持文本类型；规则引擎与 legado 仍有长尾差异，见 [规则引擎文档](docs/rules-engine.md)。
- 仓库不提供签名配置，首次构建产出的是未签名包；装机前需自行生成签名。

## 2. 快速开始

### 环境

- DevEco Studio（含 HarmonyOS 7 / API 26 SDK）、`devecocli` 和可用的模拟器或真机。
- Windows 上运行 Bash 测试脚本需要 Git Bash / WSL；`devecocli` 命令在 PowerShell 中执行。
- 首次装机前需登录华为开发者账号并生成签名。`signature generate` 只负责生成本机签名材料并写入 `signingConfigs`；若仍产出 unsigned 包，检查目标 product 是否引用了生成的 `signingConfig`。**生成后的签名配置不要提交。**

### 构建与运行

```powershell
cd legado-harmony
devecocli auth login
devecocli signature generate --force
devecocli build                        # debug product：entry + probe
devecocli run --module entry probe     # 装机并启动；探针台在独立的 probe HAP
```

只检查能否编译时，可先跑 `devecocli build` 看构建结果。

**release 包不含探针台：**

```powershell
cd legado-harmony
devecocli build --product release --build-mode release
# 产物目录：build/outputs/release/，只包含 entry + appcore
```

`probe` 模块通过 `applyToProducts: ['default']` 与产品级 `ENABLE_PROBE=false` 隔离，不参与 release 构建，也不会打进 release 包。

### 改了代码要强制重启

`devecocli run` 不会重启已在运行的进程；否则看到的是旧行为：

```powershell
hdc shell "aa force-stop com.legado.probe"
hdc shell "aa start -b com.legado.probe -a EntryAbility"
```

### 首次使用

App 启动进入书架。右上角 **「书源」→「添加书源」**，用「粘贴 JSON」「订阅链接」或「本地文件」导入书源；回到书架点 **「+ 搜索」** 开始找书。点击搜索结果会连同目录一起加入书架并进入详情页。

### 跑测试

```bash
tools/run-tests.sh                          # 编译 ohosTest → 装设备 → 执行 → 汇总
tools/run-tests.sh --device <序列号>         # 指定设备
tools/run-tests.sh --case <用例名片段>       # 只过滤匹配的用例
```

退出码：`0` 全过，`1` 有失败，`2` 环境未就绪（找不到 DevEco/设备、无测试摘要等）。测试跑在设备侧，纯逻辑改动优先跑单测。**全新模拟器第一次跑 RDB 单测前，先在设备上启动一次主 App** 初始化应用数据目录。

文档检查不需要设备：

```bash
python tools/check_docs.py --strict-budget
```

## 3. 项目结构

```text
legado_harmony/
├── README.md                   # 使用者入口
├── AGENTS.md                   # 开发约定、命令、代码地图与文档归属矩阵
├── docs-check.json             # 文档链接与篇幅预算
├── docs/
│   ├── architecture.md         # 当前架构与关键流程
│   ├── rules-engine.md         # 书源规则兼容性、分页语义与缺口
│   └── tts-media-card.md       # TTS 自渲染、朗读会话与媒体卡片
├── legado-harmony/             # HarmonyOS 工程（bundleName: com.legado.probe）
│   ├── appcore/                # HAR：引擎、数据、服务、阅读逻辑、通用组件
│   ├── entry/                  # HAP：主 App 的 8 个页面、Ability 与 ohosTest 单测
│   ├── probe/                  # feature HAP：仅 debug 的验证台（15 个探针）
│   └── test/                   # 归档证据（日志、截图等）
└── tools/                      # 单测、UI 驱动、设备诊断、文档检查脚本
```

## 4. 文档导航

| 想知道 | 看 |
|---|---|
| 怎么开发、命令怎么敲、哪些坑不能踩、文档该同步改哪里 | [AGENTS.md](AGENTS.md) |
| 模块如何分层、数据表、规则/阅读/缓存的当前设计 | [docs/architecture.md](docs/architecture.md) |
| 书源哪些语法已支持、分页与 `exploreUrl` 的实际语义、还缺什么 | [docs/rules-engine.md](docs/rules-engine.md) |
| TTS 为什么自渲染、暂停/高亮/后台/AVSession 如何配合、还差哪些真机验证 | [docs/tts-media-card.md](docs/tts-media-card.md) |

文档维护规则见 [AGENTS.md §7](AGENTS.md#7-编辑约定与文档维护)。
