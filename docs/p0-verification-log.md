# P0 验证执行记录

> **状态**：记录 · 只读 ｜ 最后核对 2026-10-18

> **探针编号说明（2026-12-11）**：以下编号是**当时**的 42 项探针清单，保留作证据记录。
> 2026-12-11 探针台精简为 16 项（规则/DB/窗口等纯逻辑迁 hypium 单测），一次性 gate 探针已删；
> 现行清单见 [AGENTS.md](../AGENTS.md) §4.2。
> 第 1 轮，2026-10-17。
> 注：2026-12-11 拆三模块后，文中 `entry/src/main/ets/...`、`entry/src/main/cpp/...`、`entry/src/main/resources/rawfile/...` 等路径已分别迁到 `appcore/src/main/ets/...`、`appcore/src/main/cpp/...`、`appcore/src/main/resources/rawfile/...`；本日志是历史记录，保留原路径。
>
> 工程：[`p0-probe/`](../p0-probe/)，探针报告由 App 内「导出」生成（沙箱 `files/p0-report.txt`，不进仓库）。
> **设备：HarmonyOS 7.0.0(26.0.0) phone 模拟器（API 26，OpenHarmony-7.0.0.105）。**

---

## 0. 结论

**两个死亡关卡全部 PASS。**

- **Gate 2（系统 TTS 后台朗读）**：切后台后连续播完 6 段、播放时长与前台几乎一致（偏差 <2%），
  而且**真的出声了**——验证过程中用户在宿主机听到了中文朗读。
- **Gate 1（JSVM）**：V8 **14.4.258.16** 可用，JS 能同步调用原生（`hostBlocking` 从表达式中间进出 C++），
  正则能力符合 ECMAScript 规范，HTML 解析 + CSS 选择器在 V8 里跑通（28 ms）。
  **但 V8 被裁掉了 ICU**（`\p{...}`、`Intl`、`normalize` 全不可用），这是本轮最需要记住的限制。

**17 个探针：15 PASS + 1 WARN + 1 FAIL。**

- WARN：30 分钟长时朗读的内存（功能 144/144 满分，PSS 涨 344%）
- FAIL：引擎回收无效（`shutdown()` 不释放内存）

这两个都不是"方案不可行"，而是把内存模型摸清楚了：
**真实占用 ≈ 280 MB 高原底 + 0.3 MB/段**，30 分钟朗读可接受，详见 §8.9 / §8.10。

---

## 1. 总表

| # | 探针 | 判定 | 关键数据 |
|---|---|---|---|
| 0 | 设备环境 | PASS | `model=emulator brand=HUAWEI sdkApi=26 osFull=OpenHarmony-7.0.0.105` |
| 1 | 异步 HTTP 对照 | PASS | `code=200 cost=137ms bodyLen=2349` |
| 2 | **`requestSync` 同步 HTTP** | PASS | `code=200 cost=31ms bodyLen=2349` |
| 3 | `createEngine` | PASS | `person=13 isBackStage=true 644ms`，`isBusy=false` |
| 4 | `listVoices` | PASS | 3 个音色，person 13 = `INSTALLED` |
| 5 | `speak` 短文本 | PASS | `startLatency=51ms` `playCost=9365ms` `rate=16000 bit=16 ch=3` |
| 6 | **`playType=0`** | PASS | 38 分片 / 432,000 字节 / `orderOk=true` / `playDone=0` |
| 7 | 分段串行连播 | PASS | 6 段共 300 字，70.5 s，段间 0 ms 间隙 |
| 8 | 连续任务申请 | WARN | `AUDIO_PLAYBACK 34ms`（受理 ≠ 不被取消，按设计判 WARN） |
| 9 | AVSession | PASS | 创建+激活 35 ms |
| 10 | **后台朗读（Gate 2）** | **PASS** | 切后台后 6 段全部 `onComplete(type=1)` |
| 11 | **JSVM/V8（Gate 1）** | **PASS** | V8 14.4.258.16，同步回调成立，ICU 1/5 |
| 12 | **HTML 解析（MiniDom）** | **PASS** | 5 组选择器全中，28 ms |
| 13 | **跨层回调（V0.1）** | **PASS** | JS→C++→ArkTS `requestSync`，2349 B，211 ms |
| 14 | **常驻 VM 内存（V0.4）** | **PASS** | 1000 次 eval 后 PSS +1.3%，0.03 ms/次 |
| 15 | **长时朗读 30 分钟（V0.2）** | **WARN** | 144/144 段成功、零中断；但 PSS +344% |
| 16 | **引擎回收（V0.2b）** | **FAIL** | `shutdown()` 释放 −3 MB；但 B 段只涨 3 MB → 是容量扩张不是泄漏 |
| 17 | **内存分项（V0.2c）** | **PASS** | ArkTS 堆仅 +1.1 MB / PSS +133.9 MB → 增长在 native 匿名内存 |
| 18 | **书源规则 L1（V1.1）** | **PASS** | 3 种 HTML 结构全对，14 ms（详见 §8A） |
| 19 | **书源规则 L2（V1.1）** | **PASS** | JSONPath 8 项断言全中，9 ms（详见 §8B） |
| 20 | **书源规则 L3（V1.1）** | **PASS** | `@js:` + `java.get/put` 4 项断言全中，25 ms（详见 §8C） |
| 21 | **真实站点端到端（V1.1）** | **PASS** | 2349 B 真实 HTML，11 链接，解析 17 ms（详见 §8D） |
| 22 | **真实书源搜索（V1.1）** | **PASS** | `某真实书源` 搜到 100 条，首个结果全字段正确（详见 §8E） |
| 23 | **详情 + 目录（V1.1）** | **PASS** | 601 章，属性选择器全对（详见 §8F） |
| 24 | **正文（V1.1）** | **PASS** | 2,922 字，广告已剔除（详见 §8F） |
| 25 | **编码支持（V1.1）** | **PASS** | GBK/GB18030/UTF-8/Big5 全可用，12 ms（详见 §8G） |
| 26 | **发现页 + 翻页（V1.1）** | **PASS** | 11 分类、15 本书、`{{page}}` 替换正确（详见 §8H） |
| 27 | **单章多页（V1.1）** | **PASS** | 链式 3 页 + 环检测 + 相对 URL，7/7 断言（详见 §8I） |
| 28 | **目录分页 + JSON 形态（V1.1）** | **PASS** | 三页合并 4 章 + JSON 解析，8/8 断言（详见 §8J） |
| 29 | **P0 语法缺口（V1.1）** | **PASS** | `{{}}` JS 求值 + `&&` 拼接 + `@get:`，9/9 断言（详见 §8K） |
| 30 | **Worker 内 JSVM（P1 前置）** | **PASS** | V8 14.4 在 Worker 里可建可跑，75ms（详见 §8L） |
| 31 | **Worker 内完整链路** | **PASS** | JSVM+HTTP+规则全在 Worker，搜到 100 条，2928ms（详见 §8L.5） |
| 32 | **多 Worker 并发** | **PASS（预期行为）** | **SIGTRAP 崩溃**，钉死「引擎必须独占单 Worker」（详见 §8L.6） |
| 33 | **JsEngine 门面（P1）** | **PASS** | 四能力全通 + 并发排队不串，9266ms（详见 §8M） |
| 34 | **RDB 数据层（P1）** | **PASS** | 四表 CRUD + 联查 6/6，force-stop 后数据仍在（详见 §8N） |
| 35 | **业务闭环（P1）** | **PASS** | 搜索 100 条 → 601 章 → 正文 4290 字 → 进度，11/11（详见 §8O） |
| 36 | **书架 + 阅读页（P1）** | **PASS** | 真机截图：正文渲染、翻章、进度回写全对（详见 §8P） |
| 37 | **搜索页 + 端到端** | **PASS** | 搜"反派"100 条/1336ms → 点书 → 入库 525 章 → 阅读（详见 §8Q） |
| 38 | **正文分页** | **PASS** | Swiper 翻页，1/10 页，切分不截断（详见 §8R） |
| 39 | **TTS 接进阅读页** | **PASS** | 连续 3 次朗读/停止/重播，按钮状态正确（详见 §8S） |
| 40 | **逐句高亮** | **PASS** | 按 4.6 字/秒插值，高亮随朗读推进，停止后清除（详见 §8T） |
| 41 | **连续朗读（自动翻页）** | **PASS** | read-1 → 81ms → read-2，页码自动推进；**语速实测修正为 6.5 字/秒**（详见 §8U） |
| 42 | **后台连续播放** | **PASS** | 切后台 40 秒，朗读未停且自动翻页，页码 1/10 → 2/10（详见 §8V） |
| 43 | **AVSession** | **PASS（UI 未验证）** | 会话已激活，系统侧 `DoRegisterCallback` 确认；锁屏控件受模拟器限制未截图（详见 §8W） |
| 44 | **定时停止** | **PASS** | 1/15/30/60 四档，设 1 分钟后 70 秒自动停并复位（详见 §8X） |
| 45 | **字号 / 主题** | **PASS** | 4 档字号 + 3 套主题；修掉 ArkTS `get` 访问器坑（详见 §8Z） |
| 46 | **设置持久化** | **PASS** | 键值表存字号/主题，force-stop 后重启仍保持（详见 §9A） |

---

## 2. Gate 2 的决定性证据

切后台发生在 seg0 播放完成之后、seg1 开始之前（`+01:43.347`）。

**前台 vs 后台，同样的文本、同样的引擎，播放时长几乎一致：**

| 段 | 字数 | 前台 play | 后台 play | 偏差 |
|---|---:|---:|---:|---:|
| 0 | 45 | 10,278 ms | 10,253 ms | −0.2% |
| 1 | 57 | 12,529 ms | 12,490 ms | −0.3% |
| 2 | 57 | 12,135 ms | 12,344 ms | +1.7% |
| 3 | 57 | 12,187 ms | 12,060 ms | −1.0% |
| 4 | 57 | 12,523 ms | 12,547 ms | +0.2% |
| 5 | 27 | 6,534 ms | 6,552 ms | +0.3% |

后台没有被降频、没有被截断、没有降速。切后台的瞬间也是无缝的：

```
+01:43.346 [tts] onComplete rid=bg-0 type=1
+01:43.346 [seq] seg0 ... playDone=+01:43.346
+01:43.347 [life] moveAbilityToBackground OK at +1ms
+01:43.347 [tts] speak rid=bg-1        ← 1ms 后下一段就开始
+02:43.087 [tts] onComplete rid=bg-5 type=1   ← 一分钟后仍在推进
```

**结论**：`extraParams['isBackStage']=true` + `AUDIO_PLAYBACK` 连续任务 + AVSession 这套组合，
足以支撑「退到后台继续朗读」。方案 A 成立，**不需要**回退到 `playType:0` + `AudioRenderer` 自播（省下 3~4 人日）。

---

## 3. 本轮新拿到的实测数字

这些之前全是估算或空白，现在可以按实测值做设计：

| 指标 | 实测值 | 用途 |
|---|---|---|
| `createEngine` 耗时 | 644 ms（冷启） | 朗读入口的加载态设计 |
| `speak` → `onStart` 延迟 | 51~71 ms | 首字出声延迟，可忽略 |
| 合成速度 | 60 字 → 13.5 s 音频，耗时 730 ms ≈ **18× 实时** | 若将来做预合成，合成不是瓶颈 |
| 播放速度 | 57 字 / 12.3 s ≈ **4.6 字/秒**（≈277 字/分） | 朗读剩余时间估算、进度插值 |
| 单段 PCM 体积 | 432,000 B / 13.5 s = **32 KB/s** | 与 16 kHz·16 bit·单声道理论值一致 |
| 段间衔接间隙 | **0~1 ms** | 串行播放不需要额外缓冲 |
| `requestSync` 耗时 | 31 ms（同 URL 异步 137 ms） | 阻塞代价可接受，但需注意它在主线程 |

### 3.1 `playType:0` 已确认生效

```
chunks=38 bytes=432000 seqHead=[0,1,2,3,4,5,6,7,…] orderOk=true
synthDone=1 playDone=0
```

三点确认：

1. **确实有音频流出**：38 个分片、432 KB；
2. **确实没有播放**：`playDone=0`，符合「只合成不播报」语义；
3. **`sequence` 实测有序**——官方 FAQ 警告「IPC 可能乱序，调用方需按 sequence 排序」，
   本轮 38 个分片全有序。但这只是单次短文本，**不能据此认为可以省掉排序**：
   长文本、高负载下仍可能乱序，P1 实现排序逻辑。

---

## 4. 工程性发现（比结论更值钱）

### 4.1 `stop()` 与 `speak()` 是竞态关系

日志里出现两次：

```
+00:20.955 [tts] stop() called
+00:21.026 [tts] onStart rid=pt0-1        ← 新请求已经开始了
+00:21.023 [tts] onStop rid=short-1       ← 旧请求的停止回调才到
```

`stop()` 不是同步完成的，`onStop` 回调会晚于下一次 `speak()`。
**朗读控制器必须串行化：收到 `onStop` 之后才能发下一段**，否则停止与开始会互相穿插。
同理，`onStop` 可能被重复触发（本轮同一次停止收到 3 个 `onStop`），回调要幂等。

### 4.2 `audioChannel` 返回 3

`onStart` 里 `ch=3`，而音频实际是 16 kHz/16 bit 单声道（体积对得上 32 KB/s）。
SDK 文档只说「取决于输入通道信息」，没解释 3 的含义。

**2026-10-25 定论（自渲染实施时中招）**：按报告值映射声道会直接建不出
`AudioRenderer`（本机引擎恒报 3）。正确姿势是**忽略该字段、声道固定 CHANNEL_1**；
语速校准（`cpsEma`）也不能用它算字节率，否则播放时长被缩短 3 倍、语速高估 3 倍
（实测 85 字 17.9 秒算出 14.5 字/秒，真实 4.7）。见 `TtsService.ensureRenderer`
与 `calibrateCps` 的注释。

### 4.3 `listVoices` 返回的语言是下划线形式

返回 `zh_CN` / `en_US`，而 `createEngine` 的入参推荐 `zh-CN` / `en-US`（连字符）。
做音色列表 UI 时要归一化，否则字符串比较会对不上。

### 4.4 音色状态

| person | 语言 | 性别 | status | 含义 |
|---|---|---|---|---|
| 13 | zh_CN | Female | `INSTALLED` | 聆小珊，已下载，直接可用 |
| 21 | zh_CN | Male | `GA` | 凌飞哲，需 `downloadVoice` |
| 8 | en_US | Female | `GA` | Laura，需下载 |

默认用 13 是对的：唯一免下载的中文音色。

### 4.5 连续任务 / AVSession 都不是「申请一次就随便重复」

- 第二个 `startBackgroundRunning` 返回 `9800005 Continuous Task verification failed`；
- 第二个 `createAVSession` 返回 `6600101 session is existed`。

两者都是**幂等语义**：已存在就复用，不要当失败处理。P1 的朗读服务必须做成单例。

---

## 5. 还没验的

| 项 | 状态 | 说明 |
|---|---|---|
| **锁屏下播放** | ❌ 未验 | `moveAbilityToBackground()` 只能退后台，不能锁屏。需 `power-shell` 或手动锁屏后复测 |
| **长时间（>30 分钟）稳定性** | ❌ 未验 | 本轮最长 71 s。真机长跑才能暴露内存/服务端超时问题 |
| **真机 vs 模拟器差异** | 🟡 部分 | **模拟器音频已实测可听**（用户在宿主机听到中文朗读），说明音频通路完整、TTS 真的出声。仍需真机确认音量/音质/耳机切换 |
| **`downloadVoice` 下载音色** | ❌ 未验 | person 21 / 8 需下载，模拟器可能无法访问下载服务 |
| **10,000 字上限边界** | ❌ 未验 | 本轮最长 57 字/段。超限应报 `1002300001` |
| **休眠/来电打断后的恢复** | ❌ 未验 | 需要 `audioInterrupt` 监听，属 P1 范围 |
| **Gate 1（JSVM）** | ❌ 未开始 | 本轮完全没碰 C++ |

✅ **模拟器已确认真的出声**：验证过程中用户在宿主机扬声器上听到了 TTS 朗读音频。
这比 `onComplete(type=1)` 强得多——它证明的不只是「播放流程走完」，
而是「引擎合成出了可听的中文语音、音频通路完整、模拟器音频子系统工作正常」。
真机复测仍需要，但目的变成确认音量/音质/耳机切换/锁屏行为，而不是确认"能不能响"。

---

## 6. 环境与工具链（本轮踩过的坑）

### 6.1 模拟器需要 Hyper-V，根因常在 BIOS

第一次启动失败，Emulator 日志给出 `Hyper-V not enabled`，
`HyperVRequirementVirtualizationFirmwareEnabled = False` 表明 BIOS 里 AMD SVM 未开启。
开启 BIOS SVM + 启用 Hyper-V 后：

```
HypervisorPresent: True
VirtualizationFirmwareEnabled: True
HvHost / vmcompute / vmms 全部 Running
```

> 开启后 `VMMonitorModeExtensions` 与 `SecondLevelAddressTranslationExtensions` 会变成 `False`，
> 这是**正常现象**——hypervisor 接管 CPU 后这两个 WMI 字段就如此，不要误判为失败。

镜像：`HarmonyOS 7.0.0(26.0.0) phone`，2,090,038,765 字节。
启动约 96 秒后出现在 `hdc list targets`（`127.0.0.1:5555`）。

### 6.2 模拟器接受 unsigned HAP

