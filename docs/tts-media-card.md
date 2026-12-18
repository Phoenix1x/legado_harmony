# TTS 朗读的通知栏媒体卡片：问题结论与解决方案

> 状态：**已实施（方案 A，2026-10-25 模拟器验证通过；真机通知卡片待验）**
> 关联：`service/TtsService.ets` · `reader/ReaderSpeaker.ets` · `service/AvSessionService.ets`
> · 旧探针 40（音频流触发实验，**已随探针台精简删除**，结论保留在本文）· 探针 15（原 41，`probe/TtsSelfRenderProbe.ets`，自渲染链路）

## 一、问题

真机（HOP-AL10 / HarmonyOS 7.0.0.109 / API 26）实测：TTS 朗读时**播控中心有我们的会话条目**（标题/作者/页码都显示），但**通知栏和锁屏没有媒体播控卡片，也没有实况窗**。

## 二、证据链（全部有正向证据）

### 1. 官方机制（devecocli docs，FAQ `faqs-avsession-25`《播控中心通知栏显示问题》）

- 「通知栏播控页会随**音频流启动**时，通过 AVSession 发通知」——触发器是**应用进程的真实媒体音频流**，不是 AVSession 激活本身。
- 「播控中心是一种**系统设计的实况窗**。通知栏播控包括通知中心、锁屏页的播控展示」。
- 暂停态的播控卡片保留 10 分钟后自动删除；删除通知栏播控会发 `pause` 命令给已激活的 AVSession。

### 2. 实况窗（Live View Kit）三方不可用（SDK d.ts 原文）

`liveViewManager.d.ts` 的 `event` 场景枚举只有：TAXI / DELIVERY / FLIGHT / TRAIN / QUEUE / PICK_UP / SCORE / RENT / TIMER / WORKOUT / NAVIGATION / CHECK_IN / EXPRESS / PROGRESS / TRADE——**没有媒体播放场景**，且「To use specific scenarios, you need to apply for corresponding permissions」（AGC 权益申请）。`notificationManager` 的 `NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW` 注释也写明三方不能直接创建实况窗通知。

→ 三方阅读/听书 App 的官方正路就是：**播控中心 + 锁屏播控 + 通知栏播控页，全部由 AVSession + 音频流驱动**。

### 3. 我们的 AVSession 接入已完整（2026-10-24 已做并验证）

`audio` 类型会话、`activate`、元数据（`assetId/title/artist=书名·作者/subtitle=页码/duration=章字数÷实测语速/mediaImage=封面`）、`PLAYBACK_STATE_PLAY/PAUSE + position`、play/pause/stop/playNext/playPrevious 五个命令回调、`requestEnableNotification` 授权（真机日志「通知授权已开启」）、真暂停（暂停保留会话）。模拟器烟测：三态按钮/暂停续读/停止全部正常。

→ 排除「接入姿势不对」「通知授权没开」两个假设。播控中心条目可见与此吻合。

### 4. 决定性差异：TTS 内部播报不产生应用侧媒体流

TTS 走 `textToSpeech.speak()`（`playType` 默认 1）时，播报在**引擎内部**完成——应用进程没有 AudioRenderer，没有媒体类型的音频流。系统「随音频流启动发通知」的触发器从未点火。

真机探针 40（`probe/MediaCardProbe.ets`）：AVSession（audio+元数据+PLAY）+ 应用进程自建 `AudioRenderer(STREAM_USAGE_AUDIOBOOK)` 写 192000 字节 PCM 全部成功，播放期间通知中心**仍无媒体卡片**——但该轮被干扰：控制中心媒体槽位被另一个听书 App（「卫四月」）的**正在播放**的会话占据。干扰源消失后（卡片变「未在播放」）的干净复验因 UI 驱动链路中断未完成。**干净环境的最终定论待补**（见 §五）。

### 5. 对照组：别的听书 App 卡片正常

同屏实测控制中心卡片：「第83章 子时已到！/ 卫四月」+ 封面 + 完整控件（上一首/暂停/下一首/收藏/倍速/输出设备）+ 播放中图标。证明真机通知/播控机制本身工作正常；该类 App 正是「**自有音频流 + AVSession**」架构，与华为官方《最佳实践/影音娱乐/听书解决方案》（`bpta-audiobook`，OHAudio 渲染 PCM + AVSession 接入播控）一致。

## 三、结论

**平台机制，不是接入 bug**：系统 TTS 的内部播报不产生应用媒体流 → 通知栏/锁屏播控页不触发；AVSession 只能驱动播控中心条目（已生效）。要出通知栏/锁屏卡片，音频流必须在**应用进程**。

## 四、方案 A（采纳，待实施）：playType=0 自渲染

TTS 改 `extraParams['playType']=0`（只合成不播报，`onData` 返回 16k/16bit PCM——探针 6 已实证能拿到流）→ 应用进程 `AudioRenderer(STREAM_USAGE_AUDIOBOOK)` 自渲染。

设计要点：

| 项 | 说明 |
|---|---|
| 接口不变 | `TtsService.speak(text, speed): Promise<boolean>` 对上层保持签名；内部换实现：合成 → PCM 队列 → renderer 写入 → 播放完成 resolve |
| 播放完成判定 | 引擎只回 `onComplete(type=0)`（合成完成）+ renderer 排空（`write()` 缓冲耗尽/`renderer.state`）；看门狗按「PCM 字节数 ÷ 采样率」重校准 |
| 暂停/恢复 | `renderer.pause()/start()` 替代现在「打断引擎重念一段」的语义——真暂停还能更准（记住 PCM 队列位置） |
| 连带收益 | 段间无缝连播（PCM 连续写入，消除引擎逐段启动间隙）；`renderer.setVolume` 音量可控；高亮可按已播字节精确推进 |
| 保留 | AVSession 全套不动（元数据/状态/命令/真暂停）；`isBackStage` 后台合成参数 |

