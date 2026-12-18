# TTS 朗读与媒体卡片

本文说明**当前**的系统 TTS 自渲染链路、朗读会话、后台与媒体会话的配合，以及哪些结论只在模拟器上验证过。面向修改音频、朗读交互、通知/锁屏或后台行为的人；系统分层见 [架构](architecture.md)，命令与验证约定见 [AGENTS.md](../AGENTS.md)。

## 1. 结论先行

- 系统 TTS 引擎以 `playType=0` 运行：**只合成，不负责播放**，`onData` 流回 16 kHz / 16 bit / 单声道 PCM；应用进程用 `AudioRenderer(STREAM_USAGE_AUDIOBOOK)` 播放。
- 原因：通知栏/锁屏媒体播控卡片由**应用进程自己的媒体音频流**触发；单独激活 AVSession 只能出现播控中心条目。`playType=1` 的引擎内部播报没有应用音频流，因而出不了通知栏/锁屏卡片。
- 朗读按段落串行 `speak`，当前段播完（PCM 全部写入 + drain 排空）才推进高亮与下一页；暂停是 renderer 真暂停，恢复从 PCM 断点续播。
- 模拟器上已验证自渲染链路、暂停/继续/停止及朗读业务流；**真机通知栏/锁屏卡片、锁屏与耳机线控、人耳出声、焦点和长时间后台稳定性仍待验收**（见 §6）。

## 2. 组件与调用关系

```
阅读页 Reader.ets / ReaderSheet（按钮、状态）
        │ 钩子绑定
ReaderSpeaker（逐段朗读、高亮、自动翻页、定时、焦点策略）
   ├── TtsService        playType=0 合成 → PCM 队列 → AudioRenderer → drain
   ├── BackgroundService AUDIO_PLAYBACK 长时任务 + 取消/挂起回调
   └── AvSessionService  元数据、播放状态（带 position）、媒体控制命令
```

| 组件 | 关键职责 |
|---|---|
| `service/TtsService.ets`、`service/TtsUtterance.ets` | 引擎懒初始化、单次 `speak` 生命周期、PCM 队列与写入、renderer 复用/释放、看门狗、音频焦点回调、语速 EMA 校准 |
| `reader/ReaderSpeaker.ets` | 页内分段、串行朗读、高亮、自动翻页、暂停/继续/停止、定时停止、后台任务与 AVSession 驱动 |
| `service/BackgroundService.ets` | 申请 `AUDIO_PLAYBACK` 长时任务，注册 `continuousTaskCancel` / `continuousTaskSuspend`，取消后重新申请并记录原因码 |
| `service/AvSessionService.ets` | 创建音频类 AVSession、申请通知授权、更新元数据与播放状态、注册 play/pause/stop/next/previous 回调 |
| `EntryAbility` / `Reader.ets` | 根据前后台信号调整预取；页面退出时解绑焦点回调并释放朗读资源 |

## 3. TtsService：合成与自渲染

### 3.1 初始化与模式

- 引擎参数：`language: 'zh-CN'`、`person: 13`、`online: 1`、`extraParams: { isBackStage: true }`；首次朗读时懒初始化，失败由上层提示。
- 每次 `speak(text, speed)` 创建新的 `requestId` 和 token，设置 `queueMode: 0`、`playType: 0`、`speed`。**`playType` 0/1 互斥，本类全程固定为 0，不要切回内部播报。**
- `speed` 已持久化并传入引擎；`playType=0` 下引擎是否响应变速尚未实证，不能当作已验证能力。估算时长与语速始终用 PCM 实测值 `cpsEma`，不能用用户请求的 speed 或引擎上报的声道数折算。

### 3.2 PCM 与播放完成