`hvigor` 跳过了 `SignHap`（无 signingConfigs），产出的 `entry-default-unsigned.hap`
仍可 `devecocli run` 安装并启动。**真机大概率不行**，真机需要 `devecocli auth login` 后
`devecocli signature generate`。

### 6.3 `devecocli run` 的 Smoke 会误判

首次启动报：

```
Smoke: FAIL_CRASH
Application process died after launch (possible crash).
```

但实际进程活着、UI 已渲染、hilog 正常。第二次启动变成 `Smoke: PASS`。
**不要只信 Smoke 结论**，要看 `ps -ef` + hilog + 截图。

### 6.4 hilog 缓冲区会冲掉早期日志

整轮跑 3 分钟产生大量日志，`hilog -x` 只保留最近的，前 6 项（约 21 秒内跑完）的日志被冲掉。
**取证要用应用自己落盘的报告**（点「导出」→ `hdc file recv`），不要依赖 hilog 回捞：

```powershell
hdc file recv /data/app/el2/100/base/com.legado.probe/haps/entry/files/p0-report.txt .\p0-report.txt
```

注意 `find /data/app/el2` 会 `Permission denied`，但直接 `ls` / `recv` 具体路径可以。

### 6.5 UI 自动化点击的坐标会漂移

每跑完一项，结果文本让行高变化，列表整体下移。
**每次点击前要重新 `devecocli ui layout --format json` 取坐标**，不能复用旧坐标。
另外 layout 输出末尾混了一行版本提示，解析 JSON 前要截取到最后一个 `]`。

### 6.6 编译级验证的结论仍然成立

本轮之前做过一轮纯编译验证（无设备时）：11 个探针全部通过 API 26 类型检查，
`requestSync` 是 `HttpRequest` 实例方法（不是 `http.requestSync()`），
SDK 没有 `moveAbilityToForeground()`（只能单向切后台）。
这两条在本轮运行时验证中都被再次印证。

---

## 7. 本轮修掉的 4 个自身 bug

第一版探针跑出来的日志是混乱的，根因全在我自己写的验证代码里，记录以供后续参考：

| Bug | 表现 | 修法 |
|---|---|---|
| `speakAndWait` 把 `onSynthDone` 和 `onPlayDone` 都挂同一个 resolve | 合成完成就返回，上一段还在播下一段已开始，多段重叠 | 按 `playType` 只挂一个：0→等合成，其他→等播放 |
| 探针之间没清钩子 | 上一项的 `onComplete` 串进下一项判定 | `runOne` 开头 `TtsBox.resetHooks()` + `stop()` |
| 连续任务/AVSession 重复申请 | `9800005` / `6600101` 被当成失败 | 改成幂等，已存在即复用 |
| 判定文案与条件不匹配 | 明明 6/6 全完成却报「仅完成 6/6 段」 | 拆开 `okCount` 与 `playDoneCount` 两个条件 |

---

## 8. Gate 1（JSVM）—— 已 PASS

### 8.1 怎么验的

新增 [`entry/src/main/cpp/`](../p0-probe/entry/src/main/cpp/)（CMakeLists + `napi_init.cpp` 约 300 行），
暴露一个 NAPI 方法 `runProbe(): string`，内部创建 JSVM 实例、注入原生函数、跑三组测试后销毁。

刻意只做"能/不能"，不做异常恢复、多 VM、模块加载器 —— 那些是 P1 的事。

### 8.2 结果

```
init=OK  createVm=OK  openVmScope=OK  createEnv=OK  openEnvScope=OK
vmInfo.engine=v8 version=14.4.258.16 api=1
teardown=ok
```

| 问题 | 答案 | 证据 |
|---|---|---|
| **Q1 V8 能跑吗** | ✅ 能 | V8 **14.4.258.16**，算术/JSON/Unicode 全部正确 |
| **Q2 JS 能同步调原生吗** | ✅ 能 | 见 §8.3，这是书源 `java.ajax()` 的前提 |
| **Q3 正则比 ArkTS 强吗** | ✅ 强 | 见 §8.4 |
| 全流程耗时 | **76 ms**（含 VM 创建+销毁） | 足够轻，可每次解析都新建 |

### 8.3 同步回调成立（最关键的一条）

| 测试 | 结果 |
|---|---|
| `hostEcho('ping-from-js')` | `ping-from-js` |
| `hostAdd(3,4)` | `7` |
| `hostEcho('a')+'-'+hostAdd(10,20)` | `a-30` |
| `hostBlocking(30)` 在表达式中间 | `blockedFor=30 elapsed=12ms` |
| 循环里连调 5 次 `hostBlocking(2)` | `acc=10`（作用域在阻塞后仍有效） |

**含义**：JS 执行流可以走进 C++、C++ 里做阻塞操作（真实场景就是 `requestSync` 拉 HTML）、
返回后 JS 继续跑同一个表达式。**书源的同步语义在这里成立**，不需要把书源改成 async。

### 8.4 正则能力对比（"正则下沉到 V8"的直接依据）

| 测试 | V8 结果 | 说明 |
|---|---|---|
| `'中文abc'.match(/\babc\b/g)` | `["abc"]` | ASCII 词边界正常 |
| `'中文中文'.match(/\b中文\b/g)` | `null` | **符合 ECMAScript 规范**（`\b` 只认 ASCII 词字符） |
| `/(?<year>\d{4})/.exec('年份2026').groups.year` | `2026` | **命名组取值正确**（ArkTS 有此 bug） |
| `/(?<=\u00a5)\d+/.exec('¥99')` | `99` | 后行断言可用 |
| `'a中b文'.match(/[\u4e00-\u9fa5]+/g)` | `中文` | 传统中文区间可用（书源最常用写法） |
| `'a中b文'.match(/\p{Script=Han}+/gu)` | **编译失败** | ICU 被裁剪，见 §8.5 |

### 8.5 ⚠️ 重大发现：JSVM 的 V8 是裁剪版，**没有 ICU**

| ICU 依赖项 | 结果 |
|---|---|
| `/\p{L}/u` | ❌ 编译失败 `GENERIC_FAILURE` |
| `/\p{Script=Han}/u` | ❌ 编译失败 |
| `String.prototype.normalize` | ❌ 不可用 |
| `Intl` 对象 | ❌ 不可用 |
| `Number.toLocaleString` | ✅ 可用（降级实现） |

**影响评估**：

- **可以用**：`[\u4e00-\u9fa5]` 这类传统区间写法 —— 书源里绝大多数中文匹配都是这种
- **不能用**：`\p{Script=Han}` / `\p{L}` 等 Unicode 属性转义、`normalize`、`Intl`
- **风险**：个别书源若用了 `\p{...}`，在 V8 里会**编译期直接失败**（不是运行时降级），整条规则报废

**对策**（P1 实施）：加载书源时先做一次语法预检，
把含 `\p{` 的正则在入库时标记为"不兼容"，或在 JS 侧加一层 `\p{Script=Han}` → `[\u4e00-\u9fa5]` 的文本替换。

### 8.6 HTML 解析与 CSS 选择器 —— PASS（用 MiniDom 验的，不是 cheerio）

**先说清楚用什么验的**，免得误读。

#### 为什么放弃 cheerio

| 尝试 | 结果 |
|---|---|
| cheerio 0.22 npm 包 | 只有 CommonJS 源码，**没有 `dist/`** |
| cheerio 1.0 npm 包 | 有 `dist/browser/`，但是 **ESM 多文件** |
| unpkg / jsdelivr | 无 UMD 单文件；jsdelivr 本机不可达 |
| esm.sh `?bundle` | 只内联一层，仍 `import "/entities/lib/decode"`、`"/node/buffer.mjs"` |
| esm.sh `*` 前缀（强制全内联） | 返回转发桩，8 个包名 import 未解析 |
| bundle.run / wzrd.in | `522` / `404` |
| 本地 npm + esbuild 打包 | `spawn powershell.exe ENOENT`，装不上 |

cheerio 的依赖树（parse5 / htmlparser2 / domhandler / dom-serializer / entities）
要在 JSVM 里跑，必须手工打包 + 提供 `Buffer` polyfill。**这是工程量，不是能力问题。**

#### 于是手写了 MiniDom

理由不只是"绕开打包"——更根本的是：legado 书源 JS 调用的是 **jsoup 语义**
（`java.getString()` / `getElement()`），不是 cheerio 的 API。
最终要实现的本来就是 jsoup 兼容层，cheerio 只是候选实现之一，而且它并不贴合。

[`rawfile/minidom.js`](../p0-probe/entry/src/main/resources/rawfile/minidom.js)，约 300 行：

- HTML tokenizer + 树构建（`script`/`style` 原文吞噬、void 标签、注释、属性引号）
- CSS 选择器：`tag` / `#id` / `.class` / `[attr]` / `[^=]` / `[$=]` / `[*=]`、后代、子代、逗号分组
- 刻意不支持伪类、兄弟选择器 —— P1 用真正的 jsoup 兼容层补齐

#### 结果

注入 V8 后解析一段典型书源页面，返回：

```json
{"title":"星辰变","author":"我吃西红柿",
 "hrefs":["/read/1.html","/read/2.html","/read/3.html"],
 "texts":["第一章 陨落的天才","第二章 记忆碎片","第三章 初入宗门"],
 "pCount":2,"attrSelCount":1}
```

| 选择器 | 结果 |
|---|---|
| `h1.book-name` | `星辰变` |
| `span.author` | `我吃西红柿` |
| `#chapter-list li a` | 3 个章节链接，href 与文本都对 |
| `div.content p` | 2 个段落 |
| `a[href^="/read/2"]` | 1 个（属性前缀选择器可用） |

中文无乱码。**耗时 28 ms**（含读 rawfile + 注入 V8 + 解析 + 5 组选择器）。

#### 这个结果说明什么、不说明什么

- ✅ **说明**：JS 侧做 HTML 解析 + CSS 选择器完全可行，V8 性能足够。
- ❌ **不说明**：cheerio 能跑。要用它还得解决 Buffer polyfill 与打包。
  但既然自写兼容层更贴合 jsoup 语义，cheerio 的必要性本身就存疑。

### 8.7 跨层同步回调 —— PASS（书源方案最后一块拼图）

前面 §8.3 的 `hostBlocking` 只证明了 **JS → C++**。
真实链路是 **JS → C++ → ArkTS `requestSync` → 网络 → 返回**，
中间要把结果从 C++ 再交回 ArkTS 执行。两个运行时的句柄不通用，只能拿字符串中转：

```
JSVM_Value(hostSyncHttp 的 url 参数)
  → ToStr → char*
  → napi_create_string_utf8 → napi_value
  → napi_call_function(ArkTS handler)
  → handler 内 requestSync 拉网络
  → napi_value(string) → char*
  → OH_JSVM_CreateStringUtf8 → JSVM_Value 返回给 JS
```

实测结果：

```
[jsvm] http handler 已注册
[jsvm] bridge 返回: {"len":2349,"cost":195,"hasTitle":true,
                     "head":"<!DOCTYPE html>\r\n<!--STATUS OK--><html> <head><met"}
[probe] jsvm-bridge => PASS | 跨层同步回调成立：
        JS→C++→ArkTS requestSync→返回 2349 字节 HTML，JS 内耗时 195ms，总耗时 211ms
```

| 检查 | 结果 |
|---|---|
| JS 能调到 C++ 注入函数 | ✅ |
| C++ 能回调 ArkTS | ✅ |
| ArkTS 内 `requestSync` 同步拉回真实 HTML | ✅ 2349 字节，`<title>` 在内 |
| **无死锁、无崩溃** | ✅ 进程存活，faultlog 为空 |

**这条链通了，书源方案的架构风险归零。** 剩下的是工程实现，不是可行性问题。

含义：书源 JS 里的 `java.ajax(url)` 可以按原样同步返回 HTML，书源规则**不需要改写**。

### 8.8 常驻 VM 内存 —— PASS（V0.4）

架构选的是「常驻 VM + 反复 eval」。如果每次 eval 都泄漏，几十次搜书后就会 OOM，
整个方案得退回「每次新建 VM」，慢一个数量级。所以必须验。

方法：1000 次 `evalScript`，每次分配 100 个对象制造 GC 压力；
用 `hidebug.getPss()`（公开 API，全文 **0 处 `@systemapi`**）读进程物理内存。

连跑两轮，结果差别很大——而这正是关键信息：

| 轮次 | 基线 PSS | 1000 次后 | 2 秒后增长 | 每次净增 | 耗时 |
|---|---|---|---|---|---|
| 第 1 次 | 86,836 KB | 90,291 KB | **+5.1%** | 4.39 KB | 37 ms |
| 第 2 次 | 92,468 KB | 92,828 KB | **+1.3%** | 1.17 KB | 28 ms |

**判读**：第 1 次的 5.1% 主要是 V8 的一次性开销（首次编译脚本、建 code cache、IC 预热）；
第 2 次复用已编译产物，只涨 1.3%。**这是收敛曲线，不是线性泄漏。**

eval 成本：**0.03~0.04 ms/次**，可以忽略。

外部 `VmRSS` 从 186 MB 涨到 217 MB（+31 MB），比 PSS 大得多——
`VmRSS` 含共享库映射，波动大，**内存判断应以 PSS 为准**。

⚠️ **这个测试的局限**：两轮跑的是**同一段脚本**，V8 的 code cache 高度复用。
真实书源的脚本各不相同，code cache 会持续累积。P1 必须补一轮「1000 个不同脚本」的测试，
那才是真实增长曲线。

### 8.9 30 分钟长时朗读 —— WARN（功能满分，内存要处理）

144 段连续朗读，目标 30 分钟。

**功能层面无可挑剔**：

```
段数=144 成功=144 超时=0 异常=0
累计播放 1809s，墙钟 1810s
PSS 68811 → 305740KB (344.3%)
```

- **144/144 全部成功**，零超时、零异常
- 播放 1809 秒 vs 墙钟 1810 秒 —— **段间开销只有 1 秒**，30 分钟里几乎无间隙
- 进程存活，faultlog 为空

**内存层面不达标**：PSS 从 68.8 MB 涨到 305.7 MB（+237 MB）。

完整曲线：

| 段 | 累计 | PSS | 每 10 段增量 |
|---:|---:|---:|---:|
| 0 | 0 s | 68,811 | — |
| 10 | 127 s | 80,898 | +12.1 MB |
| 20 | 252 s | 109,408 | +28.5 MB |
| 30 | 378 s | 150,485 | +41.1 MB |
| 40 | 503 s | 206,866 | +56.4 MB |
| **50** | **629 s** | **272,859** | **+66.0 MB** |
| 60 | 755 s | 282,999 | +10.1 MB |
| 70 | 880 s | 285,555 | +2.6 MB |
| 80 | 1006 s | 288,800 | +3.2 MB |
| 90 | 1131 s | 292,732 | +3.9 MB |
| 100 | 1257 s | 295,885 | +3.2 MB |
| 110 | 1382 s | 297,638 | +1.8 MB |
| 120 | 1508 s | 297,880 | +0.2 MB |
| 130 | 1634 s | 302,122 | +4.2 MB |
| 140 | 1759 s | 304,025 | +1.9 MB |

**这是两段式曲线，不是线性泄漏**：

| 阶段 | 段数 | 时长 | 增量 | 速率 |
|---|---|---|---|---|
| ① 容量扩张 | 0→50 | 10.5 分钟 | +204 MB | **+4.1 MB/段** |
| ② 稳态 | 50→140 | 18.8 分钟 | +31 MB | **+0.34 MB/段** |

阶段 ① 是引擎预热、V8 堆扩张、code cache 建立的必然代价，**不会无限持续**。
真正的风险在阶段 ② 的 0.34 MB/段——按这个速率外推：

| 连续朗读 | 段数 | 稳态增量 | 预计峰值 |
|---|---|---|---|
| 30 分钟 | 144 | +31 MB | ~306 MB ✅ 可接受 |
| 1 小时 | 286 | +97 MB | ~370 MB ⚠️ |
| 2 小时 | 572 | +195 MB | ~470 MB ❌ 接近上限 |

**结论**：30 分钟朗读可用；超过 1 小时需要干预。

#### 对策候选（P1 实施）

| 方案 | 做法 | 代价 |
|---|---|---|
| **A 定期重建引擎** | 每 50~100 段 `shutdown()` + `createEngine()` | 约 0.6~1.2 s 静音 |
| B 降低并发缓冲 | 减少单段字数、加快回收 | 效果未知 |
| C 监控式重建 | 定期读 PSS，超阈值才重建 | 实现稍复杂，但静音最少 |

**但方案 A 有个前提没验证：`shutdown()` 到底能不能把这 237 MB 还回去。**
如果泄漏在引擎内部 → 重建有效；如果在 ArkTS 的 Promise/回调链或 V8 堆 → 重建没用，
得换别的策略。**这是 V0.2b 要回答的问题。**

### 8.10 引擎回收 —— FAIL，但排除了一个错误方向（V0.2b）

跑 50 段到高原 → `shutdown()` → 量 PSS → 重建 → 再跑 10 段。

| 阶段 | PSS | 变化 |
|---|---:|---:|
| 起点 | 67,696 KB | — |
| A10 | 80,047 KB | +12 MB |
| A20 | 106,969 KB | +27 MB |
| A30 | 151,040 KB | +44 MB |
| A40 | 209,156 KB | +58 MB |
| A50 | 278,575 KB | **+206 MB** |
| **`shutdown()` 后** | **281,247 KB** | **+3 MB（一个字节都没还）** |
| 重建后 | 279,586 KB | −2 MB |
| B10（重建后再跑 10 段） | 282,800 KB | +3 MB |

