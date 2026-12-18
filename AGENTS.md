# AGENTS.md

> 在本仓库工作的 AI agent 请先读这里。**面向人类的项目介绍见 [README.md](README.md)。**
>
> 这份文件只写三件事：**必须遵守什么、命令怎么敲、踩过的坑长什么样。**
> 不含叙事、不含成果展示——那些在 README 和 docs/ 里。
>
> **公开脱敏版（2026-12-18）**：仓库不携带真实书源、抓取样本或内置示例源，已移除签名配置与本机绝对路径；
> 依赖真实书源的 12 号「业务闭环」探针已移除（现 15 项），快速集改为 `env` / `http-sync` / `v1-engine`。
> 下文的历史实测数字与旧界面描述保留为当时记录，涉及真实地址/书名/路径的内容已换为占位符。

---

## 0. 30 秒上下文

legado（Android 开源阅读器）→ **HarmonyOS 7 / API 26** 的移植，个人开发测试用途，非商用。

**当前形态**：`p0-probe/` 是一个能跑的读书 App，也能当验证台。
搜书 → 加书架 → 分页阅读 → 朗读听书 → 记进度，全流程在模拟器上通。
书源吃 legado 原始 JSON，一行不改。
公开仓库不附带任何真实书源；书源由使用者自行导入。

工程分三个模块（2026-12-11 拆分）：`appcore`（HAR，业务核心：引擎/数据/服务/阅读逻辑/通用组件）、
`entry`（主 App HAP：8 个页面 + EntryAbility）、`probe`（验证台 feature HAP，**只挂在 debug product**）。
两个 product：`default`（entry + appcore + probe，开发用）/ `release`（entry + appcore，探针台不构建、不进包）。

