# legado_harmony

> [legado](https://github.com/LegadoTeam/legado)（Android 开源阅读器，Kotlin）→ **HarmonyOS 7 / API 26** 的移植工程。
> **个人开发测试用途，非商用。**

一个能在 HarmonyOS 设备上跑完 **搜书 → 加书架 → 分页阅读 → 朗读听书 → 记进度** 全流程的读书 App。
书源直接吃 legado 的原始 JSON，**一行不用改**。

> **公开脱敏版说明（2026-12-18）**
> - 已移除真实书源文件、真实站点抓取样本、真实书源地址，以及含真实书源地址 / 书名 / 正文的截图；不再提供「内置示例」。
> - 已移除签名配置（证书路径与口令）和本机绝对路径；首次构建需自行生成签名。
> - 探针由 16 项减至 15 项：移除依赖真实书源的 12 号「业务闭环」，快速集改为 `env` / `http-sync` / `v1-engine`（离线解析 + 串行队列）。
> - 历史验证文档中的数字保留为当时的实测记录；涉及真实地址、书名与本机路径的内容已替换为占位符。

> 🤖 **在本仓库写代码的 AI agent** → 先读 **[AGENTS.md](AGENTS.md)**（工作约定 / 命令速查 / 七条硬约束 / 症状速查表 / 禁区）。
> 本文只讲「这是什么、做到了什么、怎么跑、下一步」。

| 项 | 现状 |
|---|---|
| 阶段 | P1 阅读闭环 + 五页闭环 + 阅读器重设计（V1.1 – V2.x） |
| 设备 | **折叠模拟器 Mate X7**（折叠态 1080×2444 验通用、展开态 2210×2416 验宽屏）+ **真机 HOP-AL10**（Pura X Max 典藏版，HarmonyOS 7.0.0.109 / API 26） |
| 验证 | **15 个探针**（公开脱敏版移除了依赖真实书源的 12 号；规则/DB/窗口/编码等纯逻辑已迁单测）+ **153 个 hypium 单元测试**（148 全通，新增 5 条待设备回归）+ 11 项 UI 脚本验证（2026-12-11 拆三模块后重跑） |
| 代码 | 三模块 80 个 `.ets`（appcore HAR 58 / entry HAP 10 / probe feature HAP 12）+ `rules.js` / `minidom.js` / `napi_init.cpp`，约 **21,600 行** |
| 文档 | **13 份**（本文 + AGENTS.md + `docs/` 下 11 份） |
| 路线 | 82 项功能 / 173.2 人日；**N1 最小闭环 86.2 人日 ≈ 15~17 周**；已核对 19 完成 / 24 部分 / 39 未做 |

---

## 1. 两个死亡关卡（立项的前提，均 PASS）

移植 legado 最大的风险不是 UI，是「书源规则引擎能不能在鸿蒙上跑」。这两项没验通，后面全是空中楼阁。

| 关卡 | 问题 | 结论 | 代价 |
|---|---|---|---|
| **Gate 1 · JSVM** | 能否在 V8 里跑通书源 JS（同步 HTTP + HTML 解析） | ✅ **PASS** V8 14.4.258.16，同步回调成立，HTML 解析 28 ms | ⚠️ **ICU 被裁**（见 §5） |
| **Gate 2 · 系统 TTS 后台** | 朗读 + 长时任务，退后台音频断不断 | ✅ **PASS** 6 段全播完、时长偏差 <2%、**确实出声** | 省下 3~4 人日（不用自建播放器） |

> Gate 2 的验证过程里，**用户在宿主机上真听到了中文朗读**——这不是日志推断出来的。

---

## 2. 现在能跑什么

### 2.1 已实测通过

| 能力 | 实测证据 |
|---|---|
| 书源规则引擎 | 真实书源搜到 **100 条**，字段全对；`class.` / `tag.` / `id.` 方言与 `@` 链已支持 |
| 搜索 / 详情 / 目录 / 正文 | **601 章**目录、**2,904 字**正文，广告已剔 |
| 五页闭环 | 书架 → 详情 → 目录 → 阅读；目录点章跳转、目录落到当前章 |
| 分页阅读 | `measureTextSize` 实测高度 + 二分填充，页底余量 **<1 行**，`Swiper` 左右滑 |
| 跨章滑动接力 | **恒长双槽**窗口 `[头槽] + 本章页 + [尾槽]`，跨章与章内同为原生滑动；槽位没内容时显示提示页 |
| 正文缓存 | 缓存 7 章 / 20,042 字；重进命中缓存不联网；翻到新章**自动预取后 5 章**，可手动指定章数 |
| 朗读（TTS 自渲染） | **方案 A**：`playType=0` 只合成 + 应用进程 `AudioRenderer(AUDIOBOOK)` 播放（媒体卡片触发器在应用音频流上，见 `docs/tts-media-card.md`）；**真暂停断点续播**、来电自动暂停/恢复；按段朗读 + 段落高亮不漂移；播放完成按 PCM 排空判定，不靠估算；探针 15（原 41）五项全过（模拟器） |
| 后台播放 | 切后台 **40 秒**不断（长跑 30 分钟 144/144 段零中断）；长时任务被收走会回调并重申请 |
| AVSession | 会话已注册到系统（锁屏控件真机未验） |
| 阅读设置 | **4 套主题 × 字号 / 行距 / 段距 / 页边距 / 语速**，全部持久化；面板 2×2 紧凑排布 |
| 书源管理 | 列表 / 开关 / 删除（连带清书）/ 粘贴 JSON / 订阅 URL / **本地 JSON 文件** |
| 多源并发搜索 | 8 路异步预取 + 单 Worker 解析、**边搜边出**；30 个源 1.8~4.4 秒；同名合并标「N 个源」 |
| 书源体检 | 一键全量搜索 → `✓ N 条 / 0 条 / 失败`，支持批量停用 / 删除垃圾源 |
| 换源 | 并发搜其余全部源，只列同名书；切换后按**章节名**保留进度 |
| 备份与恢复 | 5 张表 → JSON（实测 92,012 字节）；恢复二次确认 + 事务覆盖，书架与进度原样 |
| 阔折叠 / 宽屏 | 正文不限宽（用户要求铺满）、内容页 760vp、弹窗 620vp；书架按可用宽自动换列 |
| 真机运行 | **HOP-AL10 安装成功**，快速集 PASS（当时为 env / http-sync / 业务闭环；公开版已改为 env / http-sync / v1-engine） |

**探针台已精简（2026-12-11）**：42 → **16 项**（公开脱敏版再移除依赖真实书源的 12 号，现为 15 项），只留单测做不了的平台能力；
纯逻辑探针（规则引擎 / 分页 / exploreUrl / 编码 / DB / 阅读窗口）全部迁 hypium 单测（148 个用例）。
旧的 3 项非 PASS（连续任务受理≠不被取消 / 30 分钟朗读 PSS +344% / `shutdown()` 不释放内存）
都是一次性 gate 的边界结论，已随对应探针删除，记录在
[docs/p0-verification-log.md](docs/p0-verification-log.md)；内存模型：**约 280 MB 高原底 + 0.34 MB/段**，增长在 native 匿名内存。

### 2.2 明确没做 / 没验

| 项 | 原因 |
|---|---|
| **锁屏播放控件 / 耳机线控 / 人耳出声（真机）** | 真机已装好，待人操作 |
| 发现页 / 搜索历史 | 没做（`exploreUrl` 引擎已实测通过，只差 UI） |
| 字体选择 / 页眉页脚 / 字距 / 翻页动画 | 没做（排版只有字号 / 行距 / 段距 / 页边距 / 主题） |
| 进度条拖拽 / 选中复制 / 亮度 / 音量键翻页 | 没做 |
| 书签 / 笔记 / 替换净化 / 词典 | 没做 |
| 设置页 / 底部导航 / 欢迎页 | 没做（阅读设置都在阅读菜单里） |
| 书源 cookie / 登录态 | `header` 已支持；cookie 未持久化、登录流程未做；`java.connect`（POST）仍是桩 |
| 朗读暂停 / 继续 | 只有「停止」，停了本页从头念 |
| 语速 | 控件在（0.5–2.0），但**引擎不支持变速**，实测播放速率不变 |

> 逐项核对（82 项 = 19 完成 / 24 部分 / 39 未做）见
> [docs/legado-harmony-scope-locked.md §六·补](docs/legado-harmony-scope-locked.md)。

**"能听书"这个结论目前只到"链路跑通"，还没到"真机上确实好用"。**

---

## 3. 快速开始

> 完整命令（日志、取证、真机诊断）→ [AGENTS.md §2](AGENTS.md)。

### 3.1 环境

| 组件 | 版本 / 位置 |
|---|---|
| DevEco Studio | 26.0.0.851 |
| SDK | 26.0.0.105（**API 26**） |
| devecocli | 1.3.4（npm 全局） |
| hdc | `sdk\default\openharmony\toolchains\hdc.exe` |
| 设备 | 折叠模拟器 `Mate X7`（端口以 `devecocli device list` 为准）；真机 HOP-AL10 |

### 3.2 构建 + 部署

```powershell
cd p0-probe
devecocli build                        # debug product：entry + probe 两个 HAP
devecocli run --module entry probe     # 装到设备并启动（探针台在 probe HAP）
```

> 公开仓库不包含 `signingConfigs`。首次构建 / 装机前先运行 `devecocli auth login` 与
> `devecocli signature generate --force`，生成自己的证书、profile 和口令并写回本机 `build-profile.json5`；
> **生成后的签名配置不要提交**。

**release 包（探针台不进包）**：

```powershell
cd p0-probe
devecocli build --product release --build-mode release
# 产物：build/outputs/release/p0-probe-release-signed.app（只含 entry HAP）
```

release product 只挂 entry + appcore；probe 模块 target 通过 `applyToProducts` 排除，**不构建也不进包**。
纯构建配置，无脚本、无临时改源码；装过 debug 包的设备用 `--uninstall` 重装一次。细节见 [AGENTS.md](AGENTS.md) §2.1a。

### 3.3 ⚠️ 改了代码必须强制重启

`devecocli run` **不会重启已在运行的进程**——你会看到旧版本的行为，然后怀疑人生。

```powershell
hdc shell "aa force-stop com.legado.probe"
hdc shell "aa start -b com.legado.probe -a EntryAbility"
```

### 3.4 首次使用先装书源

App **启动进书架**。点右上角 **「书源」→「添加书源」→ 粘贴 JSON / 订阅链接 / 本地 JSON 文件**。
公开仓库不内置任何书源或示例源；请自行导入有权限使用的书源，装完回书架点「+ 搜索」找书。

### 3.5 跑测试

```bash
tools/run-tests.sh               # 编译 ohosTest → 装设备 → 跑 → 汇总（退出码 0 = 全过）
```

纯逻辑改动先跑单测，别急着装机；要看屏幕的交互再用 `tools/uitest.py`（按控件文字点击 + 断言）。
测试数据一律用 `Fixture.ets` 造的假书，**不碰用户数据**。

---

## 4. 项目结构

```
legado_harmony/
├── README.md                  # 本文（项目 + 现状 + 怎么跑）
├── AGENTS.md                  # 工作约定（硬约束 / 命令 / 坑 / 禁区 / 文档索引）
├── docs/                      # 文档（6 份 + shots/）
├── p0-probe/                  # ★ 工程（同时就是可运行的 App，三个模块）
│   ├── appcore/               #   ★ HAR 业务核心（entry 与 probe 共用）
│   │   ├── Index.ets          #     跨模块出口（entry/probe/单测都从 'appcore' import）
│   │   ├── src/main/cpp/      #     JSVM 原生层 napi_init.cpp
│   │   ├── src/main/ets/      #     engine / workers / data / service / reader / common / components / test
│   │   └── src/main/resources/rawfile/
│   │       ├── rules.js       #   ★ 规则引擎（纯 JS，约 1,000 行）
│   │       └── minidom.js     #   ★ HTML 解析 + 选择器（纯 JS，365 行）
│   ├── entry/                 #   HAP 主 App：8 个页面 + EntryAbility + EntryBackupAbility
│   │   └── src/ohosTest/      #   hypium 单元测试（148 个用例）
│   ├── probe/                 #   feature HAP 验证台（只挂 debug product）：ProbeAbility + 15 个探针
│   └── test/                  #   测试产物：logs / shots / cases
├── tools/                     # run-tests.sh / uitest.py / check-device.ps1
└── docs/shots/                #   仅保留脱敏后的 2 张截图
```

**五个可复用资产（换工程直接搬走）**：`rules.js`（规则引擎）、`minidom.js`（HTML 解析）、
`HttpFetch.ets`（同步 HTTP + 编码嗅探 + UA）、`JsEngine.ets`（Worker 封装 + 串行队列）、
`JsvmWorker.ets`（Worker 协议）。

---

## 5. 七条硬约束（摘要）

完整版含证据与解法 → [AGENTS.md §1](AGENTS.md)。**不是建议，是结论。**

1. **引擎只能独占一个 Worker** —— 两个同时用 JSVM → SIGTRAP 崩进程
2. **`requestSync` 默认不带 UA** —— 站点返回空内容且 HTTP 200，看起来像解析失败
3. **JSVM 没有 ICU** —— `\p{L}` / `\p{Script=Han}` 正则**编译期**就失败
4. **`@js:` 必须 `with + return eval`** —— 否则拿不到最后一行表达式的值
5. **ArkTS 不能用 `get` 访问器做派生状态** —— `@State` 变了 getter 不重算，算出 `NaN`
6. **`ForEach` 的 key 要含所有渲染字段** —— 否则数据变了 UI 不刷新
7. **阅读页分页要按实测高度** —— 字数估算一定打折，打折就是页底留白

其余约束（V8 线程亲和、Scope 逆序关闭、RDB 单行 < 2 MB、`playType` 二选一）见
[docs/architecture.md](docs/architecture.md) 与 AGENTS.md §5 症状表。

---

## 6. 文档导航

人类接手读本文 + [AGENTS.md](AGENTS.md) 就够。按问题查：

| 我想知道 | 看 |
|---|---|
| 要做什么、做多少、什么顺序 | [docs/legado-harmony-scope-locked.md](docs/legado-harmony-scope-locked.md) |
| 怎么做的（平台映射、JSVM、77 个 host API、TTS 决策） | [docs/architecture.md](docs/architecture.md) |
| 每项验证的实测数字 | [docs/p0-verification-log.md](docs/p0-verification-log.md) **当手册，别通读** |
| 怎么证明做成了（验证体系） | [docs/verification-plan.md](docs/verification-plan.md) |
| 还差哪些书源语法 | [docs/rule-compatibility-matrix.md](docs/rule-compatibility-matrix.md) |
| legado 的 `exploreUrl` / 翻页机制（源码级） | [docs/legado-exploreurl-page-mechanism.md](docs/legado-exploreurl-page-mechanism.md) |

---

## 7. 下一步

| 优先级 | 任务 | 前置 |
|---|---|---|
| **P0** | **真机听书验证**（锁屏控件 / 线控 / 人耳出声） | 真机已装好，只差人操作 |
| P1 | `java.connect`（POST 书源）+ `book.*` / `chapter.*` 上下文 | 需真实样本 |
| P2 | 发现页 UI（引擎已支持 `exploreUrl`，只差入口） | — |
| P2 | 进度条拖拽 / 选中复制 / 亮度 / 音量键翻页 | — |
| P3 | 字体导入 / 页眉页脚 / 书签笔记 / 替换净化 | — |

**如果只能做一件事：接真机验证听书链路。** 其他都是锦上添花。

---

## 8. 边界说明

- **验证环境以折叠模拟器为主**，真机 HOP-AL10 已跑通「安装 + 快速集」，但还没人拿它完整读过/听过一本书。
- **公开仓库不携带任何真实书源**：开发时曾用真实书源跑通全链路，地址与抓取样本已移除；第三方书源需由使用者自行导入并遵守其许可与条款。
- **`%%` 交错合并、`@XPath:`、`exploreUrl` 的 `@js:`、`cookie.*` 持久化**未实现，预计影响 10~20% 的长尾书源。
- 分页用 `measureTextSize` **实测高度** + 二分填充，不是逐行断点。极端情况（大量半角字符 / 标点挤压）仍可能有半行偏差，有 `.clip()` 兜底。
- 阅读页是**纯正文**：屏幕上没有顶栏/底栏/浮动按钮，正文吃满整块屏幕。点中间唤起 `bindSheet` 菜单（朗读 / 字体与布局 / 上下一章 / 目录 / 换源）。

---

## 9. 一句话总结

**引擎和数据层已经可靠（163 项实测撑着），真机已装好并跑通核心链路；UI 已完成第一批视觉与交互收敛（见 [docs/visual-ux-plan.md](docs/visual-ux-plan.md)，问题清单见 [docs/visual-ux-report.md](docs/visual-ux-report.md)），听书链路的真机表现仍未知。**