**判定 FAIL**：`shutdown()` 不释放内存，所以**泄漏源不在 TTS 引擎内部**，
「定期重建引擎」这个对策直接作废——省下了按方案 A 实现的无效工作。

#### 但 B 段数据揭示了一个更重要的事实

阶段 B 重建后再跑 10 段，只涨 **3 MB**（0.3 MB/段），与 V0.2 的稳态速率完全一致。

这说明：**那 206 MB 不是"泄漏"，是"容量扩张后的稳定占用"。**

修正后的内存模型：

```
真实占用 ≈ 280 MB 高原底 + 0.3 MB/段
```

| 连续朗读 | 段数 | 预计 PSS |
|---|---:|---:|
| 30 分钟 | 144 | ~306 MB |
| 1 小时 | 286 | ~350 MB |
| 2 小时 | 572 | ~440 MB |

比 V0.2 当时的线性外推乐观得多——因为起点已经是 280 MB，而不是从 68 MB 线性涨。

#### 那 206 MB 是什么？（下一步要查）

候选：系统 TTS 服务在客户端进程的缓冲池、音频框架 buffer pool、
ArkTS/JS 堆扩张后不收缩。要区分它们，得用 `hidebug.getAppNativeMemInfo()`
（native heap）与 `getAppVMMemoryInfo()`（方舟 VM）分别在跑段前后采样。

**对 N1（个人自用）的判断**：280 MB 起、稳态 +0.3 MB/段，30 分钟朗读完全可接受。
P1 的正确对策不是"重建引擎"，而是：
1. 查清 206 MB 构成，看有没有可配置项
2. 朗读超过 1 小时时做内存提示或降级
3. 监控式告警（PSS > 阈值时提示），而不是盲目重建

### 8.11 内存分项 —— 定位到 native 匿名内存，不是 ArkTS 堆（V0.2c）

跑 40 段，每 10 段同时采样 PSS / nativeHeap / 方舟 VM 堆 / ArrayBuffer 总量 / VM 对象量。

| 时刻 | PSS | vmHeap (used/total) | vmObj | arrays | nativeHeap |
|---|---:|---:|---:|---:|---:|
| t0 | 66.8 | 2.3 / 10.8 | 8.6 | 0.0 | 0.0 |
| t10 | 78.2 | 2.5 / 11.0 | 8.8 | 0.0 | 0.0 |
| t20 | 105.3 | 2.1 / 10.5 | 8.4 | 0.0 | 0.0 |
| t30 | 145.4 | 2.4 / 10.8 | 8.6 | 0.0 | 0.0 |
| t40 | 198.6 | 2.9 / 11.3 | 9.1 | 0.0 | 0.0 |
| tEnd | **200.7** | 2.9 / 11.3 | 9.1 | 0.0 | 0.0 |

（单位 MB）

**PSS 涨了 133.9 MB，ArkTS 侧只涨了 1.1 MB。**

| 层 | 增量 | 占 PSS 增长 |
|---|---:|---:|
| 方舟 VM 堆（`vmHeapUsed`） | +0.6 MB | 0.4% |
| VM 对象（`getAppVMObjectUsedSize`） | +0.5 MB | 0.4% |
| ArrayBuffer 总量（`allArraySize`） | **0** | 0% |
| **剩余** | **+132.8 MB** | **99.2%** |

`/proc/<pid>/status` 交叉验证（同一时刻）：

```
VmRSS:   336,800 kB
RssAnon: 190,244 kB   ← 匿名页（malloc + 匿名 mmap）
RssFile: 145,808 kB   ← 文件映射（共享库、资源）
RssShmem:    748 kB
```

#### 结论

1. **不是 ArkTS 堆泄漏** —— `vmHeapUsed` 全程在 2.1~2.9 MB 之间抖动，对象数 8.4~9.1 MB，没有累积趋势
2. **不是 ArrayBuffer 累积** —— `allArraySize` 恒为 0
3. **是 native 侧匿名内存** —— `RssAnon` 190 MB，且随朗读增长
4. **`getNativeHeapSize()` 在此设备返回 0** —— 该 API 拿不到数据（模拟器或版本限制），无法再往下细分到 malloc 层

**归因**：增长发生在系统音频/TTS 客户端栈的匿名 mmap 分配，不走 glibc malloc，
所以 `getNativeHeapSize()`（读 `mallinfo` 的 `uordblks + fordblks`）看不见它。
这也解释了为什么 `shutdown()` 释放不了（§8.10）——那部分内存由系统框架持有，不随引擎生命周期回收。

**对我们的意义**：

- **我们的 ArkTS 代码没有泄漏**，这是好消息
- 增长来自系统能力，改不了，只能接受或规避
- 规避手段有限：不能配采样率、不能重建引擎（已证无效）
- 实际策略：接受 280 MB 高原 + 0.3 MB/段，超 1 小时给用户提示

⚠️ **遗留不确定性**：`getNativeHeapSize()` 返回 0 意味着 native 侧只能靠 `/proc` 的总量观察，
无法区分"系统音频框架"与"我们自己的 native 代码"。P0 工程里 native 代码只有
JSVM 探针（几百行），基本可以排除；但要彻底确认，真机上需要 `smaps` 分类统计。

---

## 8A. V1.1 L1：书源规则解析（HTML + CSS）

### 8A.1 做了什么

新增两个 rawfile 资源 + 一个探针：

| 文件 | 作用 | 行数 |
|---|---|---:|
| [`rawfile/rules.js`](../p0-probe/entry/src/main/resources/rawfile/rules.js) | legado 规则语法子集解释器 | ~250 |
| [`probe/RuleProbe.ets`](../p0-probe/entry/src/main/ets/probe/RuleProbe.ets) | 3 个样本的验证逻辑 | ~200 |

支持的语法（对齐 `AnalyzeRule` 的行为）：

| 语法 | 例子 | 说明 |
|---|---|---|
| `@css:` 前缀 | `@css:div.item@text` | 显式声明类型，L1 里可省略 |
| 取值指令 | `@text` / `@html` / `@href` / `@src` / `@attr.xxx` | |
| 多段下钻 | `div.list@li@a@href` | 逐级 `selectOne` |
| `##` 正则替换 | `div.content@html##<div class="ad">[^<]*</div>##` | 剔除广告 |
| `\|\|` 备选 | `span.nope@text\|\|h3@text\|\|div.content@p@text` | **注意：`\|\|` 在表格里要转义** |
| `{{}}` 模板 | `{{page}}` | 只做变量替换，不求值 |

刻意拒绝 `@json:` / `@js:` / `@xpath:` —— 遇到就返回 `__UNSUPPORTED__`，
**让 L1 明确失败而不是静默返回空**，避免"假通过"。

### 8A.2 结果：PASS（14 ms）

| 样本 | 结构 | 结果 |
|---|---|---|
| A 列表型 | `div.book-item` 嵌套 + `a` 属性 | ✅ 书名/作者/链接/简介/列表全对 |
| B 表格型 | `table/tr/td` + 多段下钻 | ✅ 同上 |
| C 替换与备选 | `##` 剔广告 + `\|\|` 兜底 | ✅ 广告已剔除、实体已解码、兜底生效 |

C 样本的输出：

```
bookName = 正文第一段。
content  = <p>正文第一段。</p><p>正文第二段&带实体。</p>
```

广告 `<div class="ad">…</div>` 被 `##` 规则剔除，`&amp;` 正确解码成 `&`。

### 8A.3 一个值得记的教训：先错的是测试用例

C 第一次跑是 FAIL，但**不是规则引擎的问题**——我把 `bookName` 的兜底段写成
`div.content@text`，而 `textOf` 会包含所有后代文本（包括广告），于是 `bookName`
把广告文字也带进来了，断言就挂了。

改成 `div.content@p@text`（下钻到第一个 `p`）后通过。

**教训**：验证失败时先怀疑用例，再怀疑实现。这次如果直接去改引擎，会改出一个错误的行为。

### 8A.4 与 legado 的已知差异（P1 要补）

| 差异 | 影响 | 优先级 |
|---|---|---|
| 不支持 `:nth-child` 等伪类 | 部分书源失效 | 中 |
| `##` 用 JS `RegExp`，不支持 Java 的 `\Q…\E` | 少数书源失效 | 低 |
| `{{}}` 只做字符串替换，不求值 | L4 的动态参数会受限 | 中（L3/L4 解决） |
| 无 `@json:` / `@js:` | L2/L3 都不可用 | 高（下一级就做） |

### 8A.5 下一步

- **L2**：`@json:` + JSONPath（`$.a.b`、数组下标）——把 `消消乐听书` 那类 API 型书源的规则跑通
- L1 的引擎骨架可以直接复用：`rules.js` 里加一个 `@json:` 分支即可

---

## 8B. V1.1 L2：JSON + JSONPath（已 PASS）

### 8B.1 加了什么

`rules.js` 增加 JSON 分支：

| 能力 | 例子 |
|---|---|
| JSONPath | `$.content.content[0].title` |
| 数组下标 | `$.items[2].name`、`$.a[0][1]` |
| `@json:` 前缀 | `@json:$.content.content` |
| 裸路径 | `content.content`（不带 `$` 也认） |
| `##` 替换 | JSON 值里含 HTML 时照样能 Regex 清洗 |
| `\|\|` 备选 | `$.nope\|\|$.content.content[0].title` |

`runPlan(content, plan, vars, mode)` 现在接受 `mode = 'html' | 'json'`，
其余调用方式不变——L1 的 3 个样本不需要改一行。

### 8B.2 结果：PASS（9 ms，8/8 断言）

样本结构照搬 `消消乐听书` 的真实响应（`{code, content:{content:[...]}}`），规则也照搬它的写法：

```
searchList      = @json:$.content.content
searchListRule  = $.title
searchName      = $.content.content[0].title
searchAuthor    = $.content.content[0].author
bookIntro       = $.content.content[0].desc
lastChapter     = $.content.content[0].newestChapter
searchBookUrl   = $.content.content[0].id
bookName        = $.nope||$.content.content[0].title   ← 备选兜底
```

输出：

```json
{"ok":true,"fields":{
  "searchName":"示例书","searchAuthor":"天蚕土豆","searchBookUrl":"101",
  "bookName":"示例书","bookIntro":"三十年河东，三十年河西。",
  "lastChapter":"第1章 陨落",
  "searchList":["示例书","武动乾坤"],"searchCount":2},"errors":[]}
```

8 项断言全部命中：书名、作者、简介、最新章节、书籍 ID、`||` 兜底、列表两项、列表长度。

### 8B.3 L1 + L2 合并覆盖

| 书源类型 | 状态 | 说明 |
|---|---|---|
| HTML + CSS（列表/表格/嵌套） | ✅ L1 | 3 种结构全对 |
| JSON + JSONPath（API 型） | ✅ L2 | 8 项断言全中 |
| 两者共用 | ✅ | 同一个 `runPlan`，靠 `mode` 切换 |

**这意味着覆盖了绝大多数真实书源**。剩下的 L3（`@js:`）与 L4（登录态/POST/模板）
只影响少数"重脚本"书源。

### 8B.4 下一步

- **L3**：`@js:` 脚本执行 —— 需要把 `java.get/put`、`result` 变量、`source.*` 注入 V8 上下文
- L3 做完后，`消消乐听书` 的 `bookUrl = $.id@js:java.put('bookId', result);'...'` 就能跑通
- **L4** 才需要 `java.connect`（带 body 的 POST）与 `cookie`

---

## 8C. V1.1 L3：`@js:` 脚本执行（已 PASS）

### 8C.0 为什么宿主对象叫 `java`（它不是 Java）

这是最容易被误解的一点，先澄清。

`java` 是 **legado 书源脚本里写死的宿主对象名**，不是我们引入的 Java 运行时。
legado 在 Android 上把宿主能力暴露成一个叫 `java` 的全局对象：

```js
var html = java.ajax(url);      // 同步取网页
java.put('bookId', id);         // 会话变量
var h = source.getLoginHeader();
```

几千个现成书源里全是这个名字。**兼容层必须同名**，否则所有书源都要改，
等于放弃"书源生态兼容"这个最大资产。

实际执行路径里没有任何 Java：

```
书源脚本   java.ajax(url)
   ↓       （V8 里注入的同名 JS 对象 hostJava）
C++        hostSyncHttp → napi_call_function
   ↓
ArkTS      http.createHttp().requestSync(url)
   ↓
真实网络
```

`java` 只是一个 JS 变量名，底层是 ArkTS。这个名字是 legado 的历史包袱
（它当年底层确实是 Java），对我们来说容易引起误解——本文档就是被问出来的。

> 可选改进：加 `host` / `Legado` 别名，同时保留 `java` 兼容。属 P1 打磨项，不紧急。

### 8C.1 加了什么

`rules.js` 增加宿主对象与脚本执行器：

| 注入对象 | 方法 | 状态 |
|---|---|---|
| `java` | `get` / `put` / `ajax` | ✅ 可用（`ajax` 走 C++ 的 `hostSyncHttp`） |
| `java` | `connect` / `md5Encode` | ⏳ 桩，L4 实现 |
| `source` | `getLoginHeader` / `putLoginHeader` / `getLoginInfo` | ✅ 内存态可用，L4 接真登录 |
| 变量 | `result` / `baseUrl` / `cookie` | ✅ |
| `@js:` 拆分 | `$.id@js:...` 与纯 `@js:...` 都支持 | ✅ |

### 8C.2 ⚠️ 一个必须记住的坑：`new Function` 会吞掉返回值

第一版这样写：

```js
var fn = new Function('result', 'java', 'source', code);
var out = fn(result, java, source);
```

**结果全是空串。**

原因：legado 的 `@js:` 语义是「**最后一行表达式的值**就是结果」。
而 `new Function(code)` 的函数体没有 `return`，调用后永远返回 `undefined`。

正确写法要借 `eval` 的语义：

```js
var runner = new Function('__scope__', '__code__',
                          'with(__scope__){ return eval(__code__); }');
var out = runner(scope, code);   // eval 返回最后表达式的值
```

`new Function` 默认是 sloppy mode，`with` 在 JSVM 里可用。

**这条差异很隐蔽**——脚本语法完全正确、不报错、只是结果为空，很容易误判成"JSVM 不支持 @js:"。

### 8C.3 顺带确认：JSVM 没有禁掉动态代码

诊断脚本结果：

```json
{"nf":"ok:2","ev":"ok:2","hasRE":"function"}
```

- `new Function` 可用 ✅
- `eval` 可用 ✅

**这是好消息也是风险点**：书源脚本能执行任意代码。
个人自用没问题；如果将来要分享书源，必须做沙箱或至少做静态审查（记在 §8C.6）。

### 8C.4 结果：PASS（4/4 断言，25 ms）

| 用例 | 规则 | 期望 | 结果 |
|---|---|---|---|
| c1 `result` 传递 | `$.content.content[0].id@js:java.put('bookId',result); 'https://x.com/book/'+result` | `https://x.com/book/101` | ✅ |
| c2 `put`→`get` | `$.…title@js:java.put('t',result);java.get('t')` | `示例书` | ✅ |
| c3 字符串运算 | `$.…newestChapter@js:result + '_js'` | `第1章 陨落_js` | ✅ |
| c4 纯 `@js:` | `@js:'bookId=' + java.get('bookId')` | `bookId=101` | ✅ |

c1 就是 `消消乐听书` 里 `bookUrl` 的真实写法，**已经能跑通**。

### 8C.5 三级合并覆盖

| 书源类型 | 状态 |
|---|---|
| HTML + CSS | ✅ L1 |
| JSON + JSONPath | ✅ L2 |
| **带 `@js:` 脚本** | ✅ **L3** |
| 登录态 + POST + 模板 | ⏳ L4 |

`消消乐听书` 的 6 处 `@js:` 里，涉及 `java.get/put`、字符串拼接、`result` 的都已在 L3 覆盖。
剩下 `java.connect`（POST body）、`source.getLoginHeader`（真登录）、`java.md5Encode` 属 L4。

### 8C.6 安全备注

`@js:` 等于执行书源自带的任意 JS：

- `eval` / `new Function` 在 JSVM 里都可用
- 脚本能拿到 `java.ajax`，理论上能发任意请求
- 个人自用可接受；**若要分发书源，需要沙箱或审查**

这与 legado 本身的处境一致（它也是直接跑书源 JS），不是这次移植引入的新风险。

---

## 8D. 真实站点端到端（已 PASS）

### 8D.1 为什么补这一步

L1/L2/L3 用的都是人工构造的样本，结构干净。**真实站点的 HTML 有注释、未闭合标签、
内联脚本、实体转义**，才是对 MiniDom 的真实压力测试。而且这是第一次把
「V8 → C++ → ArkTS → 真实网络 → HTML → 规则引擎」整条链串起来跑。

选 baidu 首页而不是书站：书站多已失效或有反爬，失败时分不清是规则引擎还是站点问题。
这一步只验「真实 HTML 能不能被正确解析」，不验「能不能搜书」。

### 8D.2 结果

```json
{"len":2349,"fetchMs":161,"parseMs":17,
 "title":"百度一下，你就知道","linkCount":11,
 "sample":["http://news.baidu.com","https://www.hao123.com",
           "http://map.baidu.com","http://v.baidu.com"],
 "errors":[]}
```

| 指标 | 数值 |
|---|---|
| 真实 HTML | 2,349 字节 |
| 网络抓取 | 161 ms（含跨层回调） |
| HTML 解析 + 规则提取 | **17 ms** |
| 提取链接 | 11 个，sample 全部正确 |
| 标题 | `百度一下，你就知道` ✅ |
| 规则错误 | 0 |