| 关键事实 | 值 |
|---|---|
| 工作目录 | `<仓库根>` |
| 工程目录 | `p0-probe/`（bundleName `com.legado.probe`） |
| 设备 | **折叠模拟器 `Mate X7` @ `127.0.0.1:5557`**（唯一验证设备）。**折叠态** 1080×2444（≈317vp）验通用逻辑；**展开态** 2210×2416（≈650vp）验宽屏/阔折叠适配。端口以 `devecocli device list` 的实际输出为准（端口会变，最近一次是 5555） |
| 直板机 | 不再使用 `P0Phone` @ 5555（历史结论仍有效，新验证一律走折叠模拟器） |
| **真机** | ✅ HOP-AL10（市场名 Pura X Max 典藏版，HarmonyOS 7.0.0.109 / API 26）已连接；**安装成功 + 快速集 PASS（3 项）**。锁屏控件/耳机线控/人耳出声/**通知栏媒体卡片（方案 A 判据）**仍未验 |
| 验证状态 | **15 探针**（公开脱敏版移除了依赖真实书源的 12 号；只留平台能力项；规则/DB/窗口/编码等纯逻辑已迁 hypium 单测）+ **153 个 hypium 单元测试**（此前 148 全通；2026-12-11 新增缓存版本 3 条 + 翻页兜底 2 条） + 11 项 UI 脚本验证 |
| 基线源码 | `<legado 参考仓库>`（只读参考） |

**旧的 3 项非 PASS 已随一次性 gate 探针删除**：连续任务受理≠不被取消（WARN）·
30 分钟朗读 PSS +344%（WARN）· `shutdown()` 不释放内存（FAIL）。结论保留在
[docs/p0-verification-log.md](docs/p0-verification-log.md)，属于摸清边界的记录，不是待办。

---

## 1. 工作前必读：七条硬约束

**这七条每条都烧过半天以上，有崩溃栈或截图。违反任何一条都会得到难查的 bug。**

### 1.1 引擎只能独占一个 Worker

两个 Worker 同时用 JSVM → **SIGTRAP 崩溃整个进程**，无异常可捕获。
根因：C++ 侧 `static JSVM_VM gVm / JSVM_Env gEnv` 是**进程级全局**，两个 Worker 互相覆盖。
证据：`p0-probe/test/logs/crash-multiworker.log`

→ 所有 JSVM 调用走 `engine/JsEngine.ets` 单例，它内部串行排队。**不要新开第二个 Worker 碰 JSVM。**

### 1.2 `requestSync` 默认不带 User-Agent

很多站点对无 UA 请求返回**空内容且 HTTP 200**。看起来像解析失败，其实是没拿到内容。
→ `engine/HttpFetch.ets` 已统一加 UA，**别删那一行**。

### 1.3 JSVM 的 V8 没有 ICU

| 不可用 | 替代 |
|---|---|
| `\p{L}` / `\p{Script=Han}`（**编译期**直接失败） | `[\u4e00-\u9fa5]` |
| `Intl` | 手写格式化 |
| `String.normalize` | 不做归一化 |

`eval` / `new Function` 可用。

### 1.4 `@js:` 脚本必须用 `with + return eval`

```js
new Function('__scope__', '__code__', 'with(__scope__){ return eval(__code__); }')
```

直接 `new Function(code)` **拿不到最后一行表达式的值**（返回 `undefined`）。

### 1.5 ArkTS 组件里不能拿 `get` 访问器做派生状态

`@State` 变化时 getter **不重新求值** → 返回 `undefined` → 下游算出 `NaN`。
本项目真实后果：`charsPerPage=NaN` → **正文整段消失**。
→ 派生态一律写成**普通方法**（`fontSize()` 而不是 `get fontSize()`）。

### 1.6 `ForEach` 的 key 必须含所有影响渲染的字段

只给 `id` 时，数据变了 key 没变，ArkUI 复用节点**不重算**。
→ 书架列表用 `b.id + '_' + b.chapterIndex`。加渲染字段就同步改 key。

### 1.7 阅读页分页必须按实测高度，不能按字数估算

「每行几个字 × 几行」这种估算法**永远要打折才不溢出，而打折就是留白**。
实测后果：每页少放 4~6 行，页面下半截大片空白；再叠上「回退找标点」，最多能空掉半页。

正确做法：`UIContext.getMeasureUtils().measureTextSize()` 测真实高度，
二分找「再加一个字就超」的那个点，段落允许在页边界截断、剩余顺延下一页。

四个必踩的坑：

| 坑 | 后果 | 解法 |
|---|---|---|
| 返回值是 **px**，`constraintWidth` 输入是 **vp** | 差 3 倍 | `px2vp()` |
| 含 `\n` 的多行文本会**多算 12~15%** | 每页少放 2 行 | 拆成段落分别测再累加（`measurePara`） |
| 正文 `Text` 被 `layoutWeight` 撑满后内容**垂直居中** | 上下各空一截 | `.align(Alignment.TopStart)` |
| 页边界回退找标点 | 退一次 = 整行空白 | 别退，截断顺延下一页 |

可用高度用 `Swiper.onAreaChange` **实测**，不要拿屏幕尺寸硬减——顶栏/底栏稍变就全错。
→ 参考实现：`reader/ReaderTypographer.ets` 的 `paginate` / `measurePara` / `layoutBody`，
分页算法本体在 `reader/Paginator.ets`

---

## 2. 命令速查

### 2.1 构建 / 部署

```powershell
cd p0-probe
devecocli build                        # debug product：entry + probe 两个 HAP
devecocli run --module entry probe     # 装机并启动（探针台在 probe HAP，必须一起装）
```

**装真机（首次需要一次签名）**：真机拒收未签名包。

```powershell
devecocli auth login                       # 一次性：浏览器登录华为开发者账号
devecocli signature generate --force       # 生成 p12/cer/p7b 并写 signingConfigs
devecocli run --module entry probe --device <设备序列号>
```

签好之后 `build-profile.json5` 里会有 `signingConfigs`（指向 `~/.ohos/config/default_p0-probe_*.{p12,cer,p7b}`），后续只跑 `run` 即可。

### 2.1a release 构建（探针台不进 release 包）

工程级 `build-profile.json5` 里有两个 product：

| product | 模块 | 用途 |
|---|---|---|
| `default` | entry + appcore + probe | 开发/验证（探针台可用） |
| `release` | entry + appcore | 发版（probe 模块 target 通过 `applyToProducts: ['default']` 排除，**不构建、不进 APP 包**） |

```powershell
cd p0-probe
devecocli build --product release --build-mode release
# 产物：build/outputs/release/p0-probe-release-signed.app（只含 entry-default.hap）
devecocli run --product release --build-mode release --module entry --device <serial> --uninstall
```

隔离是**纯构建配置**，没有脚本、没有临时改源码：

- 模块级：probe 是独立 feature HAP，自己的 `module.json5` 声明 `ProbeAbility` 与权限；release product 不引用它；
- 产品级：`products[].buildOption.arkOptions.buildProfileFields.ENABLE_PROBE`（default=true / release=false），
  Shelf 的「⋯ → 验证台」入口按它决定是否显示；
- 2026-12-11 实测：release APP 1.47 MB、只含 `entry-default.hap`；HAP 的 `module.json` 只有 `EntryAbility`；
  `modules.abc` 700.9 KB，搜不到 `ProbePage` / 探针代码 / `tts-self-render`；设备上 `bm dump` 里没有 probe 模块。

> 已经装过 debug 包的设备，旧的 probe HAP 不会因为装 release 包被自动删除——
> 用 `--uninstall`（或手工卸载）重装一次才彻底。

### 2.1b 跑单元测试（优先用这个，别占真机）

**改动纯逻辑后，先跑单元测试**，别急着装机。

```bash
tools/run-tests.sh                    # 编译 ohosTest → 装设备 → 跑 → 汇总
tools/run-tests.sh --device <串>      # 指定设备（默认第一个模拟器）
```

它做四件事：编译 `entry@ohosTest` → 装到设备 → `aa test` → 汇总结果。
退出码 `0` = 全过，`1` = 有失败，`2` = 环境没准备好。

底层就是 OpenHarmony 的标准 instrumentation 跑法，手敲也行：

```bash
export DEVECO_SDK_HOME="<DevEco Studio 安装目录>\sdk"
node "<DevEco Studio 安装目录>\tools\hvigor\bin\hvigorw.js" \
  --mode module -p module=entry@ohosTest -p product=default assembleHap
hdc install -r p0-probe/entry/build/default/outputs/ohosTest/entry-ohosTest-signed.hap
hdc shell "aa test -b com.legado.probe -m entry_test -s unittest OpenHarmonyTestRunner -s timeout 120000"
```

> ⚠️ `hdc install` 的路径要** Windows 格式**（`cygpath -w` 转一下）。
> 传 Git Bash 的 POSIX 路径会与盘符路径拼错，报「no such file or directory」。

**单元测试 vs 探针 vs 真机** —— 各管各的，别混：

| 要测什么 | 用什么 | 为什么 |
|---|---|---|
| 纯逻辑（分页、窗口模型、切段、分区、页脚、**规则引擎**、编码、exploreUrl 解析） | **hypium 单元测试** | 一条命令跑完，失败直接报到哪条断言，不用装机看屏幕 |
| 纯数据（偏好读写、DB 读写、批量写、持久化） | **hypium 单元测试**（隔离库 `p0-test-*.db`） | `Db.init(ctx, name)` 可换库名，跑完 `deleteRdbStore` 删掉，不碰用户数据 |
| 要平台能力（TTS、后台任务、AVSession、Worker/JSVM、真实网络、真实进程生命周期） | **探针**（App 内） | 这些能力只能在真 App 里跑 |
| 要真的看屏幕（交互、布局、跨章视觉） | ohosTest 的 UI 测试 / 手工 | 断言的是「看起来对不对」 |

**写单元测试时**：测试文件放 `entry/src/ohosTest/ets/test/`，在 `List.test.ets` 里
import + 调用才算被发现。主模块业务代码在 HAR `appcore`，测试统一
`import { Db } from 'appcore'`（2026-12-11 拆模块后不再用相对路径 import 主模块源码）；
新增导出要同步加进 `appcore/Index.ets`。

hypium 的断言方法名容易记错：**`assertLarger` / `assertLessOrEqual`**
（不是 `assertGreaterThan` / `assertLessThanOrEqual`）。

**要在单测里碰 DB**，context 必须走
`getAbilityDelegator().getAppContext().getApplicationContext().createModuleContext('entry')`；
直接用 `getAppContext()` 交给 `getRdbStore` 会报 `Parameter error.Illegal context`。
库名传独立名字（`Db.init(ctx, 'p0-test-xxx.db')`），`afterAll` 里 `Db.close()` +
`relationalStore.deleteRdbStore(ctx, name)` 收拾干净。

### 2.1c 造测试数据（别拿用户的真实书当夹具）

测试要用的书、章节、正文都由 `appcore/src/main/ets/test/Fixture.ets` 造：
假域名 `fixture.invalid`、正文预填进 `content_cache`，**不联网也不碰用户数据**。

探针台里点 **「13. 造测试夹具」** 造一本，**「14. 清理测试夹具」** 清掉。
理由见 §5 那两条坑。

### 2.2 ⚠️ 改完代码必须强制重启

`devecocli run` **不会重启已在运行的进程**——你会看到旧行为，然后怀疑代码没生效。

```powershell
hdc shell "aa force-stop com.legado.probe"
hdc shell "aa start -b com.legado.probe -a EntryAbility"
```

### 2.3 设备 / 日志 / 取证

```powershell
hdc list targets                          # 应当只有 127.0.0.1:5557（折叠模拟器）
```

**折叠态 / 展开态切换**（布局适配必须两态都看）：

```powershell
devecocli emulator fold close --target 127.0.0.1:5557   # 折叠：手机形态，验通用
devecocli emulator fold open  --target 127.0.0.1:5557   # 展开：阔折叠，验适配
devecocli emulator fold half-open --target 127.0.0.1:5557
```

切换后屏幕分辨率会变（1080×2444 ↔ 2210×2416），`uitest` 坐标要按新尺寸重新取。

```powershell
hdc shell hilog | Select-String legado    # 实时日志（缓冲区小，会冲掉）
```

**取证优先用 App 自己落盘的报告**，不要依赖 hilog 回捞：

```powershell
# 1) App 里点「导出」  2) 拉回来（探针台在 probe HAP，报告落在 haps/probe/ 下）
hdc file recv /data/app/el2/100/base/com.legado.probe/haps/probe/files/p0-report.txt .\p0-report.txt
```

### 2.4 真机连不上

```powershell
pwsh -File tools/check-device.ps1
```

逐层查：hdc 可用 → targets → USB 枚举 → 厂商 VID（12D1/18D1/2717/22D9/2D95/04E8）→ 驱动 Problem code → PnP 插入事件。按输出的概率顺序处理。

---

## 3. 代码地图

```
p0-probe/                            三个模块，职责单一（2026-12-11 拆分）
├── build-profile.json5              ★ 工程级：products（default / release）+ modules（entry / appcore / probe）
├── AppScope/                        应用级配置 + app 图标
├── appcore/                         ★ HAR：业务核心（entry 与 probe 共用，编进每个消费方 HAP）
│   ├── Index.ets                    ★ 跨模块出口：entry/probe/单测要用的符号都在这里 export
│   ├── src/main/cpp/napi_init.cpp   JSVM 原生层（560 行）。改 native 才动这里
│   ├── src/main/ets/
│   │   ├── engine/
│   │   │   ├── JsEngine.ets         ★ 引擎门面：单例 + 串行队列 + 4 能力
│   │   │   └── HttpFetch.ets        ★ 同步 HTTP（UA + 字节级 charset 嗅探 + 302 兜底）
│   │   ├── workers/JsvmWorker.ets   ★ Worker 协议。唯一允许碰 JSVM 的线程
│   │   ├── data/
│   │   │   ├── Db.ets               RDB 封装，6 张表（book_source/book/chapter/progress/settings/content_cache）。`init(ctx, name)` 可指定库名（单测用隔离库）
│   │   │   ├── Models.ets           实体。★ 加字段要同步改 DDL + 迁移 + sourceToJson + ForEach key
│   │   │   └── Settings.ets         ★ 键值偏好：读走内存缓存（init 预载 + 未命中回填），写先更内存再异步落库（`flush()` 等落盘，`invalidate()` 供恢复备份后作废）
│   │   ├── service/
│   │   │   ├── BookService.ets      ★ 搜索/入库/目录/正文/进度/刷新/删书
│   │   │   ├── ContentCache.ets     ★ 正文缓存（LRU 淘汰 + 单行上限保护）
│   │   │   ├── SourceService.ets    ★ 书源导入：解析（单对象/数组/bookSources）+ 订阅 URL
│   │   │   ├── MultiSearch.ets      ★ 多源并发搜索：8 路异步预取 + 单 Worker 解析 + 增量回调 + 兜底分策略
│   │   │   ├── SourceCheck.ets      ★ 书源体检：搜索成功率 + 垃圾源判定（对齐 legado CheckSource）
│   │   │   ├── SearchMerge.ets      ★ 搜索结果增量合并（纯逻辑，配 hypium 单测）
│   │   │   ├── TtsService.ets       ★ 系统 TTS（自渲染架构，见 docs/tts-media-card.md）：playType=0 只合成，onData PCM 进队列，AudioRenderer(AUDIOBOOK) 写入 + drain 判完成；真暂停/恢复、焦点回调、失败统一 abort。speak/stop 签名不变
│   │   │   ├── BackgroundService.ets  连续任务（幂等，容忍 9800005）
│   │   │   ├── AvSessionService.ets   媒体会话（幂等，容忍 6600101）
│   │   │   └── BackupService.ets    ★ 备份/恢复：5 张表 ↔ JSON（保留原 id，事务覆盖）
│   │   ├── reader/                  ★ 阅读页拆出来的纯逻辑（无 UI 依赖，可单独验证）
│   │   │   ├── ReaderConst.ets      常量与路由参数（内边距 / 预取 / 跳章传参键）
│   │   │   ├── ReaderTypographer.ets 测量正文高度 + 二分分页 + 按偏移定位
│   │   │   ├── Paginator.ets        分页算法本体（纯函数）
│   │   │   ├── ParaSplitter.ets     正文切段（纯函数）
│   │   │   ├── PageBlocks.ets       单页切块 + 朗读高亮区间判定（纯函数）
│   │   │   ├── ReaderWindow.ets     ★ 阅读窗口模型（恒长双槽，纯函数）
│   │   │   ├── ReaderTrace.ets      阅读页事件轨迹（环形缓冲，取证用）
│   │   │   ├── BodyTap.ets          九宫格点击分区（纯函数）
│   │   │   ├── TextMeasure.ets      measureTextSize 封装 + px→vp 换算
│   │   │   ├── ReaderNavigator.ets  装章 / 翻页 / 跨章接力 / 预取 / 缓存
│   │   │   ├── NeighborLoader.ets   邻章准备：抓前后章、取首/末页、按方向记抓取失败
│   │   │   ├── ReaderSpeaker.ets    朗读会话（逐段朗读 + 高亮 + 自动翻页）
│   │   │   └── Prefetch.ets         预取调度（让路策略）
│   │   ├── common/                  信号 / 主题 / 沉浸式 / 章号 / 进度文案 / 布局
│   │   ├── components/              按钮 / 阅读菜单 / 空态 / 书源面板…
│   │   ├── test/Fixture.ets         ★ 测试夹具：假域名 + 正文预填缓存，不碰用户数据
│   │   └── types/libp0jsvm.d.ts     `libp0jsvm.so` 手写声明（appcore/probe/ohosTest 各一份）
│   └── src/main/resources/rawfile/
│       ├── rules.js                 ★ 规则引擎 约 1,000 行，纯 JS 无依赖
│       └── minidom.js               ★ HTML 解析 + 选择器 365 行，纯 JS 无依赖
├── entry/                           HAP：主 App
│   ├── src/main/ets/entryability/EntryAbility.ets
│   ├── src/main/ets/entrybackupability/EntryBackupAbility.ets
│   ├── src/main/ets/pages/          业务页面（8 个）
│   │   ├── Shelf.ets                书架（长按菜单 / 书源 / 备份 / 验证台入口）
│   │   ├── Search.ets               SearchPage（★ 不叫 Search，那是内置组件名）
│   │   ├── BookDetail.ets           详情（简介/分类/继续阅读/刷新/删书）
│   │   ├── Sources.ets              书源管理（列表 / 开关 / 删除 / 粘贴 / 订阅 / **本地文件**）
│   │   ├── Backup.ets               ★ 备份与恢复（选位置保存 / 选文件恢复 + 二次确认）
│   │   ├── Toc.ets                  目录（LazyForEach + 本地过滤 + 已读标记 + 落到当前章）
│   │   ├── ChangeSource.ets         ★ 换源：并发搜同名书 + 按章节名保留进度
│   │   └── Reader.ets               ★ 阅读页：只剩 @State + 接线 + build()（算法都在 reader/）
│   └── src/ohosTest/                ★ hypium 单元测试模块（148 个用例，统一 import appcore）
└── probe/                           ★ feature HAP：验证台（只挂 debug product，release 不构建）
    └── src/main/ets/probe/
        ├── ProbeAbility.ets         ★ 探针台窗口（独立 Ability，自持窗口，不碰 Immersive/ThemeSync）
        ├── ProbePage.ets            探针台页面（搜索 / 快速集 / 停止 / 单跑隔离）
        ├── TtsSelfRenderProbe.ets   15 号：TTS 自渲染链路（五项数值判据）
        └── ...                      其余探针（TTS / 后台 / JSVM / 夹具；公开版不含业务闭环探针）
```

**模块边界规则（拆模块后新增，违反就是编译错或白屏）：**

- `appcore` 不得 import `entry` / `probe`（HAR 不能反向依赖 HAP）；`entry` / `probe` 只用 `from 'appcore'`。
- 新增被 entry / probe / 单测用到的符号，必须加进 `appcore/Index.ets`，否则编译报 no exported member。
- 单测 import 也走 `from 'appcore'`（不再是 `../../../main/ets/...`）。
- rawfile 在 `appcore/src/main/resources/rawfile/`；`tools/run-tests.sh` 从这里同步测试 HAP 的 rawfile。
- `appcore/build-profile.json5` 的 `buildOption.sourceOption.workers` 必须列 `./src/main/ets/workers/JsvmWorker.ets`；
  `JsEngine` 里 Worker 路径用**相对路径** `../workers/JsvmWorker.ets`（`useNormalizedOHMUrl=true` 时 HAR 内只能相对路径加载 Worker，且创建方与 Worker 文件必须同包）。
- `probe` 的 `module.json5` 自己声明 `ProbeAbility` 与权限；entry 的 `module.json5` / `main_pages.json` **不含探针**。

**测试相关的东西都在 `p0-probe/` 内**（`test/` 与 `entry/src/ohosTest/`）。

目录约定：`logs/` 证据日志、`shots/` 归档截图、`cases/` UI 用例——
`logs/` 与脱敏后的 `shots/` **入库**（是文档结论的证据）；调试过程中的临时截图**不入库**，用完即删。
公开版本已删除含真实书源地址、书名或正文的截图，`docs/shots/` 只保留 2 张脱敏后的图。

```
p0-probe/
├── entry/src/ohosTest/         ★ hypium 单元测试模块（148 个用例）
│   └── ets/test/               测试文件 + List.test.ets 总入口
└── test/                       测试产物
    ├── logs/                   证据日志（含 crash-multiworker.log）
    ├── shots/                  脱敏后的验证截图
    └── cases/                  UI 用例
docs/shots/                     脱敏后的文档截图（公开版仅 2 张）
tools/
├── run-tests.sh                ★ 一键跑单元测试
├── uitest.py                   ★ 按控件文字驱动 UI（点击 + 断言 + 截图，替代坐标）
└── check-device.ps1            真机连接排查
```

**★ = 核心资产。`rules.js` / `minidom.js` 是纯 JS，换工程可直接搬走。**

**文件大小上限 800 行**（`rules.js` 除外，它是刻意保持整块的规则引擎）。
超了就拆：纯算法搬进 `reader/` 或 `service/` 的普通类，
界面搬进 `components/` 的子组件，页面只留 `@State` + 接线 + `build()`。

> **为什么页面只留「状态 + 接线」**：ArkUI 的 `@State` 只能待在 `@Entry` 组件里
> （`@ObjectLink` 不能本地初始化、`@Link` 在 `@Entry` 里被禁用），
> 渲染状态搬不走。能搬走的是**逻辑**：普通类用函数型钩子读写页面状态，
> 界面用子组件（`@Prop` + 回调）接。读新代码先看 `reader/` 下的模块。


---

## 4. 改完代码怎么验（必做）

### 4.0 修 bug 的固定顺序（强制，别跳步）

**顺序不能换：先把现象钉死 → 再读代码定位 → 再写单测 → 单测过了才上模拟器。**
跳步的代价都很具体：现象没钉死就改代码，改的是猜出来的问题；不写单测就装机，验证靠肉眼、回归靠运气；
单测没过就上设备，一次几十秒的流程掩盖了本可以一条命令报出来的断言。

1. **明确 bug 现象**
   - 一句话写清「什么操作 → 什么结果 → 期望什么」，能复现的列出复现步骤；
   - 能数值化的就数值化（页码、字数、毫秒、错误码），不要写「看起来不对」；
   - 先分清是**逻辑错**（算错/存错/拼错）、**时序错**（回调顺序/竞态）还是**只是看起来不对**（布局/主题）；
   - 先翻现有证据：hilog、`p0-report.txt`、`ReaderTrace`、上一版行为对比、§5 症状表；
   - 现象描述要能变成断言——「应该显示第 3 页」比「显示得不对」有用一百倍。

2. **分析代码**
   - 从现象反推最可疑的一层：数据（DB/缓存/偏好）→ 纯逻辑（分页/窗口/规则）→ 平台回调（TTS/Worker/生命周期）→ 渲染（ArkUI 状态/key）；
   - 读代码对照 §5，那里每条都是踩过的坑；
   - 先定位**根因**再动手。改之前写下「改哪一行、为什么这能解释现象」；解释不了就继续查，不要靠试。

3. **编写 UT 测试用例**
   - **先写会红的用例**（复现 bug 的那条断言），跑 `tools/run-tests.sh` 确认它在旧代码上失败；
   - 用例只覆盖这次的现象 + 必要边界，不顺手重构；单测盖不住的层（平台/时序/视觉）在注释里写清**为什么盖不住**；
   - 测试放 `entry/src/ohosTest/ets/test/`，在 `List.test.ets` 里注册；
   - 涉及 DB/偏好用隔离库 `p0-test-*.db`，涉及规则引擎用测试 HAP 的 rawfile：不碰用户数据、不联网。

4. **UT 测试通过后进行模拟器测试**
   - 先确认 `tools/run-tests.sh` 全绿（含原有全部用例，防回归）；
   - 再 `devecocli build` + **强制重启**（`aa force-stop` + `aa start`，§2.2），在折叠模拟器上按第 1 步的复现步骤走一遍；
   - 只有**单测覆盖不到的部分**才需要设备验证：真实网络、TTS/后台/AVSession、真实进程生命周期、视觉布局；结果写成数值/截图，不写「正常」；
   - 都过了再提交（§7.1）。**没跑单测的修改不算完成，单测没过就上设备算白跑。**

### 4.1 分级

**先想清楚这次改动该由谁来验**——纯逻辑与数据层用单元测试，平台能力用探针，视觉才装机。

| 改动范围 | 最少要做的验证 |
|---|---|
| 只动文案 / 颜色 | `devecocli build` + 强制重启 + 眼看 |
| 动 `reader/` 下的**纯逻辑**（窗口模型、切段、分区、页脚、分页算法） | **`tools/run-tests.sh`**（单元测试，一分钟，不用装机） |
| 动 `data/` 下的 **DB / 偏好读写** | **单测**（`Settings`/`Db` 已可注入隔离库 `p0-test-*.db`）；涉及真实业务链路请自备合法书源在 App 搜索/阅读页回归 |
| 动 `Models` / 表结构 / 迁移 | 单测 + **force-stop 后重启看数据还在** |
| 动其它 `.ets` 逻辑 | 上面 + **跑相关探针**（探针台点单行「跑」） |
| 动 `rules.js` / `minidom.js` | **单测**（规则引擎套件：L1/L2/L3、正文/目录分页、编码、P0 缺口）；再自备合法书源做真实书源端到端回归（公开版不再内置 12 号探针） |
| 动 `napi_init.cpp` / Worker | 探针 `10`（JSVM 原生层）、`11`（JsEngine 门面）；真实书源端到端请自备书源回归 |
| 动 TTS / 后台 | 探针 `3`–`6`（TTS）、`7`–`9`（后台）、**`15`（自渲染链路，改 `TtsService` 必跑）**，再在阅读页实走朗读/暂停/恢复/停止 |
| 动文件选择器 / 备份恢复 | 手动走一遍：备份 → 保存到「下载」→ `hdc file recv` 看 JSON → 再恢复 → 书架与进度还在 |
| 动交互 / 布局 | 装机 + 眼看（这类断言的是「看起来对不对」，单测盖不住） |

> **为什么要这么分**：探针是跑在 App 里的，要点开、要看屏幕、要看日志，
> 一次几十秒。而纯逻辑的算法（跨章窗口模型、段落切分、九宫格分区、页脚换算）
> 本来就不需要设备——以前用探针测它们，是把「一条断言」变成「一次人工流程」。
> 迁到 hypium 之后，改算法 → 一条命令 → 失败直接报到哪条断言。
>
> **方向：逐步淡化探针台，以单测为主。** 只有在单测里做不了的三类才留在探针：
> 平台能力（TTS / 后台任务 / AVSession / JSVM）、真实网络书源、真实进程生命周期。
> DB 与偏好这类纯数据能力一律优先补单测——`Db.init(ctx, name)` 支持独立库名，
> `Settings` / `Db` 都能在 hypium 里用隔离库跑，不碰用户数据。

### 4.2 探针台操作

App **启动页是书架**。探针台是**独立 Ability**（`probe` feature HAP 里的 `probe/ProbeAbility.ets`），
从书架右上角「⋯ → 验证台」进入（**只有 debug product 显示这个入口**；release 包没有 probe 模块）：

- **搜索框** → 输入编号或名称（如 `tts` / `夹具`）直接筛出目标项；`清空搜索`恢复全部
- **「快速」** → 3 项（实测约 3 秒）：`env` / `http-sync` / `v1-engine`（离线解析）
- **「全部」** → 顺序跑完（自动跳过 `15`「单跑」项：它独占音频流且走业务单例 TtsService）
- 运行中按钮变 **「停止」** → 当前项跑完就停，不再开始下一项
- 每行 **「跑」** → 单项重跑（失败后不用全重来）；标「慢」的单项 >30 秒，标「单跑」的不能和别的项同批跑
- **「导出」** → 把报告写进沙箱 `files/p0-report.txt`（probe HAP 的 files 目录）
- **「书架」** → `terminateSelf()` 结束探针台 Ability，回到主 App 的书架（不是再开一个）

> 第 9 项（后台朗读）会主动切后台，**屏幕看起来卡住是正常的**。
> 第 15 项（TTS 自渲染）约 30 秒且独占音频流，不进「快速」，也不要和别的项同批跑。

### 4.3 首次使用先装书源

公开仓库不内置任何书源。启动进书架，右上角 **「书源」→「添加书源」**，粘贴书源 JSON、订阅链接或选择本地 JSON 文件；
装完回书架点「+ 搜索」找书。请只导入自己有权限使用的书源。

> 书源页的「同 URL 覆盖」是**原地 UPDATE**，不会让书架里的书掉 source_id。

### 4.4 判据纪律

- **PASS 只给有正向证据的**（回调到达、字节数 >0、时间戳连续）
- **FAIL 必须带错误码**，不接受「大概不行」
- **WARN 用于「系统受理了但未证明业务成立」**
- 结论写数值，不写「看起来正常」

---

## 5. 症状 → 原因 → 解法

**遇到问题先查这张表。** 全部是本项目真实踩过的。

| 症状 | 原因 | 解法 |
|---|---|---|
| 改了代码行为没变 | `devecocli run` 不重启进程 | `aa force-stop` + `aa start` |
| 搜索 0 条但无报错 | `BookSource` 模型缺字段，`buildUrl(undefined)` 把请求打到字面量 `"undefined"` | 查 Models / DDL / 迁移 / `sourceToJson` 四处是否同步 |
| 规则结果变成 `undefined` 选择器 | 规则引擎收到 undefined 字段 | `evalSingle`/`resolve`/`runList` 要 guard |
| HTML 128 KB 只解析出 46 个标签 | MiniDom tokenizer 遇畸形标签 `break` 整段退出 | 改成 skip-and-continue（已修，得 2,753 标签） |
| 正文整段消失 / 分页 NaN | ArkTS `get` 访问器不随 `@State` 重算 | 改普通方法 |
| 列表数据变了 UI 不更新 | `ForEach` key 缺字段 | key 含所有渲染字段 |
| `result is not ArrayBuffer: undefined` | 302 重定向（ARRAY_BUFFER 模式不跟随）/ 缺 UA | STRING 兜底 + 补 UA |
| TTS `onData` 不触发 | `playType` 默认 `1`（播报但无音频流） | 设 `playType: 0`（**与播报互斥**） |
| 后台播放被系统停掉 | 没申请连续任务 | `startBackgroundRunning(ctx, AUDIO_PLAYBACK, wantAgent)` + `KEEP_BACKGROUND_RUNNING` 权限 + `backgroundModes: ["audioPlayback"]` |
| 连续任务报 `9800005` | 已经存在 | 当成功处理（幂等） |
| AVSession 报 `6600101` | 会话已存在 | 当成功处理（幂等） |
| `stop()` 后 `onStop` 晚到，打乱下一次 `speak` | 异步竞态，可能连发 3 次 | 回调必须**幂等**；TtsService 用 token 失效 + `pendingResolve` |
| 组件名 `Search` 编译报错 | 与内置组件重名 | 改名 `SearchPage` |
| `key` 属性冲突 | 与 `CustomComponent.key` 撞 | 改名 `keyword` |
| `Set-Content` 写进去字面量 `` `n `` | PowerShell 转义 | 用 `.Replace('`n', "`n")` |
| `.ps1` 报一堆语法错误 | PS 5.1 把无 BOM 的 UTF-8 当 ANSI | 存成 **UTF-8 with BOM** |
| 中文在 `pwsh -Command` 里变乱码 | 内联编码问题 | 验证命令用**英文输出**，中文写进脚本文件 |
| 模拟器起不来 | BIOS 虚拟化没开 | 确认 AMD SVM / Intel VT-x；`VMMonitorModeExtensions` 事后读 False 是正常的 |
| `devecocli run` 报 "Not in a valid project directory" | 缺 `workdir` | 指定 `workdir=p0-probe` |
| 阅读页底部留白一大截 | 字数估算要打折才不溢出，打折就是留白 | 见 §1.7：实测 + 二分填满 |
| 阅读页最后一行被底栏压住 / 被裁 | 同上，估算偏乐观 | 同上 |
| 正文上下各空一截，像垂直居中 | `Text` 撑满后内容默认居中 | `.align(Alignment.TopStart)` |
| 展开设置面板后页码变了（4/14 → 4/18） | 面板在布局流里，挤小正文区触发重排 | 面板用 `bindSheet` 或 `.position()` 脱离布局流 |
| 弹窗/浮条一出现，页码就变 | 同上：任何改变正文区高度的东西都会触发 `onAreaChange` → 重排 | 提示条与朗读浮条放进正文区的 `Stack` 里，**不能**放在外层 `Column` |
| 朗读浮条盖住最后一行正文 | 浮条是覆盖层，而正文按整块高度分页 | 屏幕上只留 3 vp 进度线，完整朗读控制放进 `ReaderSheet` |
| 去掉底栏/顶栏后页面还是没吃满 | 分页仍在扣一个「预留带」常量 | 正文区 = 整块可用高度，`onAreaChange` 里**不扣任何 bar**；操作全在弹窗里 |
| 从弹窗跳页后，旧弹窗浮在新页面上面 | `bindSheet` 默认 `SheetMode.OVERLAY`，是**窗口级**浮层，盖在所有页之上；页面先切走、弹窗还在收 | 先关弹窗，`setTimeout(…, 260)` 等收起动画结束再 `pushUrl`（`Reader.closeSheetThen`） |
| 每页页首白掉一两行 | 上一页在段落间断开，下一页以换行开头 | `paginate` 里**先跳过页首换行**再二分（`reader/Paginator.ets`） |
| `▶` / `■` 渲染成彩色 emoji 图标 | 这类图形字符会命中系统彩色 emoji 字体，和主题完全不搭 | 用纯文字，或用 `Polygon` / `Rect` 画 |
| （历史教训）旧探针 34 把真实书源 URL 当测试夹具，`DELETE ... WHERE url=?` 删掉真书源，书的 `source_id` 变孤儿 | 探针复用真实站点 + 清库 | 测试数据一律用独立假域名（`fixture.invalid` / `dbprobe.invalid`）；DB 断言已迁单测（隔离库） |
| （历史教训）旧探针 35 把用户真实阅读进度抹成第 1 章 | 探针搜的是**用户书架上真有的那本书**，`addToShelf` 幂等返回真实 bookId，紧接着 `readChapter` 内部的「自动存进度」覆盖了进度 | 已移除的 12 号业务闭环探针曾会借真书：借前存原进度、跑完原样还回去；之前没进度就删掉（`BookService.clearProgress`）。**探针不能拿用户的真实数据当夹具** |
| 朗读几秒内把进度推到书尾 | 音频通道异常时 `onStart` 与 `onComplete(type=1)` **同毫秒**到达，引擎没出声却报"播放完成"，循环毫不停顿地滚章（实测 227→229） | 单页 >40 字却 <400 ms 就算"疑似无声"，连续 2 次即停并报错（`Reader.speakLoop`） |
| 点分段/选项按钮，选中态不变 | **`@Builder` 的参数是值传递**：`pill(label, selected, action)` 里 `selected` 变了，ArkUI 也不会重跑那个 builder 节点 | 选项行改用 `ForEach` + 内联 `Text`，选中态直接从 `@State` 读。旁证：同页的主题色卡本来就是内联写法，一直是好的 |
| 弹窗里某个「行」点了没反应，同面板其它按钮正常 | **`Row` 加 `.onClick` 在本项目的 bindSheet 里不触发**（包 `@Builder` 或直接内联都一样死）。同面板 `Text.onClick` / `Button.onClick` 都正常 | 可点行用 `Button({ type: ButtonType.Normal }) { 自定义内容 }` 包一层，或让 `Text` 自己承担点击 |
| 深色主题下控件里的数字/符号不见了 | 阅读页内的控件用了 `AppTheme.TEXT`（近黑），而面板底色跟阅读主题走 | 阅读页里的控件一律用 `ReaderTheme.body/sub/hairline(themeIdx)`（`StepperRow` 为此加了 `themeIdx` 入参） |
| 朗读高亮和声音对不齐（越读越偏） | 高亮位置是**按时间估算**的（`已过时间 × 字/秒`），而标点停顿、合成排队、长短句、改语速都会漂移；实测校准值是 4.6 字/秒，代码里写的 6.0 就已经偏快 30% | **不要估算**。按段落切分，`speak(一段)` 完成一次才推进一次高亮：高亮的段就是正在发声的段，没有漂移（`Reader.speakLoop` + `buildParas`） |
| 朗读卡住、界面还显示「朗读中」、后台任务不释放 | 两个原因叠加：① `TtsService.stop()` 只 `token++` 让回调失效，**没有结算在途 Promise**，调用方的 `await speak()` 永久挂起；② 引擎偶尔对短句只回 `onComplete(type=0)`，`type=1` 永不到 | `stop()` 里主动 `resolve(false)`；`speak()` 加看门狗（按字数估时，超时即失败）+ 收到 `type=0` 后按「预计播放时长 + 余量」兜底；`Reader` 侧短段跳过、长段报错 |
| 朗读时页码自己来回跳（3→2→3），高亮在页间乱窜 | `Swiper.onChange` 在翻页动画期间会回报**中间态**，直接写回 `pageIndex` 就和朗读循环打架 | 循环设页码前置 `autoPage` 标记，`onChange` 见到标记未兑现就一律忽略 |
| 高亮出现在完全无关的段落上（一次亮好几段） | 高亮区间只按 `i === pageIndex` 判断归属，翻页动画期间旧区间被套到新页文本上 | 记住区间**属于哪一页**（`hlPage`），只有 `i === hlPage` 才画 |
| 沉浸式只改背景色，状态栏还是灰条 | 只设 `statusBarColor` 不够，**必须再调 `setWindowLayoutFullScreen(true)`**，否则 ArkUI 会把内容区裁到系统栏以内 | 两步都要：`setWindowLayoutFullScreen(true)` + `setWindowSystemBarProperties({ statusBarColor:'#00000000', navigationBarColor:'#00000000' })`，见 `common/Immersive.ets` |
| 沉浸式后正文压到时间/电量下面 | 铺满之后**没有任何东西替你避让** | `getWindowAvoidArea(TYPE_SYSTEM / TYPE_NAVIGATION_INDICATOR)` 取高度，写进 `insetTop/BottomSignal`，页面订阅后写 `ui.insetTop/Bottom` 并做 `padding` |
| 深色主题下状态栏图标看不见 | 系统栏图标颜色不会跟着页面背景自动变 | `ThemeSync.push()` 统一调 `Immersive.setBars(isDark)`：深色底用 `#FFFFFF` 图标，浅色底用 `#000000`。**页面不要各自调**——唯一事实源是 `darkSignal`，漏改要让它显性失败 |
| 两个 Ability 共用一个 `Immersive` 后主窗口系统栏失控 | `Immersive` 的 `win / layoutDone` 是**进程级静态**，探针台改完窗口引用，主窗口的 `setBars` 会打到已销毁的窗口上 | 探针台独立成 `ProbeAbility` 并**自持窗口**（现在在 `probe` feature HAP 的 `probe/ProbeAbility.ets`），完全不 import `Immersive`；主窗口属性谁都没改，退出自然恢复 |
| HAR 里 `new worker.ThreadWorker(...)` 运行时报 `The worker file path is invalid, the file path is invaild, can't find the file` | 业务引擎搬进 `appcore` HAR 后：① 没在 HAR 的 `buildOption.sourceOption.workers` 声明 Worker 源码，hvigor 不会单独编译它、也不会写进 HAR 元数据给消费方；② 开了 `useNormalizedOHMUrl` 时 HAR 内只支持**相对路径**，`entry/ets/...` / `@pkg/ets/...` 都不行 | 两处一起配：`appcore/build-profile.json5` 加 `sourceOption.workers: ["./src/main/ets/workers/JsvmWorker.ets"]`；`JsEngine` 里写相对路径 `../workers/JsvmWorker.ets`（创建方与 Worker 必须同包）。实测配好后快速集恢复 PASS |
| 点了「刷新本章」还是缺最后一段 | ① 正文缓存按章节 URL 永久保留，`刷新本章` 虽然 `force=true` 跳过缓存，但如果**重抓回来的正文本身就不全**，刷新也没用；② 旧抓取逻辑修好后，用户升级前缓存的章节不会自动重抓 | 两条修法：① `rules.js` 兜底补强——书源声明了 `nextContentUrl` 但规则求值空/自环/抓取失败时，也用页面上的「下一页」链接继续抓（原来只在规则为空时兜底）；② `ContentCache.CACHE_VERSION`：抓取/清洗逻辑版本变化时，进阅读页自动清一次正文缓存（当前 =3）。改 rules.js / htmlToText 后记得 +1 |
| 装 debug 包有「验证台」，装 release 包菜单里就没了 / 点开报错 | release product 用 `applyToProducts: ['default']` 不构建 probe 模块；入口由产品级 `buildProfileFields.ENABLE_PROBE`（default=true / release=false）决定是否显示 | 这是**隔离生效的预期行为**，不要手工改 module.json5 去还原。重装时注意：旧的 probe HAP 不会自动删，`--uninstall` 一次 |
| 调语速后声音没变、高亮却越来越快 | ① 引擎**不支持** `extraParams['speed']`（SDK 里 `SpeakParams.extraParams` 只文档化了 style/locate/name/isBackStage，没有 speed，也没有 `setAudioAttr`；数字和字符串两种传法实测都是 5.0~5.5 字/秒不变）；② 我的 type=0 兜底按「请求语速」折算时长，语速一调大兜底就变短 | 兜底与看门狗一律用**实测语速** `cpsEma`（由真实 `onComplete(type=1)` 样本做 EMA），再乘请求语速纯属自欺。见 `TtsService.cpsEma` |
| 书源带 header 仍然 403 / 拿不到内容 | 真实书源的 `header` **不是 JSON**：常见单引号 JS 对象字面量、`@js:`、`<js>`。ArkTS 侧 `JSON.parse` 必失败，header 被静默丢掉 | `rules.js` 的 `normalizeHeader` 在引擎里求值后转 JSON；请求前统一归一化（单请求 worker 内做，批量搜索用 `headers` 命令）。实测猫眼看书带的是 2022 年的 bearer token，仍 401——这是 token 过期，不是没带上 |
| 书源页点「体检」全部报 `URL 构造失败` | 体检从书源页发起，但 `JsEngine` 还没初始化（搜索页会 init，书源页不会） | `Sources.startCheck` 里先 `await JsEngine.get().init(ctx)` |
| 整页 JS_ERROR 闪退：`Cannot read property length of undefined` | 搜索结果是 `JSON.parse` 的产物，书源某条规则没命中时**键不存在**（`lastChapter` 等），`undefined.length` 直接崩。ArkTS 类里的默认值**不会**补到 JSON 对象上 | 结果一进 ArkTS 就 `BookService.normalizeItem` 补默认值（搜索、并发搜索、换源都走同一入口） |
| 换源卡在「切换中」几十秒 | 同步兜底每源最长 15 s 且独占唯一引擎队列，换源的「抓详情+目录」排在它后面 | 兜底分策略：搜索 `RULE_ONLY`(+上限 8) / 换源 `NEVER` / 体检 `RULE_ONLY`。见 `service/MultiSearch.ets` |
| 搜索 0 条但抓取成功（`http 200`、HTML 正常） | 两类兼容缺口：① 书源写 `class.bookbox` / `tag.a` / `id.content`（legado 的 JSoup 方言），CSS 引擎当成标签名查；② `bookList` 带 `@` 链（`class.bookbox@class.p10`），整串丢给 CSS 引擎是非法选择器 | `rules.js` 的 `legadoSelectorToCss` 做前缀转换；`resolveNodes` 把列表规则也按 `@` 逐级下钻。实测 458 个真实书源里绝大多数用这个方言，某书源搜索 0 → 50 条 |
| 搜索能出结果，但点结果「加入书架」报 `result is not ArrayBuffer: undefined` | 书源返回的 `bookUrl` / `chapterUrl` 是相对地址（`/book/1`），引擎没补绝对地址，同步 HTTP 直接拿相对串发请求 | `rules.js` 的 `absolutizeList`（基准=搜索页 URL）和 `collectToc`（基准=目录页 URL）补全。实测某书源详情从打不开到正常 |
| 详情/正文抓取失败：`__ERR__:result is not ArrayBuffer: undefined \| fallback: string mode: empty result` | 站点 **301 换域名**（如 `old.example-source.invalid` → `www.example-source.invalid`）。`requestSync` 不跟随 301，返回 `code=0` 且无 body；`HttpResponse` 又没有 headers，拿不到 `Location` | 同步路径仍无解（异步 `http.request` 会跟随，多源搜索的预取已用上）；单源详情只能换书源 URL 到新域名 |
| （历史教训）跑旧探针时 App 直接闪退（`SIGSEGV in v8::ScriptCompiler::Compile`，WorkerThread） | 同一进程里有**两套 JSVM 入口**：旧探针 18–29 直连主线程 `libp0jsvm`，30–32 各自 `new Worker`，33–35 走 `JsEngine` 的常驻 Worker；C++ 侧 `static JSVM_VM gVm / JSVM_Env gEnv` 是进程级全局，后一个入口覆盖前一个 | 多入口探针与 `WorkerProbe` 已全部删除（规则纯逻辑迁单测，单测进程只有一套 JSVM）。**以后新增探针不准自建 Worker**，一律走 `JsEngine`；证据日志 `p0-probe/test/logs/crash-multiworker.log` |
| （历史教训）旧探针 31 报 `substring is not callable` / 「引擎未初始化，先发 init」 | Worker 协议从字符串改成对象 `EngineResponse` 后，旧探针仍按字符串解析；且 `search` 前必须先发 `init` 注入 minidom/rules | 旧探针已删；改 `JsvmWorker` 时记住两条：回包是 `{ok,data,error}` 对象，业务命令前先发 init |
| 重新导入同一个书源后，书架突然空了 | `saveSource` 用 `DELETE ... WHERE url=?` + `INSERT`，新行拿到新 id，`book.source_id` 全成孤儿（书架按 source_id 联查，直接过滤掉） | 改成按 URL **原地 UPDATE**，保留 id。见 `BookService.saveSource` |
| 进目录不跳到当前章（大书尤其明显） | `List.initialIndex` 只能指向**已灌入数据源**的行，且目标行后面还要有行才能顶到视口顶部；之前只灌 100 条、或只灌到 `initialIndex+1`，读第 300 章时实际落到 288–297 | 首次至少灌到 `initialIndex + PAGE_SIZE`，见 `Toc.resetView` |
| 阅读菜单底部按钮贴着手势条 | `bindSheet` 的 FIT_CONTENT 不自动避让导航条 | 内容底部留 24vp，见 `ReaderSheet` 根 Column 的 padding |
| 源文件中文全变乱码 | 用 PowerShell `Get-Content`/`Set-Content` 改 `.ets`：PS 5.1 默认按 ANSI 读，写完就废 | **只用编辑器/写文件工具改源码**，不要用 shell 文本替换 |
| 文件选择器选完报 `No such file or directory` | picker 返回的是 **URI**（`file://docs/...`），`fileIo.readTextSync(uri)` 按**路径**去 open，不认协议头 | 用 `common/FileUri.ets`：`openSync(uri)` → `statSync(fd)` → `readSync` → `TextDecoder`。写同理 `openSync(uri, READ_WRITE\|TRUNC)` |
| 备份页统计一直显示「—」，实际数据已加载 | 数字塞进了 `@Builder statCell(value, label)`，**参数值传递**，`counts` 到了也不会重跑节点 | 数字/文案直接从 `this.xxx` 内联读；`@Builder` 只用来画不随状态变的结构 |
| 备份提示的文件名比实际存下的大一分钟 | 保存后再调 `fileName()` 重新生成，用户在 picker 里停留的时间被算进去了 | 文件名从**返回的 URI** 里取（`uri.substring(lastIndexOf('/')+1)`） |
| 备份体积显示 70.9 KB，实际文件 92 KB | 用 `text.length`（UTF-16 码元）当字节数，中文一个字差 2 字节 | 体积一律 `new util.TextEncoder().encodeInto(text).length` |
| 阅读页滑到章节末尾再滑，不切章（旧实现） | `Swiper(loop=false)` 在两端只回弹、不回调 onChange | 已改成「接力页」：邻章首/末页拼进窗口，能滑过去就不存在回弹。见下两条 |
| 跨章滑动后「新页面已经显示出来了，又闪一下上一个页面」 | 旧实现窗口**长度会变**：邻章的接力页到货时被插到窗口头部，整窗 index 平移 +1；那一帧 Swiper 拿到「新 children + 旧 index」，渲染一帧错位页。ForEach 的 key 又含窗口下标 → 整段 children 重建，可见页被销毁重建 → 闪。用 400ms 时间窗挡回声还会**连用户真实滑动一起吞掉**（快速连滑会卡住/弹回） | 窗口改**恒长双槽** `[头槽] + 本章页 + [尾槽]`：长度恒为「页数+2」，`index` 恒为 `pageIndex + 1`，**下标一次都不平移**。槽位内容**只由章号决定**（头槽=上一章末页、尾槽=下一章首页）→「我刚离开的那页」自动落在新章正确的槽位上，不需要 carry。槽位没内容时显示**提示页**（不用本章副本占位）。ForEach key 改成「章内页号 + 内容指纹」，与窗口下标无关。回声改判「离当前 `pageIndex` 一页之内」，不用时间窗也不用计数。见 `reader/ReaderWindow.ets` |
| 滑到章尾再滑，滑不动、也没任何提示 | 邻章正文没备好时，窗口里就没有那个槽位，Swiper(loop=false) 在两端只回弹、不回调 onChange | 槽位恒在，没内容时显示**提示页**（「正在加载下一章 / 已经是最后一章」），内容到了自动替换槽内文本并补切章 |
| 想用 `.duration(0)` 压掉换章时的翻页动画 | **`duration` 必须配 `curve` 才生效**（默认 `interpolatingSpring` 不受 duration 管辖）；更要紧的是 `.index()` 属性变化根本**不走曲线动画**——源码里 `BeforeCreateLayoutWrapper()` 把新 index 写进 `jumpIndex_`，布局直接跳。`duration` 只作用于 `SwipeTo()`（`changeIndex(…, true)` / `showNext` / `showPrevious`） | 换章/重定位**不需要** duration/curve，别为它改曲线（会把用户手滑松手的弹簧吸附改掉）。接力页分页用 `paginateInto`（不写 `pageStartChars`） |
| 点正文只有「中间打开菜单」生效，左侧不翻页 | 九宫格的高度分母用了 `bodyH`（纯文字区），而 `ClickEvent.y` 是相对**带 padding 的整页 Column** | 分母 = `bodyH + PAD_TOP + PAD_BOTTOM`，见 `Reader.handleBodyTap` |
| 折叠屏展开/分屏后正文右边被裁、页码不对 | `layoutWidth()` 用的是 **display 宽度**，分屏/悬浮窗/折叠展开下和窗口宽度不等；而 `onAreaChange` 原来**只校高度** | `onAreaChange` 里同时校宽度：`Layout.readBodyW(now.width, pad)`，变了就清段落高度缓存并 `reflow()` |
| 宽屏下正文一行 40+ 字、书架卡片被拉成一条长条 | 布局按手机竖屏写死（单列、正文铺满、内边距 20） | ~~正文限宽 640vp~~ → **2026-10-22 放开**：正文铺满窗口宽度（用户要求）。内容页仍限 760vp、弹窗 620vp。**副作用**：限宽时九宫格的横向分界只覆盖中间那段，两边点不动 → 分界改按**正文区实际宽度**算（`reader/BodyTap.ets` + `ReaderTypographer.viewW()`） |
| 书架在展开态下布局异常 | 卡片是「封面在左、文字在右」的**横排行卡**：宽度一变大，封面只占左边一小条，右边空一大片，看着像排版坏了 | 卡片按宽度自适应：列数 = `floor((可用宽+间隙)/(封面宽+间隙))`；**1 列走横排、≥2 列走竖排封面网格**（封面撑满格宽，空白自然消失）。卡宽用**绝对 vp**（百分比 + `SpaceBetween` 在「最后一行不满」时会把剩下的空间摊开，列就错位了）。见 `common/Layout.ets` + `pages/Shelf.ets` |
| 滑动换章后，底部章名要等动画**结束**才变 | `Swiper.onChange` 动画结束才回调，`curIndex` 又是换章后才变 → 从「开始滑」到「换章完成」这整段时间里，页脚都写着上一章 | 用 `onAnimationStart` 给的 `targetIndex` **提前**算页脚位置（`reader/ReaderFoot.ets` 纯函数）。实测：动画开始后 1ms 即换名，比 `onChange` 早 **470ms** |
| 往回跨章后滑回来，正文顶部标题还是上一章的（底栏却是对的） | `loadChapter` 的 `dir === -1` 分支里，`setCurIndex(idx)` **已经先把当前章切成新章**，随后却用 `chapters[curIndex].name` 给**尾槽**设标题。而尾槽装的是**旧章首页**（= 新章的下一章），所以标题指到了新章自己。底栏是按 `targetIndex` 反推的，所以只有正文标题错 | 尾槽标题一律取 `chapters[idx + 1].name`，**不能读 `curIndex`**。另外 `ReaderWindow` 的 ForEach key 要把 `title` 也算进去——标题也是渲染字段，两次独立写入（正文没变、标题变了）时 key 不变就不重建（§1.6） |
| **真机上后台读一会就停**，且没有任何提示 | 长时任务（AUDIO_PLAYBACK）**随时会被系统收走**，而代码**没注册 `continuousTaskCancel` / `continuousTaskSuspend` 回调** → 系统收走时 App 完全不知情，用户只看到「停了」。官方《长时任务约束与限制》还写明：①「若运行长时任务的进程后台负载持续高于所申请类型的典型负载，系统会对应用进行管控，即应用退至后台会被挂起或终止」——我们申请的是音频播放，后台却在跑**预取**（抓正文 + 跑 JSVM 规则引擎），业务类型与负载都对不上；②「若音频在后台播放时被打断，系统会自行检测和停止长时任务，音频重启播放时，需要再次申请长时任务」 | 三处一起改：① `BackgroundService` 注册取消/挂起回调（原因码自己映射成中文名，含 API 26 的 `detailedReason` / `suspendMessage`），被取消时按官方要求**重新申请**长时任务，重试 2 次仍失败才停并明确告知用户；② **App 在后台就不预取**（`EntryAbility.onBackground` 写 `inBackgroundSignal`，`ReaderFetch` 读它），让后台负载符合 AUDIO_PLAYBACK 的「典型负载」；③ AVSession 的 `setAVPlaybackState` **带 position 且随进度更新**——官方要求「播放状态…需及时更新」，状态长期不更新会被判成 `SYSTEM_CANCEL_AUDIO_PLAYBACK_NOT_RUNNING` |
| 书架里的书「删不掉」 | 删除入口只有**长按菜单**，没有可见按钮；长按是隐藏交互，很多人发现不了 | 每张卡片右上角加「⋯」`bindMenu`（同一份菜单，含「从书架移除」），长按照旧可用 |
| `devecocli` 已经报 `successfully` / `Smoke: PASS`，却还在反复重试或等待 | devecocli 把**进度行和 `New version available` 写到 stderr**，PowerShell 把它们渲染成红色 `NativeCommandError`；**退出码其实是 0**。看红字误以为失败 | 判成功只看 `$LASTEXITCODE` 或输出里的 `successfully` / `PASS`，不看有没有红字；嫌吵就加 `2>$null`。**返回成功就立刻结束这一步**，别重复调 |
| 子组件里的按钮点了没反应 / 报 `xxx is not callable, xxx is undefined` | 把页面的 `@Builder` **当值**传给子组件的 `@BuilderParam`（`Child({ trailing: this.myBuilder })`）时，builder 里的 `this` 指向**子组件**而不是父页面 → 读父页面 `@State` 得到 `undefined`、调父页面方法直接崩。实测：点「找书」崩溃，菜单里读开关状态永远显示「关」 | 改用**尾随闭包**：`Child({ ... }) { this.myBuilder() }`，内容在父页面上下文构建，`this` 正确 |
| 切深浅色 / 主题后，当前页面颜色不变（别的页面重新进又是对的） | ArkUI 是**最小更新**：只有 build 里**读过**某个状态变量的节点才会更新。颜色藏在 `AppTheme` 的**静态 getter** 里，框架看不到「它依赖 `darkSignal`」 | 在页面根用 `if (this.ui.dark) { this.pageBody() } else { this.pageBody() }`（两个分支同一个 `@Builder`）：条件翻转时整棵子树重建，getter 重新求值。`reader/` 外的 7 个页面都已这样接 |
| 阅读菜单里点「深空」要点两遍才生效（切回浅色主题同样） | `ThemeSync.applyTheme` 先 `await Settings.set(K_LAST_LIGHT)` 再 `push()`；`push` 里的 `darkSignal.set()` 会**同步**通知 `Reader` 的订阅回调，而那个回调**回读 DB** 里的 `reader.themeIdx`。此刻 `ReaderPrefs.saveTheme` 那条异步写还没落库 → 读到旧值 → 把刚选的主题冲回去。只有**进出深空**才会翻 `darkSignal`，所以只有这一颗按钮需要点两遍 | 主题索引的内存态由 `ThemeSync.currentTheme()` **同步**暴露，订阅回调里只读它、绝不回读 DB；`applyTheme` 把 `push()` 提到落盘之前（先广播，再写库）。**更根本的一层**：`Settings` 现在读走内存缓存、写用 `ON_CONFLICT_REPLACE` 一条语句 upsert（旧实现是「insert 撞主键 → catch 里再 UPDATE」两次往返，真正生效的那次排在别人的 query 后面），所以「写完立刻读」不再依赖异步落库的时序 |
| 全新模拟器跑单测，进程随机中途退出（`TestAbility onDestroy unexpectedly!`），settings 类必现 | 模拟器冷启动后主 App **从未运行过**，el2 数据目录没初始化，测试进程里 `getRdbStore` 触发 `null assertThread` 静默杀进程（exit 0，无崩溃转储；逐类跑全部 PASS、只有碰 DB 的类死） | 跑 `tools/run-tests.sh` 前**先 `aa start` 启动一次主 App**；烟测脚本 `tools/uidrive.py`（devecocli ui layout 文字定位） |
| 朗读时通知栏/锁屏没有媒体播控卡片（播控中心却有条目） | 通知栏/锁屏播控页由「应用进程的**媒体音频流**启动时触发（官方 FAQ faqs-avsession-25）；TTS 走引擎**内部播报**（playType=1），应用进程没有音频流，触发器从未点火。AVSession 只驱动播控中心条目。实况窗三方无媒体场景（Live View Kit 需 AGC 权益） | **已实施（方案 A，2026-10-25）**：`playType=0` 只合成（onData 拿 PCM）+ 应用进程 `AudioRenderer(STREAM_USAGE_AUDIOBOOK)` 自渲染（`TtsService`），真机通知卡片待验。完整分析、实施记录与验证清单见 `docs/tts-media-card.md` |
| 自渲染后某段「秒失败」，下一段却播了上段的时长（如 16 字播 15 秒） | ① 引擎 `onStart` 报 `audioChannel=3`，按报告值建 renderer 直接失败，且失败后引擎**继续合成**；② 引擎 busy 时新 speak **排队**，旧请求的 onData 带旧 requestId 打到新 listener 上（token 检查通过）→ 旧段 PCM 灌进新段 | ① 声道**固定 CHANNEL_1**（PCM 实为单声道，32KB/s 实证），`audioChannel` 只记日志；语速校准同样不能用报告值（时长会缩短 3 倍）；② listener 全回调**校验 requestId**，失败路径统一 `abortEngineAndRender`（token++ + engine.stop + flush）切断引擎 |
| 真暂停后朗读段报错失败（模拟器 hilog：`write 返回 0`） | 合成约 18× 实时，暂停时 PCM 队列常有积压；**PAUSED 状态下新发起的 `write()` 直接返回 0**（被拒）。pending 的 write 挂起没问题，新调用不行 | 写循环暂停期间**不发起新 write**（`waitResumed` 100ms 轮询）；被暂停打断的写（含 pending write 返回 0）等恢复后**从断点续写**；write 连续 3 次失败再把断点塞回队头、**重建 renderer 一次**（模拟器上 renderer 会偶发底层失效，state 为空串），见 `TtsService.writeAll` |
| 书源几百个时，点「体检」界面像死了 | `ForEach` 全量建 458 行 + 每条结果都 `checkedVersion++` 触发整表 key 重算（O(n²)）+ `garbage()` 在 build 里调 3 次 | `LazyForEach` + 结果内联到行只通知该行 + 垃圾数改 @State + 列表读 `listSourcesBrief()` 轻量列。见 `docs/performance-search-sources.md` |
| 多源搜索「越搜越卡」 | 每源 `onPartial(hits.slice())` 全量拷贝 + 页面 `rebuildRows(全量)`：n 源 × m 条 ≈ m·n²/2 | `MultiSearch` 改增量 `onBatch`；合并抽成 `SearchMerge`（配单测）；页面攒 80ms 一批刷 `LazyForEach` |
| 点搜索结果「加入书架」要等好几秒 | `addToShelf` 对 2,500 章逐条 `await insert()` 且不在事务里；书源导入同样 | `Db.batchInsert()`（分片 200）+ 写库一个事务；导入整包一个事务（实测 300 源 2.4 s） |
| 换源卡在「切换中」几十秒 | 同步兜底每源最长 15 s 且独占唯一引擎队列，换源的「抓详情+目录」排在它后面 | 兜底分策略：搜索 `RULE_ONLY`(+上限 8) / 换源 `NEVER` / 体检 `RULE_ONLY`。见 `service/MultiSearch.ets` |
| 「筛出 2 个」和「没有匹配」同时显示 | 用**普通字段**做渲染分支：`keyword` 触发的那次重建读到的是 `applyFilter()` 之前的值，之后又没有 @State 再变 | 参与渲染判断的派生态一律 `@State`（`visibleCount`/`allSearchable`/`scopeCount`） |
| 过滤后点「删除垃圾源」，连看不见的源一起删了 | `garbageRows()` 遍历全部行，而体检只跑可见行 | 可见性口径一致：体检 / 统计 / 批量停用·删除只看 `viewRows` |
| 离开搜索页后，下一个页面搜索明显变慢 | `MultiSearch` 取消只看 `cancelled`，而新一轮 `run()` 开头把它重置成 false → 旧的那轮继续跑完几百个源，占住引擎队列 | `stopped(myRun)` = `cancelled` 或 `runSeq !== myRun`；三页 `aboutToDisappear` 里 cancel。A/B：中途返回 295/302（取消=是）vs 不返回 302/302（取消=否） |
| 引擎 init 失败一次后再搜索就崩进程（SIGTRAP） | `doInit()` 无条件 `new ThreadWorker`；上次 init 抛错或 Worker 崩了句柄还在，重试又起一个 → 两个 Worker 碰 JSVM（§1.1） | `terminateWorker()` 收口：起新的之前先停旧的，**初始化失败也停** |
| 换源后进度落到不相干的章 / 章名为空 | `switchSource` 用 `book.total_chapter` 当当前章上界，历史数据可能没跟上 → clamp 到不存在的行 | 用实际行数 `BookService.chapterCount()` |
| 体检结果回来时列表“抽动” / 刷错行 | 异步结果用创建时的 `visibleIndex`，用户改了过滤后那个下标是别的行 | `notifyRow(row)` 先校验 `viewRows[i] === row` 再通知 |
| 详情页/书架显示「读到第 300 / 601 章」，正文标题却写「第240章」 | 进度数字用的是**目录行号**（`progress.chapter_index + 1`），而正文标题里是书自己的章号；目录里每夹一个卷名/公告，两套数字就差一格 | 所有「读到哪」的展示统一走 `common/ChapterNo`（解析标题里的实际章号）+ `common/ChapterProgress`（拼文案）；解析不到章号时只显示章名，不编数字。四个展示点（详情/书架/阅读菜单/目录）共用，别各写一份 |
| 目录里没有章号的章节（卷名/上架感言）点进去报「正文为空」/「打不开这一章」 | 书源目录把卷名、空标题也当章节入库；卷名没有正文，`fetchContent` 拿空/无效 URL 必然失败。阅读页按 `curIndex ± 1` 跨章，一定会撞上 | 用 `common/ChapterIndex` 建**可读序列**（卷名/空标题剔除，安全阀：全书一章带号的都没有时不过滤）；目录页标「卷名」不可点，阅读页的 `chapters` 只用 `ci.readable`，窗口/页脚/朗读/预取全部天然跳过。正文确实拿不到的（公告类）停在错误页，给「跳到下一章」；本次会话内记住失败章，重试可清 |
| 阅读正文还没加载出来时，点屏幕中间呼不出菜单 | `onClick` 只挂在 `ReaderPageView`（正文组件）上；`loading` 分支只有一个 `Text`，没有点击处理 | 加载态整块占位区可点开菜单（`components/ReaderStatusView.ets`）；错误态另给「打开菜单」文字入口，不挂外层 `Column`（会和 EmptyState 按钮冒泡冲突） |
| 短章（1 页）前后滑动后，正文显示邻章末页、页脚却写新章第 1 页（示例书 249→请假章→250） | 滑动跨章时用户停在槽位（窗口下标 0 或 N+1），换章后目标页下标 `pageIndex + 1` **恰好与换章前相同**（短章都是 1）→ `.index()` 属性没变化，ArkUI 不重新定位，Swiper 继续停在槽位那一格 | 换章成功后用 `SwiperController.changeIndex(pageIndex + 1, false)` 强制定位（`NavHooks.resetSwiper` + `Reader.swiperCtl`）。**只靠 `.index()` 不够**，同值不触发重定位 |
| 详情页显示「读到第 253 章」，正文实际是第 250 章 | `progress.chapter_index` 存的是 **DB 行号**，而代码用 `chapters[readIndex]` 当**数组下标**取章名；目录 idx 有空洞/偏移时两者不等 | 一律按 `Chapter.index === dbIdx` 查（`BookDetail.reloadProgress`）；`Toc.initialIndex` 这类把 DB idx 直接当数组下标的地方同样要换算 |

---

## 6. 禁区

**不要做这些。** 每条都有代价。

1. **不要写「同步书源 → 异步书源」的自动转换器。** 缺一个 `await` 就是静默错误，比不做更糟。
2. **不要开第二个 Worker 跑 JSVM。** 直接崩进程（§1.1）。
3. **不要把 TTS 放进 Worker。** 应用挂起后 Worker 会被暂停，后台朗读必断。
4. **不要删 `HttpFetch` 里的 UA。** 会导致「空响应但 200」（§1.2）。
5. **不要用 `\p{...}` 正则。** 编译期就失败（§1.3）。
6. **不要凭记忆写 HarmonyOS API。** 按 §8 的三层优先级查，查不到就写「待验证」。
7. **不要在 ArkTS 里用 `any` / `unknown`。** `arkts-no-any-unknown` 直接报错。
8. **不要把「安装成功 + 快速集通过」说成「听书真机已验证」。** 锁屏控件、耳机线控、人耳出声**仍未验**。
9. **不要把 `requestSync` 放 UI 主线程。** 它会阻塞到返回。
10. **不要给单行塞 >2 MB 数据进 RDB。** 硬限制。
11. **不要把探针代码/页面放回 `entry`。** 探针域必须留在 `probe` feature HAP；放回 entry 会重新进 release 包（module.json5 单份，没法按 buildMode 区分）。
12. **不要在 `appcore` 里 import `entry`/`probe`，也不要漏加 `Index.ets` 导出。** HAR 不能反向依赖 HAP；漏导出就是编译错。

---

## 7. 编辑约定

| 项 | 约定 |
|---|---|
| 语言 | 对话/注释/文档一律**简体中文**；标识符保持英文 |
| `.ets` / `.js` / `.md` | **UTF-8 无 BOM** |
| `.ps1` | **UTF-8 with BOM**（PS 5.1 需要） |
| 探针 id | `阶段.模块.动作` 风格，如 `v1-engine` |
| 新增探针 | **先问「能不能写成单测」**：纯逻辑/纯数据一律进 `entry/src/ohosTest/`，不新增探针。只有单测做不了的平台能力才在 `probe/src/main/ets/probe/ProbeRunner.ets` 的 `buildProbes()` 加一行 `list.push(new ProbeItem(...))`，并同步 `dispatch()` |
| 跨模块符号 | 新增被 entry/probe/单测使用的符号，必须同步加进 `appcore/Index.ets` |
| 新增单测 | 测试文件放 `entry/src/ohosTest/ets/test/`，并在 `List.test.ets` 里 import + 调用 |
| 改 Models | 必须同步：字段 → DDL → 迁移 → `sourceToJson` → `ForEach` key |
| 提交信息 | 中文 |
| **提交时机** | **每次代码/文档改动都必须提交**（见 §7.1） |

### 7.1 提交纪律

本仓库有 git 历史（`main` 分支），**改完就提交，不要攒着**。

| 规则 | 说明 |
|---|---|
| 一次改动 = 一次提交 | 改完一批相关文件就 `git add` + `git commit`，不要攒到下一轮 |
| 提交前自查 | `git status` 确认没有误带构建产物（`build/`、`.hvigor/`、`.cxx/`、`oh_modules/`、`.cache/` 已被忽略） |
| 提交信息用中文 | 格式：`<类型>: <一句话>`，类型用 `feat` / `fix` / `docs` / `refactor` / `chore` / `test` |
| 提交信息写「为什么」 | 说明动机与影响，不要只写「改了 XX 文件」 |
| 验证过再提交 | 按 §4.1 分级跑过对应验证再提交；**没验证就别写「已修复」** |
| 不提交密钥 | 签名文件（`p12`/`cer`/`p7b`）在 `~/.ohos/config/`，不在仓库内；确认没被误加进来 |

```powershell
cd <仓库根>
git status --short          # 看改了什么
git add -A
git commit -m "fix(阅读页): 跨章接力回声改为计数制，避免吞掉用户真实滑动"
```

> ⚠️ 本目录**自身是独立 git 仓库**（父目录 `<工作区父目录>` 也是仓库，两者互不相干）。
> 在本目录里跑 git 命令不会影响父仓库。

---

## 8. 想深挖去哪

**这是唯一的文档索引。** 全仓 13 份文档：本文、[README.md](README.md)（项目现状 + 怎么跑）、`docs/` 下 11 份。

| 想知道 | 看 | 状态 | 读法 |
|---|---|---|---|
| 项目是什么、现在做到哪、怎么跑 | [README.md](README.md) | 参考 · 当前 | 通读 |
| 要做什么、多少、什么顺序（82 项核对） | [docs/legado-harmony-scope-locked.md](docs/legado-harmony-scope-locked.md) | 计划 · 有效 | 查表 |
| 平台能力怎么映射（77 个 host API、JSVM、TTS） | [docs/architecture.md](docs/architecture.md) | 参考 · 有效 | 按需查 |
| 怎么证明做成了（验证体系 + 勾选表） | [docs/verification-plan.md](docs/verification-plan.md) | 计划 · 执行中 | 查勾选表 |
| 每项验证的实测数字 | [docs/p0-verification-log.md](docs/p0-verification-log.md) | 记录 · 只读 | **当手册，别通读** |
| 还差哪些书源语法 | [docs/rule-compatibility-matrix.md](docs/rule-compatibility-matrix.md) | 参考 · 有效 | 按需查 |
| legado 的 `exploreUrl`/翻页机制（源码级） | [docs/legado-exploreurl-page-mechanism.md](docs/legado-exploreurl-page-mechanism.md) | 参考 · 有效 | 按需查 |
| 视觉/交互哪里不足、按什么顺序改 | [docs/visual-ux-report.md](docs/visual-ux-report.md) | 参考 · 有效 | 查优先级表 |
| 视觉/交互怎么改、分几批、进度到哪 | [docs/visual-ux-plan.md](docs/visual-ux-plan.md) | 计划 · 执行中 | 查批次与勾选 |
| 朗读通知栏媒体卡片为什么不出现、怎么解决 | [docs/tts-media-card.md](docs/tts-media-card.md) | 分析 · 有效 | 查证据链与方案 A |
| 书源管理 / 搜索为什么假死、慢，怎么改的 | [docs/performance-search-sources.md](docs/performance-search-sources.md) | 记录 · 有效 | 查根因表与实测数据 |
| 第一次用这个 App 的人会卡在哪、先改什么 | [docs/ux-first-use-review.md](docs/ux-first-use-review.md) | 记录 · 有效 | 查 P0 清单与 §5.1 |

> **文档维护**：新文档一律进 `docs/`，加状态头，并同步改本表——**不另建索引文件**。
> 被取代的历史版本不留在仓库，需要时查 git 历史（`git log --all -- docs/`）。

### 查 HarmonyOS API 的三层规程（强制）

| 层 | 来源 | 擅长 |
|---|---|---|
| 1 | **SDK `.d.ts` 原文**（`sdk\default\openharmony\ets\**`、`sdk\default\hms\ets\**`） | 精确签名、`@since`、枚举、`isSystemApi` |
| 2 | **`devecocli docs search/read`** | 参数语义、**官方 FAQ**、错误码、最佳实践 |
| 3 | **本地文档快照 grep**（`<本地文档快照>\ohdocs`、`hos-docs`） | 可离线 grep、**比 CLI 库更新** |

**两次真实教训**：
- `extraParams['playType']` 的 `0/1` 语义**只在第 2 层 FAQ 里**，SDK 的 `.d.ts` 只写 `Record<string, Object>`。
- `requestSync` 是 API 26 新增，`devecocli docs search` **空结果**，只有第 3 层快照有签名。

按类别选层：HMS Kit → 层 2；API 26 新增 → 层 1 再层 3；错误码 → 层 2。

---

## 9. 当前进度（别重复劳动）

**已完成**（有实测证据，别重做）：
**正文缓存版本 + 翻页兜底补强（2026-12-11）**（用户报 376 章「最后一句话不加载」：离线实测站点 3 页都在、
单页抓取结果含末句，完整正文在阅读页 9/9 页可正常显示末句 → 排版无问题；真机缺尾是修复前缓存的旧正文，
正文缓存按 URL 永久保留、刷新本章才会重抓。改动：① `ContentCache.CACHE_VERSION`（=3）在抓取逻辑升级后
自动清一次正文缓存；② `rules.js` 的 `collectContent` 在书源 `nextContentUrl` 求值空/自环/抓不到时，
也用页面「下一页」链接兜底。验证：Node 离线跑同份 rules.js 四场景全 PASS，debug/ohosTest 编译通过；
新增 5 条单测（待设备回归）。**用户要求本次不做模拟器测试**） ·
（42 → **16 项**，公开脱敏版移除依赖真实书源的 12 号后为 15 项，只留单测做不了的平台能力；
规则 L1/L2/L3、正文/目录分页、exploreUrl、编码、P0 缺口、DB CRUD/联查/持久化、阅读窗口不变式
全部迁 hypium 单测（现 **148 个用例全绿**），一次性 gate 探针（30 分钟长跑 / 引擎回收 / 内存分项 /
多 Worker 崩溃 / 媒体卡片实验）删除、结论归档；
**工程拆成 `appcore`(HAR) + `entry`(HAP) + `probe`(feature HAP)**：release 用
`devecocli build --product release --build-mode release` 纯构建配置隔离——release APP 只含 entry HAP
（1.47 MB）、module.json 只有 EntryAbility、abc(700.9 KB) 无探针页面/代码；不再有临时改源码的脚本；
修 bug 的固定顺序写入 §4.0） ·

**测试体系**（hypium 单元测试 148 个用例 · 全部跑在模拟器上，**不占真机**；一键脚本 `tools/run-tests.sh`）·
**测试夹具**（`test/Fixture.ets`：假域名 + 正文预填缓存，**测试不碰用户数据**；探针 13 造 / 14 清）·
书源规则引擎（CSS/JSONPath/`@js:`/`&&`/`@get:`/`{{}}`）· 搜索/详情/目录/正文 · 编码（GBK/GB18030/Big5）·
发现页 `{{page}}` · 单章多页 · 目录分页 · **RDB 六表** · BookService ·
**书架／搜索／详情／目录／阅读／书源六页** · **精确分页**（`measureTextSize` 实测 + 二分填满，见 §1.7）·
TTS 朗读 + 逐段高亮 + 自动翻页 · 后台播放 · AVSession · 定时停止 ·
**TTS 自渲染（方案 A）**（`playType=0` 只合成 + 应用 `AudioRenderer(AUDIOBOOK)` 播放 + drain 判完成；**真暂停断点续播**、来电自动暂停/恢复；`cpsEma` 按 PCM 字节校准；listener 校验 requestId 防引擎排队串段；模拟器探针 15（原 41）五项全过 + 业务全流程验证，见 `docs/tts-media-card.md`） ·
**四套主题 + 字号／行距／段距／页边距／语速（持久化）** · **正文缓存 + 预取（离线可读）** ·
**书源管理**（启用开关 / 删除连带清书 / 粘贴 JSON / 订阅 URL / **体检 + 批量停用·删除垃圾源**） ·
**书源 `header` 透传**（JS 对象字面量 / `@js:` / `<js>` 由引擎求值；单请求与并发预取都带） ·
**多源并发搜索**（8 路异步预取 + 单 Worker 解析 + **边搜边出**，实测 30 源 1.8~4.4 秒） ·
**阅读菜单上一章/下一章** · **目录落到当前章** · **目录标出已缓存章节**（「缓存」徽标 + 顶栏「已缓存 N 章」，按 URL 比对，所以只算**当前源**缓存过的） · **换源**（详情页 + 阅读菜单，按章节名保留进度） ·**真机安装 + 快速集通过**（HOP-AL10 / HarmonyOS 7.0.0.109 / API 26） ·
**探针台搜索 + 3 项快速集 + 停止 + 单跑隔离** ·
**跨章滑动接力**（窗口**恒长双槽** `[头槽] + 本章页 + [尾槽]`，长度恒为「页数+2」、`index` 恒为 `pageIndex + 1`，**下标一次都不平移**；跨章与章内同为原生滑动动画；滑到槽位后 `onAnimationEnd` 换章；槽位内容**只由章号决定**，「我刚离开的那页」自动落在新章正确的槽位上，不需要 carry；邻章后到只换槽内文本、**不产生任何 onChange**；槽位没内容时显示提示页而不是重复页；回声判「离当前 `pageIndex` 一页之内」，不用时间窗也不用计数；`paginateInto` 单独分页不污染本章偏移表；双向预取后 5 / 前 2；探针 36/37 已删，窗口不变式由 reader-window.test.ets 单测覆盖） ·
**九宫格点击**（左中上一页 / 中中菜单 / 其余 7 格下一页） ·
**阅读时自动预取后 5 章 + 缓存弹窗**（数字输入框 / 「接下来 100 章」快捷 / 空输入回落 5） ·
**字体与布局面板紧凑化**（2×2 步进 + 主题横排，240vp → 约 100vp） ·
**书源本地 JSON 文件导入**（`DocumentViewPicker` + `FileUri`，零存储权限） ·
**备份与恢复**（5 张表 → JSON 文件，保留原 id 与进度；恢复走事务 + 二次确认） ·
**阔折叠/宽屏适配**（`common/Layout.ets` 统一限宽：内容页 760vp / 弹窗 620vp、**正文按用户要求不限宽**；书架按可用宽自动换列（1 列横排行卡 / ≥2 列竖排封面网格）；阅读页 `onAreaChange` 同时校准宽高。折叠模拟器 Mate X7 实测展开态 3 列封面网格 + 宽屏正文） ·
**书架卡片「⋯」入口**（可见菜单，含「从书架移除」；长按菜单保留。解决「书加进去删不掉」） ·
**书源管理与搜索的性能改造**（LazyForEach + 增量合并 + 轻量列表查询 + 批量写库 + 引擎后台预热 + 兜底分策略；实测 301 源搜索 6.1 s、300 源体检 6.7 s、300 源导入 2.4 s、302 源换源 5.5 s，单测 82 全通；根因与数据见 `docs/performance-search-sources.md`；**交付后自检又修了 4 个问题**（离开页面不停旧搜索 / init 失败重试双 Worker / 换源章数取错 / 行下标过期），见该文档 §六） ·
**章号口径与卷名跳过（2026-12-03）**（`common/ChapterNo` 解析标题里的实际章号（阿拉伯/中文数字）、`common/ChapterIndex` 建可读序列并剔除卷名/空标题、`common/ChapterProgress` 统一详情/书架/阅读菜单文案；目录页卷名标「卷名」不可点；阅读页 `chapters` 只装可读序列，窗口/页脚/朗读/预取天然跳过；正文确实拿不到的公告类停在错误页给「跳到下一章」，本次会话内记住失败章；加载中整块占位区可点开菜单（`ReaderStatusView`）；`NeighborLoader` 处理邻章抓取失败。单测 110 全通；夹具探针（现 13 号）新增含卷名/公告的断言；装机实测折叠/展开两态） ·
**阅读菜单重排 + 夜间一键（2026-12-03，用户复核）**（`ReaderSheet` 一级只留高频：**目录 / 夜间 / 字体与布局**；朗读·换源·详情降为次级，刷新本章·缓存章节收进「⋯」面板；左上角箭头改「‹ 退出」；「夜间」按钮在**深空 ↔ 上次浅色**间一步切换（`ThemeSync.toggleNight` + `lastLight` 内存态，不回读 DB）；书架「⋯」的深色开关扩成**三态**（跟随系统 / 开 / 关，`ThemeSync.setDarkMode`，勾选当前项）。单测 110 全通；折叠/展开两态实测菜单布局与各入口。背景与改法见 `docs/ux-first-use-review.md` §5.3–5.4）

**未做**（按优先级）：

| 优先级 | 任务 | 前置 |
|---|---|---|
| P0 | 真机听书验证（**通知栏/锁屏媒体卡片 = 方案 A 最终判据** + 锁屏控件 / 线控 / 人耳出声 / 来电焦点） | 已装好，待人操作，检查单见 `docs/tts-media-card.md` §五 |
| P1 | `java.connect`（POST）+ `book.*`/`chapter.*` 上下文 | 需真实样本 |
| P2 | 发现页 UI（引擎已支持 `exploreUrl`，只差入口） | — |
| P2 | `%%` 交错合并、「撞下一章就停」 | — |
| P2 | 进度条拖拽／选中复制／亮度／音量键翻页 | — |
| P3 | `@XPath:`、`exploreUrl` 的 `@js:`、`cookie.*` 持久化 | — |
| P3 | 字体导入／页眉页脚／书签笔记／替换净化（备份已做） | — |

> 82 项功能逐项核对（19 完成 / 24 部分 / 39 未做）见
> [docs/legado-harmony-scope-locked.md §六·补](docs/legado-harmony-scope-locked.md)。

**书源样本**：公开仓库不包含任何真实书源、内置示例源或抓取样本；书源由使用者自行导入。
开发时曾用一份 458 条的真实书源集合验证过整包导入（过滤出 297 条文本源）：
其中绝大多数写 `class.` / `tag.` / `id.` 方言，引擎已支持（见 §5）。那份集合不在仓库里（第三方内容，不适合入库）。
legado 基线的 `bookSources.json` 已被上游清空。