- `onData` 分片进入本次朗读的 PCM 队列并校验 `sequence`/顺序；renderer 固定 `CHANNEL_1`（引擎 `onStart` 上报的 `audioChannel=3` 是只可记日志的异常值，不能照它建 renderer 或算时长）。
- renderer 首次使用时按 `STREAM_USAGE_AUDIOBOOK` 构造；同一时间只服务一个请求，失败后释放并允许下次重建。
- **播放完成的判据**：全部 PCM 写入 renderer 且 `drain()` 排空，而不依赖引擎 `onComplete(type=1)`（`playType=0` 下它不会来）或按时长估算。`speak()` 返回 `Promise<boolean>`：播放完成 resolve(true)；失败、被打断或超时 resolve(false)，不 reject。
- 超时看门狗按 `cpsEma` 估算并随最近写入活动续期；暂停中不计时。失败路径统一 `abortEngineAndRender`：递增值使旧回调失效、停止引擎、flush renderer，并结算在途 Promise。

### 3.3 必须保持的四条约束

1. **回调校验 `requestId`**，不能只校验 token：引擎 busy 时新 `speak` 会排队，旧请求的迟到 `onData` 可能打到新 listener 上，造成上段 PCM 串进下一段（表现为十几字却播了上段十几秒）。
2. **暂停期间不发起新 `write()`**：renderer 处于 PAUSED 时新发起的 `write()` 会立即返回 0。`pump` 暂停时等待恢复（100 ms 轮询）；被暂停打断的写（包括在途写返回 0）在恢复后从断点继续写。
3. **写失败的处理**：连续 3 次失败时把断点放回队头并重建 renderer 一次；模拟器上 renderer 偶发进入无效状态（`write` 返回 0 且 state 为空串），重建一次比整段失败好。
4. **`stop()` 必须主动结算在途 Promise 并 flush**：`onStop` 可能晚到/重复，全部回调幂等；不结算会让上层 `await speak` 永久挂起、后台任务与媒体会话无法释放。

### 3.4 语速校准 `cpsEma`

由「真实播放时长 = 实际写入字节数 ÷（采样率 × 1 声道 × 位深字节数）」折算字/秒，再做指数滑动平均。它用于看门狗、朗读总时长估算和 AVSession 的 `duration`；不得改用 `ut.channels`（会把时长缩短约 3 倍）。

## 4. ReaderSpeaker：朗读会话

### 4.1 高亮与自动翻页

- 正文按段落切分，每次 `speak(一段)`；一段完成后才推进高亮和下一段，**不要用“已过时间 × 字/秒”插值估算高亮位置**，否则标点停顿、引擎排队和长短句会让高亮越读越偏。
- 高亮区间需要记录它所属的页码（`hlPage`），只有当前页等于该页码时才绘制。
- 自动翻页前设置 `autoPage` 标记；`Swiper.onChange` 在动画期间可能报告中间态，标记未兑现时忽略回调，避免与朗读循环互相回写 `pageIndex`。

### 4.2 暂停、继续、停止

- 三态按钮由 `ReaderSheet` 展示：未朗读「朗读本页」/ 朗读中「暂停」/ 暂停中「继续朗读」；另提供「停止」。
- **暂停**：renderer 挂起，选区/段落信息保留，在途 `speak` 保持未决；同时释放长时任务并把 AVSession 切到暂停态（保留会话条目）。暂停不是 `stop`，不要销毁朗读循环。
- **继续**：恢复 renderer 与播放状态；若暂停期间循环已退出（出错或换章作废），则从当前章当前页重新开始分段。
- **停止**：清高亮与段落、作废当前请求、释放后台任务、撤销媒体会话并复位按钮。
- **换章**用 `pauseForNav()`：当前段作废并停止，保持暂停态；恢复后从新章当前页开始。暂停态切章不能用 `toggle()`，否则会被误认为「继续朗读」。
- 音频焦点：`TtsInterruptHandler.onForciblyPaused` 触发时，如果正在朗读且非用户暂停，则记为打断暂停；`onResumeSuggested` 只自动恢复因音频打断而暂停的会话，不覆盖用户主动暂停。

### 4.3 异常防护与定时停止

- 单段返回失败时区分「暂停中」与真实错误：短段失败可跳过（避免引擎对极短文本异常导致整章停摆），长段连续失败达到阈值则停止并提示，不无限无声重试。
- 定时停止用独立计时器：到点时如果处于朗读或暂停态就彻底停止，不把它当成「继续朗读」的切换。
- 页面销毁时 `dispose()`：停止所有朗读、清定时器、解绑焦点回调，释放 renderer/媒体会话资源。