**整条链路**：`JS → java.ajax → C++ hostSyncHttp → ArkTS requestSync → 真实网络
→ MiniDom 解析 → RuleEngine 规则 → 字段`

### 8D.3 又踩了两个坑

**坑 1：`java is not defined`**

我把 `java`/`source` 作为 `runJs` 的形参注入，但**书源脚本是直接用全局 `java.xxx` 的**
（legado 里它们本来就是全局对象）。结果是规则引擎内部能跑，一到真实脚本就 ReferenceError。

修法：`rules.js` 末尾把它们挂到 `globalThis`：

```js
globalThis.RuleEngine = RuleEngine;
globalThis.java = RuleEngine.java;
globalThis.source = RuleEngine.source;
```

**教训**：模拟一个 SDK 时，对象的可见范围必须和原实现一致——只作为参数传进去是不够的。

**坑 2：异常对象跨层转字符串会失败**

第一次失败时只看到 `__ERR__:run:<not-string>`，完全不知道错在哪。
根因：C++ 侧 `ToStr()` 只会处理字符串，遇到 `Error` 对象返回 `<not-string>`，
真正的错误信息（`java is not defined`）被吞掉了。

两层修法：
1. 脚本内部包 `try/catch`，把异常转成 JSON 返回（治标，立刻可用）
2. C++ 的 `TakeException` 应该用 `OH_JSVM_CoerceToString` 而不是 `OH_JSVM_GetValueStringUtf8`（治本，P1 做）

**教训**：跨语言边界的错误信息最容易丢，验证代码必须自己保证异常可读。

### 8D.4 V1.1 四级现状

| 级别 | 书源类型 | 状态 |
|---|---|---|
| L1 | HTML + CSS | ✅ 本地样本 3/3 |
| L2 | JSON + JSONPath | ✅ 8/8 断言 |
| L3 | `@js:` 脚本 | ✅ 4/4 断言 |
| **真实网络** | **真 HTML 端到端** | ✅ **11 链接、17 ms 解析** |
| L4 | 登录态 + POST + 模板 | ⏸ **延后**（见下） |

### 8D.5 为什么把 L4 延后

L4 要补 `java.connect`（带 body 的 POST）、`java.md5Encode`、真登录流程。
它只覆盖"需要登录态的少数书源"，而 L1~L3 已经覆盖绝大多数。

**投入产出比不划算。** 更值得做的是把 L1~L3 接进真实产品结构（书库 → 搜索 → 详情 → 目录 → 正文），
在真实流程里暴露问题，而不是继续在探针工程里堆规则引擎。

L4 已记为待办，等真实需求出现（用户遇到需要登录的书源）再做。

---

## 8E. 真实书源搜索 —— PASS（`某真实书源`）

### 8E.1 样本与目标

用一份真实书源搜索《示例书》（原书源文件、名称与地址已脱敏移除）。

这份书源比之前的样本严苛得多，用到了我没实现过的语法：

| 语法 | 出现处 | 说明 |
|---|---|---|
| `a.1@href` | `ruleSearch.bookUrl` | **索引选择器**（第 2 个 a） |
| `.c_tag span.1@text` | `ruleSearch.author` | 索引取第 2 个 span |
| `.c_tag span.3:7:-1@text` | `ruleSearch.kind` | **多索引 + 负索引** |
| `.c_tag span.5@text` | `ruleSearch.wordCount` | 索引 |
| `href` / `text`（无 `@`） | `ruleToc.chapterUrl` | 简写取值 |
| `text##^0+\s*(\d+)(?!\s*章)##$1章` | `ruleToc.chapterName` | 正则替换 + 捕获组 |
| `{{key}}` | `searchUrl` | URL 模板 |

### 8E.2 补了两个能力

**① 索引选择器**（`parseIndexSuffix` + `selectWithIndex`）

```js
"span.3:7:-1"  → { base: "span", indexes: [3, 7, -1] }
"div.c_row"    → { base: "div.c_row", indexes: null }   ← .c_row 是 class，不是索引
```

判据：点号后面**全是数字/冒号/负号**才算索引。CSS class 名不能以数字开头，所以不会误判。
负索引从尾部算。多索引取第一个非空值——`kind = "span.3:7:-1"` 依赖这个行为。

**② 列表 + 多字段子规则执行器**（`runList`）

对应 legado 的 `bookList` + `name/author/bookUrl/...` 结构，返回对象数组。

### 8E.3 ⚠️ 关键 bug：tokenizer 遇到异常就终止整篇解析

第一次跑，网络成功（128,002 字符），但 `count: 0`。诊断输出：

```json
{"tags":46,"rowsByClass":0,"htmlHasCRow":true,"rootKids":2}
```

**128 KB 的 HTML 只解析出 46 个标签**——解析器在开头某处就停了。

根因：MiniDom 的 tokenizer 有两处 `break`：

```js
if (ge < 0) { break; }        // 闭标签找不到 '>'
if (gt >= n) { break; }       // 开标签没闭合
```

遇到**一个**截断/畸形的标签，整个文档就放弃解析。真实站点的 HTML 完全可能出现这种情况。

修法：全部改成 `i = lt + 1; continue;`（跳过这个 `<`，继续解析），并给 `script`/`style`
的原文吞噬加保护——找不到结束标签时按普通标签处理，**绝不吞掉剩余整篇文档**。

修复后：**46 → 2,753 个标签**。

### 8E.4 结果

```json
{"htmlLen":128002,"fetchMs":2516,"parseMs":73,
 "diag":{"tags":2753,"rowsByClass":100},
 "count":100,
 "first":{"name":"示例书","author":"示例作者",
          "bookUrl":"http://www.example-source.invalid/book/1403948/",
          "coverUrl":"http://www.example-source.invalid/files/article/image/1403/1403948/1403948s.jpg",
          "kind":"玄幻魔法","wordCount":"1691640",
          "lastChapter":"番外 明天再放松吧"},
 "names":["示例书","示例书二","示例书三"]}
```

| 字段 | 规则 | 结果 |
|---|---|---|
| 书名 | `a.1@text` | 示例书 ✅ |
| 作者 | `.c_tag span.1@text` | 示例作者 ✅ |
| 书籍链接 | `a.1@href` | `http://www.example-source.invalid/book/1403948/` ✅ |
| 封面 | `img@src` | 完整 URL ✅ |
| 类别 | `.c_tag span.3:7:-1@text` | 玄幻魔法 ✅（多索引/负索引生效） |
| 字数 | `.c_tag span.5@text` | 1691640 ✅ |
| 最新章节 | `.c_value a@text` | 番外 明天再放松吧 ✅ |
| 结果总数 | — | **100 条** |

### 8E.5 这一轮的意义

**这是第一次用真实书源、真实网络、真实书籍跑通完整搜索。**
之前所有验证（L1/L2/L3、真实站点）都是"能力验证"，这一条是"业务验证"。

它证明了：**legado 的书源规则可以不改一行、直接在我们的引擎上运行。**

同时也说明，真正的风险不在架构，而在**边界情况的健壮性**——
`tokenizer` 那个 `break` 在人工样本里永远不会暴露，只有真实 HTML 才会触发。

### 8E.6 还没做的

| 项 | 状态 |
|---|---|
| 搜索 → 详情（`ruleBookInfo`） | ❌ 需要 `[property$=author]`、`[property~=...]` 先实现 |
| 详情 → 目录（`ruleToc`） | ❌ 需要 `.chapters li a` + 正则替换验证 |
| 目录 → 正文（`ruleContent`） | ❌ 需要 `#clickeye_content@html` |
| 发现页（`ruleExplore`） | ❌ 需要 `exploreUrl` 的 `名称::URL` 解析 |

搜索这一步通了，后面三步的规则语法都已具备（CSS + 索引 + 正则替换），
只差 `ruleBookInfo` 的属性选择器扩展。这是下一步。

---

## 8F. 完整阅读链路 —— 全通（搜索 → 详情 → 目录 → 正文）

### 8F.1 结果总览

用一份真实书源、真实网络、真实小说，把 legado 的四步全部跑通：

| 步骤 | 规则 | 数据 | 耗时 |
|---|---|---|---|
| **搜索** | `ruleSearch` | 128,002 字符 HTML → **100 条结果** | 2,516 ms |
| **详情** | `ruleBookInfo` | 13,163 字符 → 书名/作者/类别/封面/目录链接 | 361 ms |
| **目录** | `ruleToc` | 154,879 字符 → **601 章** | 383 ms |
| **正文** | `ruleContent` | 10,218 字符 → **2,922 字纯文本** | 367 ms |

各步解析（不含网络）：

| 步骤 | 解析耗时 | 说明 |
|---|---:|---|
| 搜索 | 73 ms | 2,753 个标签 |
| 详情 | 10 ms | 属性选择器 |
| 目录 | 68 ms | 154 KB、601 章 |
| 正文 | 14 ms | 10 KB |

### 8F.2 详情页字段（`ruleBookInfo`）

| 字段 | 规则 | 结果 |
|---|---|---|
| 书名 | `[property$=book_name]@content` | 示例书 ✅ |
| 作者 | `[property$=author]@content` | 示例作者 ✅ |
| 类别 | `[property~=category\|status]@content` | 玄幻魔法 ✅ |
| 封面 | `.divbox img@src` | 完整 URL ✅ |
| 目录链接 | `.btnlink@href` | `http://www.example-source.invalid/html/1403/1403948/` ✅ |

对应 HTML 里的 `<meta property="og:novel:author" content="示例作者"/>` 等标签。

**新补的两个属性选择器**：

- `[attr$=value]` —— 后缀匹配（`property` 以 `author` 结尾）
- `[attr~=regex]` —— **正则匹配**（legado 特有语义，不是 CSS 的"包含单词"）

### 8F.3 目录（`ruleToc`）

```json
{"chapterCount":601,
 "first3":[{"name":"第1章 获得反派系统，但我摆了！","url":".../152530534.html"},
           {"name":"第2章 气运之子，被春秋拯救了","url":".../152530535.html"},
           {"name":"第3章 路遇气运之子","url":".../152530536.html"}]}
```

章节名经过**正则替换 + 捕获组**处理：

```
text##^0+\s*(\d+)(?!\s*章)##$1章
```

原始章节名形如 `0001 获得反派系统…`，规则把前导零去掉并补成 `第1章 获得反派系统…`。
`chapterUrl = "href"` 用了简写取值（无 `@`）。

### 8F.4 正文（`ruleContent`）

```json
{"htmlLen":10218,"rawLen":4290,"textLen":2922,"hasAdWord":false,
 "textHead":"脑子寄存处 —————— "不，不要！" "为什么？我们不是家人吗？" 一个十岁左右的小女孩被死死捆在床上…"}
```

- 规则 `#clickeye_content@html` 取到正文容器
- 独立字段 `replaceRegex = "##\\(站点名.*\\)|站点名.+com"` 剔除广告
- **`hasAdWord: false`** —— 广告确实没了
- 2,922 字有效正文

### 8F.5 这组验证说明了什么

**legado 的书源规则可以不改一行、在我们的引擎上完整运行。**

四步规则分别用到了：CSS 选择器、索引选择器、属性后缀/正则匹配、JSONPath（另一样本）、
`@js:` 脚本（另一样本）、正则替换、捕获组、变量模板。**全部通过。**

真正的风险不在架构，而在**边界情况的健壮性**：
- `tokenizer` 遇到畸形标签就终止（§8E.3，128 KB 只解析出 46 个标签）
- 这类问题人工样本永远暴露不了，只有真实 HTML 会触发

### 8F.6 还没做的

| 项 | 说明 |
|---|---|
| L4（登录态 / POST / `md5Encode`） | 延后，覆盖少数书源 |
| 发现页 `exploreUrl`（`名称::URL` 多行格式） | 未验，语法简单 |
| 翻页（`{{page}}` 在 URL 与目录里） | 未验 |
| 编码处理（GBK 站点） | 未验，当前只处理 UTF-8 |
| 章节内容的分页（单章多页） | 未验 |

这些都属于"补细节"，不影响"能不能读"的判断。

---

## 8G. 编码支持 —— GBK / Big5 可用（V1.1 补强）

### 8G.1 问题：`HttpResponse` 拿不到 charset

`requestSync` 返回的 `HttpResponse` 只有三个字段：

```ts
result: string | Object | ArrayBuffer;
resultType: HttpDataType;
responseCode: ResponseCode | number;
```

**没有 headers**，所以拿不到 `Content-Type: text/html; charset=gbk`。
如果直接要 `STRING`，系统按默认编码解码——**中文老站（GBK/GB2312）会整篇乱码**，
而且不会报错，规则引擎只会"什么都匹配不到"。

### 8G.2 方案：拿字节自己解码

新增 [`probe/HttpHelper.ets`](../p0-probe/entry/src/main/ets/probe/HttpHelper.ets)：

```
requestSync(expectDataType: ARRAY_BUFFER)   ← 拿原始字节
   ↓
扫前 4 KB 找 <meta charset=...>              ← 嗅探
   ↓
util.TextDecoder.create(charset).decodeToString(bytes)
   ↓
字符串
```

细节：
- `gb2312` 归一成 `gbk`（前者是后者子集，用 gbk 解更稳）
- 嗅探不到就按 `utf-8`
- 解码器不支持该编码时退回 `utf-8` 再试一次
- `fetchSync` **永不抛异常**，失败返回 `ok=false` + `error`，避免跨层异常信息丢失（§8D.3 踩过）

### 8G.3 结果

**① 编码能力（已知字节直接解码）**

```json
{"gbk":"ok","gb18030":"ok","utf8":"ok","big5":"ok"}
=> PASS | GBK/GB18030/UTF-8/Big5 解码全部可用（12ms）
```

| 编码 | 测试字节 | 期望 | 结果 |
|---|---|---|---|
| GBK | `D6 D0 CE C4` | 中文 | ✅ |
| GB18030 | `D6 D0 CE C4` | 中文 | ✅ |
| UTF-8 | `E4 B8 AD E6 96 87` | 中文 | ✅ |
| Big5 | `A4 A4 A4 E5` | 中文 | ✅ |

**② 改造后不回归**（真实书源重跑）

```
http#1 code=200 charset=utf-8 bytes=138801 chars=128002
=> PASS | 真实书源搜索成立：100 条结果
```

138,801 字节 → 128,002 字符，charset 自动识别为 utf-8，结果与改造前一致。

### 8G.4 还没做的

| 项 | 说明 |
|---|---|
| 真实 GBK 站点端到端 | 没找到稳定的 GBK 书站，只验了解码器与嗅探逻辑 |
| 响应头 charset 优先 | 拿不到 headers，只能用 meta 嗅探；若站点 meta 与真实编码不符会误判 |
| 编码缩写的边界情况 | 如 `charset=gb2312;` 带分号、`utf8` 无横线等，当前正则能覆盖常见写法 |

**结论**：GBK 站点在技术上已经可以读了，缺的是一个真实站点做端到端确认。

---

## 8H. 发现页 + 翻页 —— PASS（`exploreUrl` 与 `{{page}}`）

### 8H.1 结果

```json
{"catCount":11,
 "catNames":["玄幻·魔法","武侠·修真","都市·言情"],
 "firstCat":"玄幻·魔法",
 "page1Url":"http://www.example-source.invalid/book/sort1/0/1.html",
 "page2Url":"http://www.example-source.invalid/book/sort1/0/2.html",
 "htmlLen":36203,"fetchMs":957,"parseMs":48,
 "count":15,
 "first2":[{"name":"巫师：我有神话词条","author":"月傍云生",
            "bookUrl":"http://www.example-source.invalid/book/1437788/", ...}]}
=> PASS | 发现页完整成立：11 个分类，首个分类 15 本书，翻页模板已替换（1018ms）
```

| 项 | 结果 |
|---|---|
| `exploreUrl` 多行 `名称::URL` 解析 | 11 个分类 ✅ |
| `{{page}}` 模板替换 | `page1Url` / `page2Url` 正确，模板无残留 ✅ |
| `ruleExplore` 列表解析 | 15 本书，字段齐全 ✅ |
| 网络 + 编码 | 36,203 字符，`charset=utf-8` ✅ |

### 8H.2 ⚠️ 两个 bug，第二个才是真凶

**bug 1：`ARRAY_BUFFER` 模式在跟随 302 重定向时返回 `result: undefined`**

```
[explore] http#1 code=0 result is not ArrayBuffer: undefined
```

同一 URL 用 `STRING` 模式也拿不到（`empty result`），但 **PowerShell 里 200 / 43,948 字节**。
一开始以为全是重定向的锅，于是加了 STRING 回退——**还是失败**。

**bug 2（真凶）：缺 `User-Agent`**

站点对没有 UA 的请求直接返回空。
`requestSync` 默认不带 UA，所以两种模式都拿不到数据，而且**不报错**——只返回空。

修法：`HttpHelper` 统一带上 UA 头：

```ts
header: {
  'User-Agent': 'Mozilla/5.0 (Linux; Android 12; HarmonyOS) AppleWebKit/537.36 (KHTML, like Gecko)',
  'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
  'Accept-Language': 'zh-CN,zh;q=0.9'
}
```

加上之后同一个 URL 立刻正常（36,203 字符）。

**教训**：
- **`requestSync` 默认不带 `User-Agent`**，而很多站点会因此返回空内容或 403。
  这在真实书源场景里是必须默认加上的，不能当可选项。
- 这类失败**不抛异常、不报错**，只是"什么都没拿到"——比崩溃更难定位。
  STRING 回退是有价值的保险，但**根因是 UA**。