风险清单：

1. `playType` 0/1 **互斥**（官方 FAQ：播报与返回音频流互斥）——切换是全局的，不能一段走引擎播、一段自渲染。
2. 后台合成行为要重验（探针 10 后台朗读、真机锁屏场景）。
3. `onData` PCM 分片时序（探针 6 已验 seq 连续）与 `write()` 背压节奏要实测。
4. 音频焦点：自渲染后要接 `AudioSessionManager` 焦点策略（被来电/其他媒体打断时的行为）。
5. 电量：常驻 renderer 比引擎内部播报的功耗差异需观察（探针 15 的 PSS 指标复测）。

## 五、验证清单

实施前（定论用，可选）：

- [ ] 干净环境（无其他媒体 App 会话）单跑探针 40：播放的 12 秒内下拉通知中心与控制中心，看「媒体卡片实验」播控页是否出现。出现 = 音频流触发成立，方案 A 依据坐实；不出现 = 需换 `STREAM_USAGE_MUSIC` 再验。

实施后验证状态（2026-10-25）：

- [x] **自渲染链路**（模拟器，探针 41）：合成→PCM→自渲染→drain、真暂停（暂停期间 Promise 保持未决）、stop 立刻结算、renderer 复用、无串段，5 项全过；实测语速 4.7 字/秒（PCM 字节 ÷ 32000 B/s 校准，吻合真实播放时长）
- [x] **业务全流程**（模拟器，阅读页 + hilog）：朗读启动（逐段推进）→ 真暂停（`renderer 已暂停`，按钮变「继续朗读」）→ 恢复断点续播 → 停止（按钮复位，残留合成数据按 requestId 拒掉）→ 朗读中换章（暂停态保留，恢复后从新章当前页读）
- [x] 单元测试回归 67/67
- [ ] 真机：朗读开始 → 通知栏出现媒体卡片（标题=章节名，进度条有数值非 `--:--`）——**方案 A 的最终判据，待真机操作**
- [ ] 真机：锁屏出现播控页
- [ ] 真机：播控/锁屏暂停 → 卡片变暂停态不消失 → 播放从断点续读
- [ ] 真机：段间无明显停顿（连播听感）
- [ ] 真机：后台/锁屏连续朗读 30 分钟不中断（对齐探针 15 的判据）
- [ ] 真机：来电/其他媒体播放时焦点行为正确（已实现自动暂停/恢复，见 §七）

## 六、附：探针 40 使用方法

探针台搜「40」单跑（标「慢」，不能与其它探针同批）。点「跑」后**立即**在 12 秒播放窗口内：
- 中间下拉 = 通知中心；右上角下拉 = 控制中心。
- 出现「媒体卡片实验」播控页 = 音频流触发成立。
- 播的是 440Hz 正弦波，听到蜂鸣声属正常。

## 七、实施记录（2026-10-25）

### 改动清单

| 文件 | 改动 |
|---|---|
| `service/TtsService.ets` | 核心重写：`playType=0` 只合成 + `onData` PCM 队列 + `AudioRenderer(STREAM_USAGE_AUDIOBOOK)` 自渲染；`drain()` 排空作为播放完成判定；`pause()/resume()` 真暂停；音频焦点回调（`TtsInterruptHandler`）；对外 `speak/stop/init/shutdown/getCps` 签名不变 |
| `reader/ReaderSpeaker.ets` | 暂停升级为真暂停（循环停在 `await speak` 上不退出）；打断（来电）自动暂停、结束自动恢复；新增 `pauseForNav()`（换章作废当前段）；段失败判定区分「暂停」与「真错误」 |
| `reader/NavHooks.ets` / `ReaderNavigator.ets` / `pages/Reader.ets` | `stopSpeaking`（toggle 语义）改名 `pauseSpeaking`（绑定 `pauseForNav`）——防止「暂停中切章」被 toggle 误变成恢复朗读 |
| `probe/TtsSelfRenderProbe.ets` + `ProbeRunner.ets` | 新增探针 41「TTS 自渲染链路」，五项数值判据 |

### 实施中踩到的坑（全部有 hilog 证据）

1. **`audioChannel` 报 3**：引擎 `onStart` 报告 ch=3，但 PCM 实为单声道（32KB/s 实证，§4.2 同源）。
   按报告值映射声道会直接建不出 renderer。→ 渲染器**固定 CHANNEL_1**，ch 只记日志；
   `cpsEma` 校准也不能用 `ut.channels`（会把播放时长缩短 3 倍、语速高估 3 倍——实测中过招）。
2. **引擎 busy 时新 speak 排队、旧请求合成继续**：迟到的 `onData` 带旧 `requestId` 打到新挂的
   listener 上（token 已对但数据是上一段的），表现为「16 字播了 15 秒」。→ listener 全回调
   **校验 requestId**；失败路径统一 `abortEngineAndRender`（token++ + engine.stop + flush）切断。
3. **PAUSED 状态下新发 `write()` 会被拒**（返回 0）：合成约 18× 实时，暂停时队列常有积压，
   pump 继续消费就撞上。→ 写循环暂停期间不发起新 write（`waitResumed` 100ms 轮询）；
   pending write 被暂停打断返回 0 时，等恢复后**从断点续写**。
4. **模拟器上 renderer 偶发底层失效**（write 返回 0 且 `state` 为空串）：→ writeAll 轻量重试 3 次；
   仍失败则把断点塞回队头、**重建 renderer 一次**续写（听感一个小顿挫好过整段失败）。
5. ArkTS 把闭包里的 `let settled = false` 窄化成字面量类型（`settled !== true` 直接编译错误），
   结算标志要用类包装。