## 5. 后台、焦点与 AVSession

- 开始朗读时由 `ReaderSpeaker` 申请长时任务；暂停时立即释放（暂停中没有音频播放，不应占用 AUDIO_PLAYBACK）。恢复时重新申请，`BackgroundService.start` 对「已存在连续任务」错误码 `9800005` 做幂等成功处理。
- 注册 `continuousTaskCancel` / `continuousTaskSuspend`：记录原因码（含 API 26 的详细原因/挂起说明）并通知上层；系统收回后按需 `reacquire()`，重新申请失败或重试次数耗尽才停止朗读并提示用户。
- App 切到后台后停止正文预取（`inBackgroundSignal` 由 `EntryAbility.onBackground` 写入，`ReaderFetch` 读取），避免后台负载超出 AUDIO_PLAYBACK 的典型负载而被系统管控。
- AVSession 的元数据包含标题（章名）、艺术家（书名/作者）、副标题（页码）、封面和估算时长；播放状态保留 `position` 并随进度更新。AVSession 同样对「会话已存在」错误码 `6600101` 幂等处理，通知授权对拒绝结果不反复弹窗。
- 媒体控制命令：播放 → 从暂停恢复；暂停 → 暂停朗读；停止 → 彻底停止；下一章/上一章 → 在可读章范围内切换章节（同时通过 `pauseForNav` 作废旧段）。

## 6. 验证状态与待办

### 已具备的证据（模拟器）

- 探针 `tts-self-render`（当前编号 15）五项判据：首段自渲染 + drain、复用 renderer 且不串段、真暂停期间 Promise 未决且恢复后续播、`stop` 快速结算、停止后复位可重用。
- 阅读页业务流：逐段朗读与高亮、暂停 → 继续断点续播、停止、朗读中换章的暂停/恢复。
- 后台播放与定时停止曾在旧的引擎内部播报路径上验证过链路；自渲染改造后的长时间稳定性与真机行为仍需按下面清单复验。

### 仍需真机或专项验证

- [ ] 真机朗读时通知栏出现该 App 的媒体卡片（标题、进度、暂停/继续等控件可见）。
- [ ] 真机锁屏出现播控页，锁屏/通知暂停后从断点继续，卡片状态与会话状态一致。
- [ ] 真机耳机/蓝牙线控的播放、暂停、停止、上一章/下一章。
- [ ] 人耳确认出声、段间过渡无明显异常停顿；来电/其它媒体打断后自动暂停并可恢复。
- [ ] 真机后台/锁屏连续朗读 30 分钟，观察是否被系统挂起或收走长时任务及内存曲线。
- [ ] `playType=0` 下调语速是否真正改变声音与时长（若系统不响应，应在评估后调整/隐藏语速控件，而不是改写估算公式）。
- [ ] AVSession `setAVPlaybackState` 的 position 持续更新在真机播控中心的表现。

## 7. 改动入口速查

| 要改什么 | 先看 | 必做验证 |
|---|---|---|
| PCM 采集、写入、暂停或 renderer | `TtsService.ets` | 单测 + 探针 15 单跑 + 阅读页暂停/继续/停止 |
| 分段、高亮、自动翻页、定时 | `ReaderSpeaker.ets`、`Reader.ets` | 单测（`speaker-meta.test.ets` 等）+ 界面走查 |
| 后台长时任务 | `BackgroundService.ets` | 探针 `bg-*`、后台朗读与系统取消回调；真机长时间验证 |
| 媒体会话元数据/按钮 | `AvSessionService.ets`、`ReaderSpeaker.syncAvMetadata` | 模拟器会话状态 + 真机音频卡片/锁屏验证 |

完整代码入口见 [AGENTS.md §3](../AGENTS.md#3-代码地图)，TTS 相关排障要点已合并进 [AGENTS.md §5](../AGENTS.md#5-症状-原因-解法)。