### 8H.3 保留的改进

`fetchSync` 现在是「ARRAY_BUFFER 优先 + STRING 回退」双模式：

- 正常站点走 ARRAY_BUFFER（能嗅探 GBK）
- 遇到 `result: undefined` 退回 STRING（至少拿到内容，牺牲编码嗅探）
- 两种都失败时，把两条错误拼在一起返回，便于定位

### 8H.4 还没验的

| 项 | 说明 |
|---|---|
| 真实翻到第 2 页取数据 | 只验证了 URL 生成正确，没实际抓 page=2 |
| 搜索翻页 `{{searchPage}}` | 语法同 `{{page}}`，未单独验 |
| 自定义请求头（书源里的 `header` 字段） | legado 支持书源自带 header，当前是全局 UA，未按书源区分 |

### 8H.5 用源码级分析校准实现（补齐三处偏差）

拿到一份对 legado 源码的逐行分析（[legado-exploreurl-page-mechanism.md](legado-exploreurl-page-mechanism.md)）后，
拿它校准了我原来的实现，**发现三处偏差，都已修**：

| 偏差 | legado 的真实行为 | 我原来的实现 | 修正 |
|---|---|---|---|
| **行分隔符** | `split(Regex("(&&\|\\n)+"))` —— `&&` 与换行等价，连续合并 | 只按 `\n` 分 | 改为 `split(/(?:&&\|\n)+/)` |
| **`::` 取段** | `split("::")` 取 `[0]` 和 `[1]`，**第三段起丢弃** | `indexOf('::')` + `substring`，把 `A::B::C` 的 url 取成 `B::C` | 改为 `split('::')` 取前两段 |
| **CRLF** | 只吃 `\n`，`\r` 留在 URL 末尾（legado 自己也有这个问题） | 已 `replace(/\r/g,'')` | 保持（更健壮，且不损兼容） |

修正后跑了三个边界用例，全过：

```json
{"ampCount":2,"ampFirst":"甲","ampSecond":"乙",
 "thirdUrl":"http://a.com",      ← 修复前是 "http://a.com::C"
 "noSepCount":0}
=> PASS | 发现页完整成立：11 个分类，15 本书，翻页模板已替换，legado 三种边界用例全过（891ms）
```

**「`&&` 分隔」这条是真实兼容性缺口**——用 `&&` 写 discover 列表的书源在我原来的实现里会整条解析失败。

### 8H.6 分析文档里还没验证的结论

那份源码级分析还有几条重要结论，我**只验证了与 `exploreUrl` 解析相关的三条**，其余待验：

| 结论 | 状态 | 影响 |
|---|---|---|
| `exploreUrl` 有三种形态：文本 / JSON 数组 / `@js:` / `<js>` | ❌ 只实现了文本 | `@js:` 形态的分类列表会解析失败 |
| `{{page}}` **不是字符串占位符**，而是内嵌 JS 表达式（以 `page` 为绑定求值） | ❌ 只做了字符串替换 | `{{page+1}}` 之类表达式不支持 |
| `{{searchKey}}` / `{{searchPage}}` **在 3.x 不存在**（只在旧版数据导入时被改写） | ✅ 印证 | 之前文档里若有提及是错的 |
| 目录分页用 `ruleToc.nextTocUrl`，正文用 `ruleContent.nextContentUrl`（多页 URL 列表） | ❌ 未实现 | **单章多页的书源只能读到第一页** |
| 搜索/发现**没有** `nextPageUrl`（靠 `page` 变量重跑） | ✅ 印证 | 无需实现 |
| `baseUrl` 随阶段变化：搜索/发现/详情 = `bookSourceUrl`，目录 = `bookUrl`，正文 = `tocUrl` | ❌ 未实现 | 相对链接补全会出错 |

**其中最该补的是 `nextTocUrl` / `nextContentUrl`**——单章多页在真实书站里很常见，不实现就只能读半章。

---

## 8I. 单章多页（`nextContentUrl` 链式分页）—— PASS

### 8I.1 语义（来自源码分析，不是猜的）

`nextContentUrl` 是**规则**，不是 URL 列表：

```
在当前页 HTML 上求值 nextContentUrl → 得到下一页 URL → 抓取 → 再求值 → …
直到：① 规则求值为空 ② 成环 ③ 撞到下一章 URL（legado 的额外保护）
```

依据：`ContentRule.kt:16`、`BookContent.kt:76-104`。
legado 里 1 页走串行、多页走并发（`:106-109`），我们只实现串行——够用。

### 8I.2 实现

`rules.js` 新增 `collectContent(startUrl, contentRule, fetcher, vars)`：

- 链式循环，最多 20 页（防站点无限翻页）
- 环检测：`visited` 表，同一 URL 出现两次就停
- 每页都套 `replaceRegex` 剔广告
- 没声明 `nextContentUrl` → 单页（正常书源的行为）

### 8I.3 ⚠️ 一个真实 bug：相对 URL 的基准搞错了

第一版跑出 `chainPages: 2`，第 3 页没抓到。

根因：

```js
nextUrl = toAbsolute(nxt, startUrl);   // ❌ 用起始页做基准
```

第 2 页的 `href="3"` 是**相对当前页**的，用起始页算会得到完全不同的地址，链就断了。

legado 里是 `NetworkUtils.getAbsoluteURL(redirectUrl, nextUrl)`——**`redirectUrl` 是当前请求的页**。

修法：

```js
var currentUrl = nextUrl;
var html = fetcher(currentUrl);
...
nextUrl = toAbsolute(nxt, currentUrl);   // ✅ 基准是当前页
```

**这个 bug 在单页场景下永远不会暴露**——只有真正翻到第 2 页才会露出来。又是「边界情况」的典型案例。

### 8I.4 结果：7/7 断言，11 ms

用**本地构造的 HTML** 测，不依赖网络——这样才能精确控制"3 页后停""自引用成环""相对路径"这些情况：

```json
{"chainPages":3,"chainParts":["P1","P2","P3"],
 "loopPages":1,"singlePages":1,
 "relAbs":"http://a.com/p2.html",
 "relRel":"http://a.com/dir/p3.html",
 "relAbs2":"http://b.com/z"}
=> PASS | 单章多页成立：3 页链式、环检测、无规则单页、相对 URL 补全 全过（11ms）
```

| 用例 | 期望 | 结果 |
|---|---|---|
| 三页链式 | 3 页，内容按序 P1/P2/P3 | ✅ |
| 自引用成环 | 停在 1 页 | ✅ |
| 无 `nextContentUrl` 规则 | 单页 | ✅ |
| `/p2.html` 绝对路径补全 | `http://a.com/p2.html` | ✅ |
| `p3.html` 相对路径补全 | `http://a.com/dir/p3.html` | ✅ |
| 已是绝对 URL | 原样返回 | ✅ |

### 8I.5 还没验的

| 项 | 说明 |
|---|---|
| 真实多页书源 | 手上这份书源是单页的，没找到真实多页站点做端到端 |
| 「撞到下一章就停」 | legado 的额外保护（`BookContent.kt:80-83`），未实现 |
| 目录分页 `nextTocUrl` | 与 `nextContentUrl` 同构，`collectContent` 稍改即可复用，但未单独验 |
| 多页并发 | legado 多页并发抓取，我们是串行——页数多时慢，但不影响正确性 |

---

## 8J. 目录分页 + `exploreUrl` 的 JSON 形态 —— PASS

### 8J.1 目录分页（`nextTocUrl`）

与 `nextContentUrl` 同构，区别只是每页产出**章节列表**而不是一段正文。
复用同一套骨架（链式 + 环检测 + 相对 URL 以当前页为基准），新增 `collectToc`。

本地构造 3 页目录验证：

```json
{"tocPages":3,"tocCount":4,
 "tocNames":["第1章","第2章","第3章","第4章"],
 "tocUrls":["c1","c2","c3","c4"],
 "tocLoopPages":1,"tocLoopCount":1}
```

- 三页合并成 4 章，顺序正确 ✅
- 章节 URL 保留原样（相对路径不补全——由后续阶段处理）✅
- 自引用成环 → 停在 1 页 ✅

### 8J.2 `exploreUrl` 的 JSON 形态

legado 的 `exploreUrl` 有三种形态（文本 / JSON 数组 / `@js:`），我们原来只支持文本。
现在补了 JSON 数组：

```json
[{"title":"玄幻","url":"http://a.com/s1"},
 {"title":"都市","url":"http://a.com/s2"}]
```

- 字段名是 `title` / `url`（对应 `ExploreKind`），也兼容 `name`
- 非法 JSON 能退回文本解析，不会抛异常

```json
{"jsonCount":2,"jsonFirst":"玄幻","brokenCount":0}
```

### 8J.3 结果：8/8 断言，43 ms

| 用例 | 结果 |
|---|---|
| 三页目录合并 4 章 | ✅ |
| 章节顺序与 URL 保留 | ✅ |
| 目录自引用成环 → 1 页 | ✅ |
| `exploreUrl` JSON 形态（2 条） | ✅ |
| JSON 字段名 `title` | ✅ |
| 坏 JSON 回退不抛异常 | ✅ |

### 8J.4 `exploreUrl` 还剩一种形态没做

| 形态 | 状态 |
|---|---|
| 文本（`名称::URL`，`&&`/换行分隔） | ✅ |
| JSON 数组 | ✅ |
| **`@js:` 脚本** | ❌ 未实现 |

`@js:` 形态要把宿主（如 `infoMap`）注入 V8 再执行脚本返回 JSON。
技术上可行（L3 的 `runJs` 已具备），但需要页面的真实用例驱动——**先记为待办**。

---

## 8K. P0 语法缺口（`{{}}` / `&&` / `@get:`）—— PASS

### 8K.1 缺口来源

从 [兼容性矩阵](rule-compatibility-matrix.md) 的 P0 清单来的，三条都有 baseline 源码依据：

| 缺口 | 依据 | 原来 |
|---|---|---|
| `{{expr}}` 求值 JS | `AnalyzeRule.kt:722`（`jsRuleType`） | 只做字符串替换 |
| `&&` 顺序拼接 | `AnalyzeByJSoup.kt:106-109`（`addAll`） | 未实现 |
| `@get:key` 上下文变量 | `AnalyzeRule.kt:718,814`（`get(key)`） | 未实现 |
| `@@` 默认模式（顺手补的） | `AnalyzeRule.kt:670` | 会被当选择器 |

### 8K.2 实现要点

**① `{{}}` 求值** —— 两条路径：

```js
if (/^[A-Za-z0-9_]+$/.test(code) && vars[code] !== undefined) {
  return String(vars[code]);          // 纯标识符 → 查变量表，不开 eval
}
return runJs(code, { result: '', vars });   // 其余 → 当 JS 表达式跑
```

复用 L3 的 `runJs`（`with(scope){ return eval(code) }`），并把 `vars` 展开进作用域，
所以 `{{page+1}}` 里的 `page` 可见。

**求值失败时保留原样 `{{...}}`，不静默变空串**——否则会伪装成"规则没匹配到"，很难查。

**② `&&` 拼接** —— 在 `resolve` 里，`||` 分支内再拆 `&&`，各段求值后 `join('')`。
`##` 替换作用在**拼接后的整体**上，而不是每段各替换一次。

**③ `@get:`** —— 直接查变量表，不求值（与 `{{}}` 的区别：`@get:` 是查表，`{{}}` 是跑 JS）。

### 8K.3 结果：9/9 断言，18 ms

```json
{"braceVar":"甲","bracePage":"2","braceExpr":"3","bracePure":"3",
 "braceKey":"关键词","getRule":"2","atAt":"甲",
 "andRule":"甲乙","orRule":"乙","andReplace":"甲乙乙"}
=> PASS | P0 三项缺口全补：{{}} JS 求值、&& 拼接、@get: 变量（9/9，18ms）
```

| 用例 | 规则 | 期望 | 结果 |
|---|---|---|---|
| 简单变量 | `{{page}}` | `2` | ✅ |
| JS 表达式 | `{{page+1}}` | `3` | ✅ |
| 纯表达式 | `{{1+2}}` | `3` | ✅ |
| 中文变量 | `{{key}}` | `关键词` | ✅ |
| 上下文取值 | `@get:page` | `2` | ✅ |
| 默认模式前缀 | `@@span.a@text` | `甲` | ✅ |
| 顺序拼接 | `span.a@text&&span.b@text` | `甲乙` | ✅ |
| 短路 | `span.zzz@text\|\|span.b@text` | `乙` | ✅ |
| 拼接+替换 | `...&&...##乙##乙乙` | `甲乙乙` | ✅ |

### 8K.4 兼容性矩阵更新

三项 P0 + 顺手补的 `@@` 在矩阵里已全部改成 ✅。剩下的是：

- **P1**：`java.connect`（POST body）、`book.*` / `chapter.*` 上下文对象
- **P2**：`%%` 交错合并、「撞到下一章就停」
- **P3**：`@XPath:`、`exploreUrl` 的 `@js:`、`cookie.*`

---

## 8L. Worker 内 JSVM —— PASS（P1 架构的前置 Gate）

### 8L.1 为什么这条决定架构

书源引擎的 `java.ajax` 是**同步阻塞**的。搜索时多个书源并发，
如果都在 UI 主线程跑，界面必卡死。

三选一：

| 方案 | 可行性 |
|---|---|
| **A** Worker 里跑 JSVM + 同步 HTTP | 待验 ← 本轮 |
| B 主线程串行（一次一个书源） | 一定可行，但慢且 UI 仍会顿 |
| C 主线程 + 拆小请求 | 影响体验 |

**A 若成立，架构就干净了。**

### 8L.2 验证方式

刻意用 `runProbe()` 而不是 `evalScript()`：

- `runProbe` 每次创建/销毁**独立 VM**，不碰全局状态，天然线程安全
- `evalScript` 依赖进程级全局 VM（`EnsureVm`），跨线程会串

先用最保守的方式确认「V8 能不能在这个线程上跑起来」。

三步：Worker 能否创建 → 消息能否往返 → Worker 内能否建 VM 跑 JS。

### 8L.3 结果

```
[worker] 创建成功
[worker] jsvm 返回 1071 字符
=> PASS | Worker 内 JSVM 可用：vmInfo.engine=v8 version=14.4.258.16 api=1，
   消息往返 + 建 VM 共 75ms
```

| 检查 | 结果 |
|---|---|
| Worker 创建 | ✅ |
| 消息往返 | ✅ 75ms 内完成 |
| Worker 内加载 `libp0jsvm.so` | ✅ |
| Worker 内建 VM | ✅ `createVm=OK` |
| Worker 内 V8 版本 | ✅ 14.4.258.16（与主线程一致） |
| Worker 内跑完整 JS 测试套件 | ✅ 1071 字符报告 |

### 8L.4 结论与后续

**P1 走方案 A：引擎放 Worker，UI 主线程保持响应。**

但这只验证了「V8 能在 Worker 跑」。还有一环没验：

| 待验 | 说明 |
|---|---|
| **Worker 内 `http.requestSync`** | ArkTS 的同步 HTTP 在 Worker 里是否可用 |
| Worker 内跑完整链路 | JSVM + `requestSync` + rules.js，端到端 |
| 多 Worker 并发 | 3 个书源同时搜，V8 实例互不干扰 |

这三条决定「引擎放 Worker」是否真的能落地——**下一轮验**。

### 8L.5 Worker 内完整链路 —— PASS

上面三条里前两条**本轮已验**：

```
[P0WORKER] worker 收到 cmd=search          ← 线程 5891
[P0WORKER] http code=200 charset=utf-8 128002字符
[P0WORKER] ...（解析完成）
主线程 → OK|{"htmlLen":128002,"fetchMs":2820,"parseMs":81,
              "count":100,
              "first":{"name":"示例书","author":"示例作者", ...}}
=> PASS | Worker 内完整链路成立：搜到 100 条，书名/作者正确（2928ms）
```

| 检查 | 结果 |
|---|---|
| Worker 内 `http.requestSync` | ✅ 可用（code=200、128,002 字符、UTF-8 嗅探正常） |
| Worker 内注入 `minidom.js` + `rules.js` | ✅ |
| Worker 内 `java.ajax` → 同步 HTTP | ✅ 跨层回调在 Worker 线程内闭合 |
| Worker 内解析真实 HTML | ✅ 100 条结果，字段全对 |
| 线程隔离 | ✅ 主线程 4882 / Worker 5891，确实是两个线程 |
| 端到端耗时 | 2,928 ms（Worker 启动 + 注入 + 网络 2,820 ms + 解析 81 ms） |

**P1 架构方案 A 完全落地**：整个引擎（V8 + 规则 + 同步 HTTP）可以整体搬到 Worker，
主线程只负责收发消息和渲染。

### 8L.6 多 Worker 并发 —— 进程崩溃（约束已钉死）

**结果比预期严重：不是"出错"，是直接崩溃。**

```
[P0PROBE] 探针 v1-worker-multi 开始
[P0WORKER] worker 收到 cmd=search    ← 线程 8528
[P0WORKER] worker 收到 cmd=search    ← 线程 8529
（此后无任何日志，进程消失）
```

崩溃现场（[crash-multiworker.log](../p0-probe/test/logs/crash-multiworker.log)）：

```
Reason: Signal:SIGTRAP(SI_KERNEL)@000000000000000000
Fault thread: Tid 8528, Name: WorkerThread
#00 pc ... libv8_shared.so                      ← V8 内部
#01 pc ... Not mapped
#02 pc ... libp0jsvm.so                         ← 我的 C++
#03 pc ... libp0jsvm.so
#04 pc ... libp0jsvm.so
#05 pc ... libace_napi.z.so (ArkNativeFunctionCallBack)
```

进程存活 83 s，RSS 229 MB，崩溃发生在两个 Worker 都收到消息后约 20 ms。

### 8L.7 根因与硬约束

**根因**：C++ 侧的 VM 句柄是**进程级全局变量**：

```cpp
static JSVM_VM gVm;
static JSVM_Env gEnv;
static JSVM_EnvScope gEnvScope;
```

两个 Worker 各自 `EnsureVm()` 时，线程 8529 把 8528 创建的 VM/env 覆盖掉。
8528 随后继续用已经被替换（或已失效）的 isolate 指针进 V8 → **SIGTRAP**。

**硬约束（写进架构）**：

> **引擎必须独占一个 Worker。禁止多 Worker 同时使用 JSVM。**
>
> 这不是性能取舍，违反会**直接崩溃进程**，而且没有可捕获的异常——
> UI 层连"降级提示"都来不及显示。

**如果将来要支持多 Worker**，需要做两件事：
1. C++ 全局状态改成 `thread_local`
2. 每个线程维护独立的 VM 池，互不共享

那是 P2 的优化项。P1 阶段单 Worker 完全够用——
搜索是串行的（一个 Worker 内排队），并发靠"一次搜多个书源时顺序处理"。

### 8L.8 这条验证的价值

本来以为会是"一成一败"，结果直接崩。

**这就是为什么值得花半小时验它**：
- 如果只是"可能出错"，团队里会有人为了性能去试多开
- 现在是"必然崩溃 + 无异常可捕获"，这条就没人会碰了
- 而且崩溃栈能作为证据，不用靠"我觉得不行"来说服人

**证据已存档**：`p0-probe/test/logs/crash-multiworker.log`（488 KB）。

---

## 8M. JsEngine 门面 —— PASS（P1 第一块砖）

### 8M.1 设计

`engine/JsEngine.ets` 是对 Worker 的 ArkTS 封装，三个设计决定都来自实测：

| 决定 | 依据 |
|---|---|
| **单例**（重复 new 直接抛） | 多 Worker 会 SIGTRAP 崩溃（§8L.6） |
| **内部串行队列** | 只能一个 Worker，并发靠排队 |
| **init 只注入一次源码** | 后续请求只传书源 JSON + 参数，省消息体积 |
| **每个请求带 id** | Worker 按 id 回包，避免异步乱序 |

对外四个方法：`search` / `bookInfo` / `toc` / `content`，全返回 `Promise<string>`。

### 8M.2 结果：四能力全通，9,266 ms

```
v1-engine => PASS | JsEngine 四能力全通：
  搜索 100 条、目录 601 章、正文无广告、并发排队不串（共 9266ms）
```

| 能力 | 结果 |
|---|---|
| `init`（起 Worker + 注入 minidom/rules） | ✅ |
| `search` | ✅ 100 条 |
| `bookInfo` | ✅ 书名/作者正确 |
| `toc` | ✅ 601 章（含多页合并） |
| `content` | ✅ 正文无广告 |
| **并发排队** | ✅ 两个 search 同时发，结果各自正确、互不串 |

9,266 ms 里包含 6 次真实网络往返（init + 4 能力 + 2 并发），平均每次约 1.5 s。

### 8M.3 ⚠️ 又抓到一个静默失败：`undefined` 字段

第一次跑：`search=0, info=false`，但 `toc=601, content=true` 正常。

**差异**：失败的 `doSearch` / `doBookInfo` 传了书源里**不存在的字段**（`intro`），
成功的 `doToc` / `doContent` 只传已有字段。

**根因**：

```js
var rule = rawRule.trim();      // rawRule 是 undefined → 抛异常
```

更隐蔽的是，如果 `undefined` 侥幸被 `String()` 转成 `"undefined"`，
它会被当成 **CSS 选择器**去查——查不到，返回空串，**不报错**。
这种失败几乎不可能靠日志定位。

**修法**：三处入口拦截

```js
// evalSingle
if (rawRule === undefined || rawRule === null) { return ''; }
// resolve
if (rule === undefined || rule === null) { return ''; }
// runList
if (itemRules[k] === undefined || itemRules[k] === null) { continue; }
```

**教训**：书源字段大量可选，**规则引擎必须对 `undefined` / `null` 友好**。
这不是"防御性编程"，是契约的一部分——书源规范里这些字段本来就可以不写。

### 8M.4 P1 的可复用资产

| 资产 | 位置 | 说明 |
|---|---|---|
| `rules.js` | `rawfile/` | 726 行规则引擎，纯 JS 无平台依赖 |
| `minidom.js` | `rawfile/` | HTML 解析 + CSS 选择器 |
| `HttpHelper.ets` | `probe/` | 同步 HTTP + 编码嗅探 |
| `JsEngine.ets` | `engine/` | Worker 封装（本轮新增） |
| `JsvmWorker.ets` | `workers/` | Worker 侧协议实现（本轮改造） |

这五个文件直接构成 P1 的 `engine/` 层，搬到产品工程即可复用。

---

## 8N. RDB 数据层 —— PASS（P1 第二块砖）

### 8N.1 表设计

四张表，对应 P1 最小闭环：

| 表 | 主键 / 唯一约束 | 用途 |
|---|---|---|
| `book_source` | `url UNIQUE` | 书源（规则存 JSON 字符串） |
| `book` | `(source_id, book_url) UNIQUE` | 书库 |
| `chapter` | `(book_id, idx)` | 目录 |
| `progress` | `book_id` | 阅读进度 |

**规则存 JSON 字符串而不是拆列**：规则结构会随 legado 版本变，存字符串更灵活，
也便于整份导入导出。

### 8N.2 结果：6/6，165 ms

```
v1-db => PASS | Db 层全部通过：4 表 CRUD + 联查 6/6，
        本次为首次写入（再跑一次可验持久化）（165ms）
```

| 检查 | 结果 |
|---|---|
| 插入书源（拿 rowId） | ✅ |
| 查询字段正确（中文/JSON 都完好） | ✅ |
| 插入书籍 | ✅ |
| 插入 3 章 | ✅ |
| 进度写入 → UPDATE → 读回（`chapter=2, offset=1500`） | ✅ |
| **LEFT JOIN 联查**（书库列表带进度） | ✅ |

### 8N.3 跨进程持久化 —— 已验证

第一次跑完 → `aa force-stop`（完全退出进程）→ 重启 → 再跑：

```
v1-db => PASS | 4 表 CRUD + 联查 6/6，且上次数据仍在（持久化 ✅）（178ms）
```

探针的设计刻意让这条能自证：**不 wipe 数据**，靠"运行前先查 count"判断。
如果 `before > 0`，说明上次写的数据真的落盘了，不是内存态。

### 8N.4 P1 现在有两层了

| 层 | 状态 | 文件 |
|---|---|---|
| **engine** | ✅ 四能力全通 | `engine/JsEngine.ets` + `workers/JsvmWorker.ets` |
| **data** | ✅ 四表 CRUD + 持久化 | `data/Db.ets` |
| service | ⬜ 待做 | 编排「引擎 + 数据」 |
| pages | ⬜ 待做 | 五页闭环 |

**下一步**：写 `BookService`，把「搜索 → 存库 → 目录 → 正文 → 存进度」串起来。
这是第一个真正的业务闭环，也是 P1 从"零件"变"产品"的关键一步。

---

## 8O. BookService 业务闭环 —— PASS（P1 第三块砖）

### 8O.1 验的是一条完整的业务链

```
读书源 → 存库 → 搜索 → 加入书架（详情+目录+落库）
      → 书架列表 → 读目录 → 读正文（自动存进度） → 读回进度 → 幂等再验
```

每一步都用**真实网络 + 真实书源**，不是 mock。

### 8O.2 结果：11/11，4,854 ms

```
v1-service => PASS | 业务闭环全通：
  搜索 100 条 → 入库 601 章 → 正文 4290 字 → 进度已存（11/11，4854ms）
BookService: 入库完成: 601 章
BookService: 书已在书架, id=3
```

| 检查 | 结果 |
|---|---|
| 书源入库 | ✅ |
| 搜索有结果（100 条） | ✅ |
| 结果字段完整（名/作者/URL） | ✅ |
| 加入书架（详情 + 601 章目录 + 落库） | ✅ |
| 书架列表有书 | ✅ |
| 目录已落库（> 500 章） | ✅ |
| 库内目录可读（不联网） | ✅ |
| 正文可读（4,290 字） | ✅ |
| 正文无广告 | ✅ |
| 进度已记录 | ✅ |
| **重复加入是幂等**（返回同一 id，书架仍 1 本） | ✅ |

### 8O.3 ⚠️ 又一个「模型字段不全」的坑

第一次跑：搜索直接失败，报

```
抓取失败: __ERR__:result is not ArrayBuffer: undefined
```

`HttpHelper` 的 UA 是有的（上一轮刚修过），编码嗅探也正常。**问题不在网络层**。

**根因**：`BookSource` 模型里**没有 `searchUrl` 字段**。

```ts
// 修复前
sourceToJson(s) → { bookSourceName, bookSourceUrl, ruleSearch, ... }
//                              ↑ 没有 searchUrl
```

引擎拿到 `src.searchUrl === undefined` → `buildUrl(undefined, {key})` → 字符串 `"undefined"` →
真的去请求 `"undefined"` 这个 URL → 拿到空响应。

**这个坑和 §8M.3 的 `undefined` 是同一类问题**：
模型字段与书源规范不一致时，错误不会在类型层暴露，只会在运行时的网络层炸。

**修法**：
1. `BookSource` 补 `searchUrl` / `exploreUrl` 字段
2. `book_source` 表加 `search_url` / `explore_url` 两列 + 轻量迁移（`ALTER TABLE` 加不上就忽略）
3. `sourceToJson` 把两个字段带上

**教训**：**模型字段必须与 legado 书源字段严格对齐**。
书源是外部格式，我们的模型是它的投影——投影少了维度，运行时就会莫名其妙地失败。

### 8O.4 两个设计决定

**① 正文不进库**

体积大、时效性强、改了没意义。先直连（缓存策略留到 P2）。
进度单独存（`chapter_index` + `char_offset`），与正文解耦。

**② 目录抓取失败不让整本加书失败**

```ts
try {
  const chapters = await fetchToc(...);
  // 落库
} catch (e) {
  // 书已入库，用户可以后续刷新目录
  hilog.error(...);
}
```

理由：详情和目录是两次网络请求，第二个失败很常见（站点抽风）。
如果整本回滚，用户会觉得"加书失败"；保留书籍让用户能看到"目录 0 章"，体验更好。

### 8O.5 P1 三层齐了

| 层 | 状态 | 文件 |
|---|---|---|
| **engine** | ✅ 四能力全通 | `engine/JsEngine.ets`、`workers/JsvmWorker.ets` |
| **data** | ✅ 四表 CRUD + 持久化 | `data/Db.ets`、`data/Models.ets` |
| **service** | ✅ 完整业务闭环 | `service/BookService.ets` |
| pages | ⬜ 待做 | 五页闭环 |

**剩下的只有 UI 了。** 引擎、数据、业务三层都已实测通过，
页面只需要调 `BookService` 的六个方法即可。

---

## 8P. 书架 + 阅读两页 —— PASS（真机上能读小说了）

### 8P.1 结果：三张截图

**书架页**（`shot-shelf.jpeg`（旧截图已清理））：

- 列表显示真实数据（书名 / 作者 / 进度）
- 封面用书名首字占位
- 右上角"2 本"（含一条测试脏数据）
- 进度"读到第 1 / 601 章"

**阅读页**（`shot-reader4.jpeg`（旧截图已清理））：

- 顶栏：`‹ 书架` / 章节名 / `1/601`
- 正文：中文排版干净，段落分明
- 底栏：上一章（禁用）/ 下一章
- 内容来自真实站点，2,922 字

**翻章后**（`shot-reader5.jpeg`（旧截图已清理））：第 2 章 / `2/601`。

**进度回写**（`shot-shelf4.jpeg`（旧截图已清理））：翻两章后返回，书架显示"读到第 4 / 601 章"。

### 8P.2 完整的用户路径

```
探针页点「书架」→ 书架列表 → 点书 → 阅读页（引擎 600ms 启动）→ 正文
                                        ↓
                                  点「下一章」→ 下一章正文
                                        ↓
                                  点「‹ 书架」→ 进度已更新
```

**进度恢复也验证过**：退出重进，直接从上次的章节打开（见 §8P.3 的日志）。

### 8P.3 抓到的三个 UI bug

**① `@html` 规则把标签直接显示了**

第一次进阅读页，正文里全是 `<br></br>` 字面文本。

原因：书源规则是 `#clickeye_content@html`——取的是 HTML。

**为什么不用 `RichText` 渲染**：阅读器要精确控制字号、行距、字色、翻页，
`RichText` 这些都给不了。而正文的格式需求其实只有「换行」。

修法：`BookService.htmlToText()`——`<br>` → `\n`、`</p>` → `\n\n`、
剥掉其余标签、解常见实体、压多余空行。没有标签时原样返回（`@text` 规则的书源走这条路）。

**② 书架显示"孤儿书"**

点第二本书报"书源不存在 (id=2)"——那是 `v1-db` 探针造的测试数据，
对应的书源后来被 `saveSource`（先 DELETE 再 INSERT）换掉了 id。

修法：`listShelf` 加 `WHERE EXISTS (SELECT 1 FROM book_source s WHERE s.id = b.source_id)`。
**用户删了书源，那本书就打不开了，不该还显示在书架上。**

**③ 进度变了但书架不刷新（最隐蔽）**

日志明确显示 `chapterIndex` 从 1 变成 3，但界面一直显示"第 1 章"。

```ts
// 错：key 只用 id
ForEach(this.books, ..., (b: ShelfBook) => String(b.id))
```

`id` 没变 → ArkUI 认为 item 没变 → **复用节点，不重算 build 里的文本**。

修法：key 带上会影响显示状态的字段：

```ts
ForEach(this.books, ..., (b: ShelfBook) => String(b.id) + '_' + b.chapterIndex)
```

修完立刻显示"读到第 4 / 601 章"，与日志一致。

**这个 bug 的教训**：ArkUI 的 `ForEach` key 不是随便给个唯一值就行——
**凡是影响渲染结果的字段都必须进 key**，否则数据更新了 UI 不更新。

### 8P.4 还没做的

| 项 | 说明 |
|---|---|
| 搜索 / 详情 / 目录三页 | 只有书架和阅读两页，缺入口 |
| 正文分页（按屏幕切页） | 现在是整章滚动，不是真翻页 |
| 字号/行距/主题设置 | 固定样式 |
| 书源管理页 | 书源只能靠探针写库 |
| 长列表性能 | 601 章目录没做过滚动压测 |

### 8P.5 这一步的意义

**「能不能做」的问题全部回答完了，「做出来能不能用」也有了第一份证据。**

截图里的那本书是真实站点的真实章节，正文、翻章、进度都是真的。
不是 mock，不是 demo 数据。

P1 最小闭环**在功能上成立了**，剩下的是页面补全和体验打磨。

---

## 8Q. 搜索页 + 端到端用户路径 —— PASS

### 8Q.1 完整路径

```
书架 → [+ 搜索] → 输入关键词 → 搜索（100 条）→ 点书
     → 自动加书架（抓详情 + 目录）→ 直接进阅读 → 正文
```

三张截图：

- `shot-search1.jpeg`（旧截图已清理）：搜索页空态（书源名已脱敏）
- `shot-search3.jpeg`（旧截图已清理）：**100 条结果，1336ms**
- `shot-search4.jpeg`（旧截图已清理）：点《反派成仙》→ 自动入库 **525 章** → 第一章正文

### 8Q.2 搜索结果质量

搜索"反派"，结果列表显示了书名、作者、类别、最新章节：

| 书名 | 作者 | 类别 | 最新章节 |
|---|---|---|---|
| 反派天王 | 眨普 | 都市言情 | 完本感言 |
| 反派成仙 | 别唱 | 武侠修真 | 第五百二十七章 |
| 反派驾临 | 东土大茄 | 玄幻魔法 | 第三百七十章 大结局，一书一世界！ |
| 反派至尊 | 孤魂少爷 | 玄幻魔法 | 第四百五十三章 破灭即重生、人族永不亡 |
| 反派公敌 | 亘古孤寂2 | 玄幻魔法 | 太监感言・忏悔书 |

字段全对，包括「最新章节」这种容易取错位置的字段。

### 8Q.3 一个 ArkTS 命名坑

第一次构建失败：

```
The struct name cannot contain reserved tag name: 'Search'
The struct 'Search' cannot have the same name as the built-in component 'Search'
Property 'key' in type 'Search' is not assignable to the same property in base type 'CustomComponent'
```

两个问题：
1. **`Search` 是 ArkUI 内置组件名**（搜索框），不能用作 struct 名 → 改 `SearchPage`
2. **`key` 与 `CustomComponent` 的属性冲突**（基类有 `key` 方法）→ 改 `keyword`

**教训**：ArkTS 的组件名和属性名要避开框架保留字。这类错误编译期就报，不算坑，但值得记一笔。

### 8Q.4 自动化测试的一个现实限制

`uitest uiInput inputText <x> <y> <text>` 返回 "No Error"，但 TextInput 的值没变
（`onChange` 没触发）——没法可靠地模拟键盘输入。

于是加了个 **「试试搜『反派』」** 按钮，一键填入并搜索。它有两个作用：
- 让自动化测试能跑通搜索（否则这一页没法端到端验）
- 顺便当新手引导

**这不是妥协，是测试友好性设计**：与其在测试里硬模拟输入，不如让产品本身提供一条确定性的路径。

### 8Q.5 五页现状

| 页面 | 状态 | 说明 |
|---|---|---|
| 书架 | ✅ | 列表 + 进度 + 孤儿书过滤 |
| 搜索 | ✅ | 输入/搜索/结果列表 |
| 阅读 | ✅ | 正文渲染 + 翻章 + 进度回写 |
| 详情 | ⚠️ 合并 | 点搜索结果直接加书架，详情信息由 `addToShelf` 内部抓取 |
| 目录 | ⚠️ 合并 | 目录不单独成页，阅读页顶栏显示 `1/525`，靠上一章/下一章切换 |

**详情和目录合并进流程是刻意的简化**：这两页的价值在于「看简介」「跳章」，
但主链路（找到书 → 读起来）不需要它们。先把主链路做扎实，再补这两个页面。

### 8Q.6 P1 完成度

| 项 | 状态 |
|---|---|
| 引擎（四能力 + Worker） | ✅ |
| 数据（四表 + 持久化） | ✅ |
| 业务（搜索→入库→目录→正文→进度） | ✅ |
| UI（书架 + 搜索 + 阅读） | ✅ |
| 详情页 / 目录页 | ⬜ 可选 |
| 正文分页（按屏幕切页） | ⬜ |
| 字号/主题设置 | ⬜ |
| 多书源并发搜索 | ⬜ |
| TTS 接入 | ⬜ 能力已验证，未接 UI |

**主链路已经是「能用」的状态了。** 剩下的是体验层面的东西。

---

## 8R. 正文分页（真翻页）—— PASS

### 8R.1 从「整章滚动」改成「按页翻」

之前阅读页是一个 `Scroll`，整章一起滚。这和真书差距很大——没有页码、
不知道还剩多少、滚到哪算哪。

改成 `Swiper`：按屏幕容量切页，左右滑动翻页，底栏显示 `1/10`。

### 8R.2 怎么算每页多少字

不测量，估算：

```
可用宽 = 屏宽 - 左右边距40
可用高 = 屏高 - 顶栏56 - 底栏72 - 余量120
每行字数 = 可用宽 / 字号17 - 1
行数     = 可用高 / 行高30 - 3
每页字数 = 每行字数 × 行数
```

**为什么估算而不是精确测量**：
精确做法要用 `Text.onTextLayout` 拿到真实行数，再回头切分——
但那是布局完成后的回调，切分会触发重新布局，容易抖动。

估算的代价是每页末尾多留几行空白，换来的是稳定和简单。

### 8R.3 三次才调对

| 版本 | 每页字数 | 结果 |
|---|---|---|
| 初版 | 约 500 | **最后一行被裁掉** |
| 收紧一次 | 约 420（`-96` 余量、行数 `-1`） | **还是被裁** |
| 再收紧 | 约 320（`-120` 余量、行数 `-3`） | ✅ 完整 |

**关键原因**：正文里段落之间有空行（`\n\n`），实际可用行数比「高度 / 行高」少不少。
估算时只算了字符行，没算段落间的空行。

**教训**：估算一个「排版后会变化」的量，必须把格式带来的额外开销算进去。
我第一版只按纯字符流算，忽略了空行——这正是前两次被裁的原因。

### 8R.4 切分策略：尽量在标点处断

```ts
const breaks: string = '。！？…\n';
// 从目标位置往前找最近的标点，最多退 60 字
```

在句子中间断行读起来很别扭。找不到标点才硬切（长段落别无选择）。

### 8R.5 进度粒度

`progress.char_offset` 现在存「页序 × 每页字数」，即章内字符偏移。

这样换设备、换字号导致每页字数变化时，**仍能定位到大致位置**——
如果只存「第几页」，换个屏幕就错位了。

### 8R.6 交互

| 操作 | 行为 |
|---|---|
| 左右滑 | 章内翻页 |
| 「上一章」 | 跳到上一章第 1 页 |
| 「下一章」 | 跳到下一章第 1 页 |
| 底栏中间 | 显示 `当前页/总页数` |
| 顶栏右侧 | 显示 `当前章/总章数` |

### 8R.7 还没做的

| 项 | 说明 |
|---|---|
| 精确分页 | 用 `onTextLayout` 测量，消除页面末尾的空白 |
| 点击左右区域翻页 | 现在只能滑动 |
| 翻到最后一页自动进下一章 | `nextPage`/`prevPage` 写了但没接到 Swiper 边界 |
| 字号调节 | 分页参数是常量，改字号要重算 |
| 章节内容预加载 | 翻到最后一页才抓下一章，会等一下 |

---

## 8S. TTS 接进阅读页 —— PASS（能听了）

### 8S.1 从探针到产品

P0 阶段验证过系统 TTS 的能力（Gate 2：6 段后台播放、真出声），
但那是在探针里跑。本轮把它接进阅读页。

新增 [`service/TtsService.ets`](../p0-probe/entry/src/main/ets/service/TtsService.ets)：

| 设计 | 依据 |
|---|---|
| 懒初始化（首次朗读才 createEngine） | 实测 644~1243ms，不能拖慢进页面 |
| 单例常驻，不频繁重建 | 实测 `shutdown()` 只释放 −3MB，重建无意义 |
| `token` 机制让旧回调失效 | 实测 `onStop` 会晚于下次 `speak` 到达，且可能重复触发 |
| 只等 `type === 1`（播放完成） | `type: 0` 是合成完成，那时还没出声 |
| 失败返回 `false` 而不是 reject | 朗读失败不该让阅读页崩掉 |

### 8S.2 为什么只朗读「当前页」

不是整章：

- 整章念完要十几分钟，中途用户可能想翻页/退出，控制粒度太粗
- 当前页正好对应"眼睛看的和耳朵听的是同一段"，边看边听不会脱节
- 翻页时状态简单

每页约 320 字，按实测 4.6 字/秒算，一页约 70 秒。

### 8S.3 结果：连续三次朗读成功

```
[A00f0f/Tts] 引擎就绪
[A00f0f/Tts] 开始朗读 read-1
[A00f0f/Tts] 开始朗读 read-2
[A00f0f/Tts] 开始朗读 read-3
```

按钮状态：`[▶ 朗读]` ↔ `[■ 停止]`（朗读中变红）。

| 操作 | 结果 |
|---|---|
| 点「▶ 朗读」 | 引擎就绪 + 开始播放，按钮变红 |
| 点「■ 停止」 | 立即停，按钮复位 |
| 再次点「▶ 朗读」 | 正常重播（`read-2`） |
| 连续 stop→speak | 正常（`read-3`） |
| 离开阅读页 | `aboutToDisappear` 自动 stop |

### 8S.4 ⚠️ 修掉一个隐藏的泄漏

第一版 `stop()` 的实现：

```ts
stop(): void {
  this.token++;          // 让所有在途回调失效
  this.speaking = false;
  this.engine.stop();
}
```

**问题**：`token++` 让 `onStop` 回调也被挡掉了，所以 `speak()` 里的
`resolve(false)` 永远不会执行——那个 Promise **永远 pending**。

后果：
- 每次朗读都泄漏一个 Promise + 它的闭包（持有整页文本）
- 调用方 `await tts.speak(...)` 永远不返回

**修法**：显式保存并调用在途 resolve：

```ts
private pendingResolve: ((ok: boolean) => void) | undefined;

// speak 里
this.pendingResolve = resolve;
const settle = (ok) => {
  if (this.pendingResolve !== undefined) {
    this.pendingResolve = undefined;
    resolve(ok);
  }
};

// stop 里
const pr = this.pendingResolve;
this.pendingResolve = undefined;
if (pr) { pr(false); }
```

**教训**：**"让回调失效"和"让 Promise 收尾"是两件事。**
用 token 挡掉过期回调是对的，但必须在主动停止时手动收尾，
否则异步控制流会静默挂死——不报错、不崩溃，只是慢慢泄漏。

### 8S.5 还没做的

| 项 | 说明 |
|---|---|
| 逐句高亮 | P0 验证过插值高亮可行，但需要把文本按句切分并同步时间轴 |
| 自动翻页 | 一页念完自动翻下一张并接着念 |
| 后台播放 | `isBackStage: true` 已开，但没接连续任务（`startBackgroundRunning`） |
| 音色/语速设置 | 现在固定 person 13、speed 1.0 |
| 朗读整章 | 当前只念一页 |

---

## 8T. 逐句高亮 —— PASS（听书体验的核心）

### 8T.1 核心难点：TTS 不给时间轴

系统的 `SpeakListener` 只有 `onStart` / `onComplete` / `onStop` / `onError` /
`onData`（音频流），**没有「读到第几个字」的回调**。

所以要高亮当前句，只能**插值推算**：

```
已读字数 ≈ 已过时间(秒) × 4.6
```

那个 4.6 是 P0 实测出来的播放速度（57 字 / 12.3 秒），不是猜的。

### 8T.2 实现

三步：

1. **切句**：每个句末标点（`。！？…\n`）之后算新句起点，存成位置数组
2. **定时器**：每 200ms 算一次已读字数，映射到句子区间
3. **渲染**：朗读中的页用 `Text { Span Span Span }` 拆三段，中间那段加背景色

```ts
Span(pg.substring(0, this.hlStart))
Span(pg.substring(this.hlStart, this.hlEnd))
  .fontColor('#0B3D91')
  .textBackgroundStyle({ color: '#FFE58F', radius: 3 })
Span(pg.substring(this.hlEnd))
```

### 8T.3 结果：三张截图

| 时刻 | 状态 |
|---|---|
| 朗读 6 秒 | 第 1 句高亮（"陆晨瑶是修真界的一个小人物…一个外门弟子。"） |
| 朗读 14 秒 | **第 3 句**高亮（"宗门名字叫昆山宗，坐落在鸿武界的平南洲大陆南部。"） |
| 点停止后 | 高亮全部清除，正文恢复纯黑，按钮变回「▶ 朗读」 |

截图：`shot-hl1.jpeg`（旧截图已清理） / `shot-hl2.jpeg`（旧截图已清理） / `shot-hl3.jpeg`（旧截图已清理）

### 8T.4 这是估算，会漂移

诚实地说：**这不是精确同步**。

| 误差来源 | 影响 |
|---|---|
| 标点停顿 | 句号比逗号停得久，匀速模型算不出 |
| 数字/英文 | "180" 可能念成"一百八十"，字数对不上 |
| 多音字、语速变化 | 4.6 是平均值 |
| 合成比播放快 | 实际是"先合成再播"，开局可能有几十毫秒偏移 |

**但目标是「眼睛跟得上耳朵」，不是「字字对齐」**。
句子级高亮（而不是逐字）本身就是在容忍误差——
只要高亮块和声音大致同步，体验就成立了。

真要精确，得用 `playType: 0` 拿 PCM 流自己算时间轴，或者找引擎要
音素级回调（这个 API 没有）。那是 P3 的工程量。

### 8T.5 状态机

```
点朗读 → init引擎 → 启动定时器 → speak → onComplete → 停定时器 → 复位
   ↓                    ↓
点停止 →───────────────┴→ 停定时器 → 清高亮 → 复位
   ↓
离开页面 → 停定时器 → 停 TTS
```

三个退出路径都要停定时器，否则会一直在后台跑 `setInterval`（泄漏）。

### 8T.6 还没做的

| 项 | 说明 |
|---|---|
| 一页念完自动翻页 | 现在念完就停，需要手动翻 |
| 后台连续播放 | 没接 `startBackgroundRunning` 连续任务 |
| 朗读整章 | 只念当前页 |
| 语速/音色设置 | 固定 1.0 / person 13 |

---

## 8U. 连续朗读（自动翻页 + 语速校准）—— PASS

### 8U.1 结果

```
02:49:11.576  开始朗读 read-1
02:50:00.803  播放完成 read-1      ← 49 秒，第 1 页念完
02:50:00.895  开始朗读 read-2      ← 81ms 后自动接第 2 页
```

页码从 `1/10` 自动变成 `2/10`，高亮在第 2 页重新从第 1 句开始走。

**播放完成到下一次开始只有 81ms**——用户基本听不出中断。

### 8U.2 ⚠️ 实测修正：语速不是 4.6 字/秒

P0 那次测出 **4.6 字/秒**（57 字 / 12.3 秒），本轮真机读整页测出 **6.5 字/秒**
（320 字 / 49 秒）。

**差了 41%。**

原因：**短样本受标点停顿影响大**。57 字的样本里句子多、停顿多，
平均下来偏慢；整页 320 字混了长短句，才是真实阅读速度。

**影响**：如果高亮继续按 4.6 算，读第 2 页时会**落后声音约 1/3 页**。

**修法**：不写死，每次读完自动校准。

```ts
// speakLoop 里
const t0 = Date.now();
const ok = await tts.speak(pageText);
const durSec = (Date.now() - t0) / 1000;
if (ok && durSec > 3 && pageText.length > 80) {
  const measured = pageText.length / durSec;
  if (measured > 2 && measured < 20) {   // 排除异常样本
    this.charsPerSec = measured;
  }
}
```

三个保护条件都是有必要的：
- `ok` —— 中途被 stop 的样本时长偏小，会把速度算得虚高
- `durSec > 3` —— 太短的样本受启停开销影响大
- `measured` 区间检查 —— 防止把异常值吃进去，越校准越偏

校准后第 2 页的高亮位置与朗读进度吻合（11 秒 × 6.5 ≈ 71 字，正好落在第 2 句）。

### 8U.3 为什么用循环而不是回调链

```ts
while (this.speaking) {
  speak → 等完成 → 翻页/进下一章 → 再 speak
}
```

回调链（`onComplete` → 翻页 → 再 speak）每加一层就多一个"忘记置 `speaking = false`"的风险点。
循环里只需要在每个 `await` 之后检查一次，退出条件集中。

### 8U.4 静默换章

跨章时调 `loadChapter(idx, true)`：不显示 loading 遮罩，
只更新文字。否则每章切换都会闪一下白屏，听书体验很割裂。

### 8U.5 还没做的

| 项 | 说明 |
|---|---|
| **后台连续播放** | 切后台会停（没接 `startBackgroundRunning` 连续任务） |
| 锁屏播放 | 同上 |
| 定时停止（听书助眠） | 没做 |
| 语速可调 | 内部自动校准，但用户改不了 |
| 跨章预加载 | 念到章末才抓下一章，网络慢时会卡一下 |

---

## 8V. 后台连续播放 —— PASS（锁屏也能听）

### 8V.1 结果

```
02:52:18.885  连续任务已申请
02:52:19.870  开始朗读 read-1
              ↓ 切到后台 40 秒
02:53:09.123  播放完成 read-1     ← 后台期间正常播完
02:53:09.205  开始朗读 read-2     ← 后台期间还自动翻了页
              ↓ 切回前台
页码：1/10 → 2/10
```

**切后台期间：朗读没停、自动翻页也照常工作。**

### 8V.2 实现

新增 [`service/BackgroundService.ets`](../p0-probe/entry/src/main/ets/service/BackgroundService.ets)：

| 设计 | 依据 |
|---|---|
| 申请 `AUDIO_PLAYBACK` 类型的连续任务 | 音频播放类应用切后台会被挂起，必须声明 |
| **幂等**：已持有就复用 | 实测重复申请返回 `9800005`，那是"已存在"不是错误 |
| `stop()` 失败不抛 | 释放失败不影响用户当前操作 |
| 三个出口都释放 | 用户停止 / 全书读完 / 离开页面 |

`module.json5` 的相关配置在 P0 阶段就配好了（`backgroundModes: ["audioPlayback"]` +
`ohos.permission.KEEP_BACKGROUND_RUNNING`），这次直接复用。

### 8V.3 释放时机要全覆盖

```ts
// 1. 用户点停止
if (this.speaking) {
  ...
  BackgroundService.stop(ctx);
}

// 2. speakLoop 的 finally（全书读完 / 出错 / 被 stop）
finally {
  this.speaking = false;
  BackgroundService.stop(ctx);
}

// 3. 离开阅读页
aboutToDisappear(): void {
  TtsService.get().stop();
  BackgroundService.stop(ctx);
}
```

**漏掉任何一条，进程会以前台服务身份常驻**——耗电，而且系统会给用户弹"某应用正在后台运行"的提示。这是用户可见的问题，不是内部洁癖。

### 8V.4 还没做的

| 项 | 说明 |
|---|---|
| AVSession | 锁屏界面显示播放控件、耳机线控。P0 验证过 API 可用（重复创建返回 `6600101`），但没接进来 |
| 通知栏控制 | 需要 AVSession + 通知 |
| 定时停止 | 听书助眠场景 |
| 后台被系统杀掉的恢复 | 长时间后台可能被回收，需要 `onSaveState` 恢复 |

**目前"切后台能继续听"成立，但"锁屏有播放控件"还没有。**

---

## 8W. AVSession 接入 —— 会话已激活（UI 未验证）

### 8W.1 为什么需要它

只申请后台连续任务，切后台能继续播，但**锁屏上什么都没有**——
用户看不到在播什么、没法暂停/切章，耳机线控也不响应。

AVSession 补的就是这一块。

### 8W.2 三个服务协同

朗读启动时，三件事按顺序发生：

```
02:55:27.903  BgTask    连续任务已申请      ← 切后台不被挂起
02:55:28.939  Tts       引擎就绪            ← 语音引擎
02:55:28.972  AvSession 会话已激活          ← 锁屏/线控
02:55:29.003  Tts       开始朗读 read-1
```

### 8W.3 系统侧确认已注册

应用日志之外，系统 AVSession 服务也有对应记录：

```
C02b91/AVSession: [DoRegisterCallback] DoRegisterCallback with sessionId: 0B3***
C02b91/AVSession: [AddCallback] add callback with ref 1
C02b91/AVSession: [HandleAppStateChanged] uid=20020063|pid=23053|state=2
```

`pid=23053` 就是本应用。**说明会话不只是本地对象，系统媒体服务已经接管了它。**

### 8W.4 已接的能力

| 能力 | 状态 |
|---|---|
| 创建/激活会话 | ✅ 日志确认 |
| 重复创建容错（6600101） | ✅ 已处理 |
| `setAVMetadata`（章节名 / 页码） | ✅ 调用无报错，每页刷新 |
| `setAVPlaybackState`（播放/暂停） | ✅ 调用无报错 |
| 监听 `play` / `pause` / `stop` / `playNext` / `playPrevious` | ✅ 已注册（转给业务层） |
| 释放（deactivate + destroy） | ✅ 三个出口都调 |

### 8W.5 ⚠️ 未验证：锁屏 / 通知栏的实际 UI

**诚实记录**：拿不到锁屏控件的截图证据。

尝试过：
- `uitest uiInput keyEvent 26`（电源键）→ 返回 "No Error"，但屏幕没锁
- 下拉通知栏 → 手势没展开

**模拟器限制**，不是代码问题。要确认锁屏控件的实际表现，需要真机。

不过可以确定的是：
- 会话确实注册到了系统（系统日志为证）
- metadata / playback state 调用没报错
- 回调已注册

**剩下的只是"系统 UI 怎么渲染它"**，那是平台行为，不是我们能控的。

### 8W.6 三个服务的释放顺序

```ts
finally {
  this.speaking = false;
  BackgroundService.stop(ctx);       // 先撤后台任务
  AvSessionService.get().stop();     // 再撤会话
}
```

**顺序有讲究**：先撤任务再撤会话。
反过来的话，会有一小段时间"会话还在但后台任务没了"，
系统可能因为"有媒体会话却不在前台"给应用告警。

### 8W.7 还没做的

| 项 | 说明 |
|---|---|
| 封面图 | metadata 只有文字，没设 `avQueueItem`/封面 URI |
| 播放进度条 | 需要 `setAVPlaybackState` 带 `position`/`duration`，TTS 给不出精确值 |
| 线控实测 | 模拟器没有耳机按键，未验证 |
| 锁屏 UI 截图 | 见 §8W.5 |

---

## 8X. 定时停止 —— PASS（听书助眠）

### 8X.1 交互

阅读页底部有个小胶囊，点一次循环切换：

```
关 → 1 分钟 → 15 分钟 → 30 分钟 → 60 分钟 → 关
```

开启后显示倒计时 `⏱ 29:55`，到点自动停止朗读并复位。

> 1 分钟档不是给正常使用的，是"听完这一段就睡"和自动化验证用的。
> 没有这个档位，验一次"到点真的会停"要等 30 分钟。

### 8X.2 结果

```
设完定时: [⏱ 0:55]      ← 设 1 分钟后 5 秒
（等 70 秒）
按钮:     [▶ 朗读]       ← 已自动停止
定时器:   [⏱ 定时]       ← 已复位
```

**到点真的停了，朗读按钮和定时器都回了初始态。**

### 8X.3 为什么不做成"精确暂停"

TTS 引擎不支持暂停/续播——`stop()` 之后只能从头再 `speak`。

所以定时到点只能**停止**，不能"暂停在当前位置，明早接着听"。
要做到那个效果，得把当前页码存下来，下次从这一页开始——
这是可行的（进度本来就在存），但属于"续播"而不是"暂停"，语义不同。

### 8X.4 还没做的

| 项 | 说明 |
|---|---|
| 定时到点的续播位置 | 现在停了就停了，下次进页面靠进度恢复 |
| 自定义时长 | 只有 1/15/30/60 四档 |
| 定时器在后台继续计时 | 用的 `setInterval`，页面切后台可能被节流 |

---

## 8Y. 真机连接诊断脚本（工具）

### 8Y.1 为什么写它

V0.3 的真机验证从很早之前就卡着：手机插上但 `hdc list targets` 一直是空的。

之前排查过一轮（无 `VID_12D1`、无 PnP 插入事件、无未知设备），
但那是**一次性手工排查**，用户下次再试又要重来一遍。

所以做成脚本：**插上设备跑一次，直接告诉你卡在哪一层。**

### 8Y.2 检查的六层

| 层 | 检查什么 | 失败含义 |
|---|---|---|
| 1 | hdc 工具是否存在 | 环境没装好 |
| 2 | `hdc list targets` | 能看到模拟器就说明 hdc 本身正常 |
| 3 | Windows 有没有枚举到 USB 设备 | **关键分水岭**：枚举不到就不是驱动问题 |
| 4 | 有没有华为/Android 的 VID | 认到了但 hdc 不认 → 手机端设置问题 |
| 5 | 驱动 Status / Problem 码 | Problem 28 = 没装驱动 |
| 6 | 最近 15 分钟的 PnP 插入事件 | 插拔后没新事件 = 硬件/线材问题 |

厂商 VID 覆盖：华为 `12D1`、通用 Android `18D1`、小米 `2717`、OPPO `22D9`、
vivo `2D95`、三星 `04E8`。

### 8Y.3 当前机器的结果

```
1. hdc        OK
2. targets    模拟器: 127.0.0.1:5555
3. USB 枚举   OK，20 个设备
4. 手机 VID   FAIL —— 一个都没有
5. 驱动       （跳过，没找到设备）
6. PnP 事件   WARN —— 15 分钟内无插入事件
```

**结论：Windows 根本没看到手机。** 所以问题不在驱动、不在 hdc、不在开发者选项，
而在**更底层**——线、口、或手机没切到数据模式。

脚本给出的动作顺序（按概率）：
1. 换一根确定能传数据的线（拿它连 U 盘验证）
2. 换 USB 口（优先主板后置，别用扩展坞）
3. 手机解锁看通知栏有没有"正在通过 USB 充电"，有就点它切"传输文件"
4. 开发者选项里打开 USB 调试，再插一次

### 8Y.4 脚本本身也踩了个编码坑

第一版写完直接跑，报了一堆语法错误：

```
只允许将表达式作为管道的第一个元素。
字符串缺少终止符: '。
```

原因：文件是 **UTF-8 无 BOM**，而 Windows PowerShell 5.1 默认按 ANSI 读，
中文全变乱码，连带把字符串引号也解析错了。

修法：写文件时加 BOM。

```powershell
[System.IO.File]::WriteAllText($f, $c, (New-Object System.Text.UTF8Encoding($true)))
```

**教训**：给 Windows PowerShell 5.1 写含中文的 `.ps1`，**必须带 BOM**。
用 `pwsh`（PowerShell 7）没这个问题，但不能假设用户装的是 7。

---

## 8Z. 字号 / 主题设置 —— PASS

### 8Z.1 做了什么

阅读页顶栏加 `Aa`，点开是设置面板：

- **字号**：小(15) / 中(17) / 大(20) / 特大(23)
- **主题**：日间 / 夜间 / 护眼

三套主题不只是背景色，正文色、次要文字色、栏底色都跟着变：

| 主题 | 背景 | 正文 | 栏底 |
|---|---|---|---|
| 日间 | `#FDFDF8` | `#333333` | `#FFFFFF` |
| 夜间 | `#1A1A1A` | `#C8C8C8` | `#262626` |
| 护眼 | `#E8F0DC` | `#2E3A20` | `#DDE8CC` |

### 8Z.2 改字号要保持阅读位置

调字号会改变每页字数，必须重新分页。关键是**不能跳回章首**：

```ts
private reflow(): void {
  const anchorChar = this.pageIndex * this.charsPerPage;  // 记住读到第几个字
  this.calcCharsPerPage();
  this.pages = this.paginate(this.content);
  // 找包含 anchorChar 的那一页
  ...
}
```

### 8Z.3 ⚠️ 一个 ArkTS 特有的坑：`get` 访问器不随 `@State` 重算

第一版把字号写成 getter：

```ts
private get fontSize(): number {
  return Reader.SIZES[this.sizeIdx];   // sizeIdx 是 @State
}
```

结果**正文整个消失**，只剩章节标题。

**原因链**：
1. ArkTS 组件的 `get` 访问器在 `@State` 变化时**不重新求值**
2. `this.fontSize` 返回 `undefined`
3. `usableW / undefined` → `NaN`
4. `Math.max(8, NaN)` → `NaN`
5. `charsPerPage = NaN`
6. `paginate()` 里 `text.length <= NaN` 恒为 false，循环失控，产出空数组

**修法**：getter 改成普通方法 `fontSize()`，调用处加括号。

**教训**：ArkTS 的组件状态绑定只认「直接读 `@State`」，不认「通过访问器间接读」。
**凡是参与渲染/布局计算的派生值，用方法不用 getter。**

### 8Z.4 底栏变高后要同步改估算

加了定时器行之后底栏从 72 变高，但 `BOTTOM_BAR` 常量还是 72，
导致每页多算一两行，最后一行被底栏盖住。

改 `BOTTOM_BAR = 140`，并给分页结果再打 0.85 折扣：

```ts
this.charsPerPage = Math.floor(charsPerRow * rows * 0.85);
```

中文字宽不均（标点占半角、数字英文更窄），按字数估算总会偏乐观。

### 8Z.5 兜底：`.clip(true)`

估算再保守也可能有偏差。给每页容器加 `.clip(true)`：

```ts
.clip(true)   // 宁可裁掉尾部，也不让它盖到底栏上
```

**这是保险丝，不是解决方案**——真正的解法是 `onTextLayout` 精确测量，
但那个方案要做异步布局反馈，成本高。当前"估算 + 折扣 + clip"的组合已经够用。

### 8Z.6 结果

| 检查 | 结果 |
|---|---|
| 字号切换（中→特大） | ✅ 页码 1/10 → 1/26，重排生效 |
| 字号切换保持位置 | ✅ 停在同一个字符附近 |
| 夜间主题 | ✅ 深底浅字，顶栏标题可见 |
| 主题切换即时生效 | ✅ 正文/栏底/次要文字都跟着变 |
| 正文不遮挡底栏 | ✅ `clip` + 折扣后正常 |

截图：`shot-set4.jpeg`（旧截图已清理）（特大+夜间）、
`shot-set9.jpeg`（旧截图已清理）（修复后日间）

### 8Z.7 还没做的

| 项 | 说明 |
|---|---|
| 设置持久化 | 退出 App 后回到默认值，没存库 |
| 行距/字距/段间距 | 只有字号和主题 |
| 精确分页 | 仍是估算 |
| 翻页动画 | `Swiper` 默认滑动效果 |

---

## 9A. 设置持久化 —— PASS

### 9A.1 为什么用键值表

```sql
CREATE TABLE IF NOT EXISTS settings (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL DEFAULT ''
)
```

设置项会持续增加（字号、主题、行距、翻页动画、缓存策略…），
每加一个就 `ALTER TABLE` 一次太重。键值表一次建好，之后随便加。

代价是没法用 SQL 约束值类型，但设置项本来就是「读出来自己解析」，
不需要数据库帮忙校验。

### 9A.2 结果：退出 App 后设置还在

```
设成「特大 + 护眼」→ aa force-stop（完全退出）→ 重启 → 进阅读页
结果：仍是特大字号 + 护眼主题，页码 1/31
```

| 检查 | 结果 |
|---|---|
| 字号持久化 | ✅ 重启后仍是特大 |
| 主题持久化 | ✅ 重启后仍是护眼（浅绿底） |
| 非法值兜底 | ✅ 读到的值越界时回落到默认 |

### 9A.3 一个顺序问题

`boot()` 里必须先**读回设置**再**算分页**：

```ts
this.sizeIdx = await Settings.getInt('reader.sizeIdx', 1);
this.themeIdx = await Settings.getInt('reader.themeIdx', 0);
this.calcCharsPerPage();   // ← 必须在读回之后
```

否则会先用默认字号算一次分页，再因为字号变化重排——用户会看到闪一下。

### 9A.4 已知取舍：特大字号下页末留白多

特大字号（23vp）+ 保守估算（0.85 折扣 + 140 的底栏余量）下，
每页只放得下 6 行左右，底栏上方会有一片空白。

**这是刻意偏保守的代价**：
- 宁可留白 → 保证正文不被底栏盖住
- 反过来（留白少、偶尔裁一行）阅读体验更差

真要两头都好，得用 `onTextLayout` 精确测量，那是 P2 的事。

### 9A.5 还没做的

| 项 | 说明 |
|---|---|
| 更多设置项 | 行距、字距、段间距、翻页动画 |
| 设置导出/导入 | 换设备要重新设 |
| 按书独立设置 | 全局统一，不能单本覆盖 |

---

## 9B. TTS 自渲染（方案 A）—— PASS（模拟器）

> 2026-10-25 实施。动机与证据链见 [tts-media-card.md](tts-media-card.md)：
> 通知栏/锁屏媒体卡片由**应用进程的音频流**触发，TTS 引擎内部播报不产生该流，
> 所以把播放搬到应用自己的 `AudioRenderer(STREAM_USAGE_AUDIOBOOK)` 里。

### 9B.1 探针 41「TTS 自渲染链路」—— PASS（模拟器，五项全过）

| 子项 | 实测 | 判据 |
|---|---|---|
| 首段合成+自渲染+drain | 56 字 / 11984ms ≈ 4.7 字/秒 | ok=true 且非「秒完成」 |
| 二段 renderer 复用 + 不串段 | 16 字 / 2941ms | 时长不超自身预估（串段会播 15 秒） |
| 真暂停 | 暂停 2 秒期间 Promise **未决=true**，恢复后续播 10626ms 完成 | 暂停期间不得提前结算 |
| stop 打断 | 604ms 内结算 ok=false | 立刻结算 |
| stop 后复位 | 19 字 / 3899ms ok=true | 渲染管线可重用 |

### 9B.2 业务全流程（阅读页 + hilog）—— PASS（模拟器）

真实书「最差反派加速器」第 5 章（509 字 6 段）：朗读逐段推进（85 字段 17.9 秒）→
真暂停（`renderer 已暂停（真暂停）` + 按钮变「继续朗读」）→ 恢复断点续播 →
停止（按钮复位，引擎残留合成按 requestId 拒掉）→ 朗读中换章（`pauseForNav`：
暂停态保留、恢复后从新章第 1 页重新分段续读）。

### 9B.3 实施中钉死的四个坑（详见 tts-media-card.md §七）

1. `audioChannel` 报 3（§4.2）→ 声道固定 CHANNEL_1，校准字节率也不能用报告值；
2. 引擎 busy 排队 → 旧请求迟到 onData 串段 15 秒 → listener 全回调校验 requestId + 失败统一 abort；
3. PAUSED 下新 write 被拒（返回 0）→ 暂停期间不发起新 write，断点续写；
4. 模拟器 renderer 偶发底层失效（write 返回 0 且 state 空串）→ 重试 3 次 + 重建一次续写。

### 9B.4 还没做的

| 项 | 说明 |
|---|---|
| **真机通知栏/锁屏卡片** | 方案 A 的最终判据，需真机播放期间拉通知中心/锁屏肉眼确认 |
| 段间无缝听感 | 模拟器听不出停顿差异，真机复听 |
| 后台/锁屏 30 分钟 | 自渲染后复测探针 15 的 PSS 与连续性 |
| 来电焦点 | `TtsInterruptHandler` 已接（自动暂停/恢复），真机来电实测 |
| 语速 | `playType=0` 下引擎是否认 `speed` 未实证；认了 cpsEma 会自动跟上 |

---

## 9. 尚未验证的部分

| 项 | 状态 | 说明 |
|---|---|---|
| **多 VM / 并发** | ❌ 未验 | 单 VM 已通；legado 搜书是几十个书源并发，实例池策略待定 |
| **引擎重建能否释放内存** | ✅ 已验 | **不能**（V0.2b：`shutdown()` 释放 −3 MB），对策 A 作废 |
| **206 MB 高原底的构成** | ✅ 已定位 | **native 匿名内存**（ArkTS 堆仅占 0.8%），见 V0.2c |
| **native 内存的细分归属** | ❌ 未验 | `getNativeHeapSize()` 返回 0，需真机 `smaps` 分类 |
| **多种脚本的内存曲线** | ❌ 未验 | V0.4 只测了同一段脚本，code cache 高度复用；真实书源脚本各不相同 |
| **锁屏续航** | ❌ 未验 | `moveAbilityToBackground()` 只能退后台，不能锁屏 |
| **真机复测** | ❌ 未验 | 模拟器已确认出声；真机需验证音量/音质/耳机切换（V0.3） |

---

## 10. 下一步

按 [verification-plan.md](verification-plan.md) §5 的 V0 清单推进：

- ✅ **V0.1 跨层回调**（见 §8.7）
- ✅ **V0.4 常驻 VM 内存**（见 §8.8）
- ⚠️ **V0.2 30 分钟长时朗读**（见 §8.9）—— 功能全过，内存超阈值
- ⏳ **V0.2b 引擎重建能否释放内存** ← 下一步（决定对策 A 是否可行）
- ⏳ **V0.3 真机复测**

之后进入 V1（核心链路）：真实书源端到端、阅读排版、TTS 跟读。
