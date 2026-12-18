# 书源管理与搜索的性能优化：假死、慢、卡顿的根因与改造

> 状态：**已实施（2026-11-01 模拟器验证通过）**
> 关联：`pages/Sources.ets` · `pages/Search.ets` · `pages/ChangeSource.ets`
> · `service/MultiSearch.ets` · `service/SearchMerge.ets`（新增）· `service/SourceCheck.ets`
> · `service/BookService.ets` · `service/SourceService.ets` · `data/Db.ets` · `data/Models.ets`
> · `engine/JsEngine.ets` · `workers/JsvmWorker.ets` · `components/ArrayDataSource.ets`（新增）
> · 单测 `entry/src/ohosTest/ets/test/search-merge.test.ets`、`db-batch.test.ets`
> 实测数据：303 书源 / 301 源搜索 / 302 源换源的模拟器实测（Mate X7 折叠模拟器，API 26）

## 一、用户看到的现象

| # | 现象 | 触发场景 |
|---|---|---|
| 1 | 书源页点「体检」后界面像死了一样，只有一行 12px 文字在动 | 书源多（几百个） |
| 2 | 书源页滚动发涩、点开关要等一下才变色 | 书源多 |
| 3 | 进书源页先白一下 | 书源多、规则大 |
| 4 | 搜索「越搜越卡」，前半程出结果很快，后半程几乎不动 | 多源搜索、结果多 |
| 5 | 点搜索结果「加入书架」要等好几秒 | 章节多的书 |
| 6 | 换源：搜完点候选，卡在「切换中」几十秒 | 其他源里有很多失效源 |
| 7 | 退出搜索/换源后，别的操作也变慢 | 引擎队列被同步兜底占住 |

这些不是七个 bug，而是**同一类问题的七个出口**：主线程被平方级的重渲染和重建吃掉、
唯一的引擎队列被同步 HTTP 占住、以及本该在后台做的准备工作挤在点击那一刻。

## 二、根因（逐条对应代码）

### 2.1 `List + ForEach` 全量建节点

`Sources.ets` 的列表原来用 `ForEach`。ArkUI 的 `ForEach` **不是懒加载**：
458 个书源就是 458 个 `ListItem`，每个 5 个 Text + 1 个 Toggle + 1 个删除按钮，
一次全建出来。搜索结果列表同理（上千行）。

→ `LazyForEach` + `ArrayDataSource<T>`（新增 `components/ArrayDataSource.ets`），
只建视口内的行。数据源提供 `reset / append / updateAt / notifyAt` 四种增量通知。

### 2.2 体检结果每回来一条，整表重算一遍

旧实现把体检结果放在 `Map` 里，靠 `checkedVersion++` 触发重渲染，而 `checkedVersion`
又参与 `ForEach` 的 key 计算：

```ts
// 旧代码（已删）
private checkKeyOf(url: string): string { ... }   // 每次 key 计算都查 Map + 拼字符串
ForEach(this.sources, ..., (s) => String(s.id) + '_' + this.checkKeyOf(s.url) + ...)
```

一个源体检完成 → 整表 458 行的 key 全部重算 → O(n)。n 个源 = **O(n²)**，
300 个源就是 9 万次 key 计算加全表重建，正是「点体检后界面像死了一样」。

→ 体检结果**内联到行对象**（`SourceRow.outcome / checkLabel / checkColor`），
回来一条只 `data.notifyAt(该行)`。渲染路径里不再做 Map 查找和字符串拼接。

### 2.3 `garbage()` 在 build 里被调用三次

```ts
if (!this.checking && this.garbage().length > 0) { ... this.garbage().length ... }
```

`garbage()` 遍历全部书源。每次重渲染 3 次 O(n)，而体检期间**每来一条结果就重渲染一次**。

→ 垃圾源数改成 `@State garbageCount`，在结果到达/列表变化时增量维护。

### 2.4 书源页 `SELECT *` 把规则正文一起读上来

`book_source` 表里 4 个 `rule_*` 列是整段规则 JSON，一个真实书源 2~8 KB。
458 个源就是 **1~3 MB** 字符串穿过 native → ArkTS 再逐个 `new BookSource()`。
列表页其实只要「名字 / 域名 / 开没开 / 能不能搜 / 有没有发现页」。

→ 新增 `BookService.listSourcesBrief()`：只查 `id, name, url, enabled` 和两个
`CASE WHEN length(...) > 0` 派生的布尔，规则正文等用户真的点体检/搜索时再读。
新增 `SourceBrief` 模型（`data/Models.ets`）。

### 2.5 多源搜索的回调是「全量快照」

旧实现每个源完成时：

```ts
onPartial(hits.slice());      // 拷贝全部命中
// 页面：
this.hits = partial;
this.rebuildRows(partial);    // 重建合并表：遍历全部命中 + Map + 新数组
```

n 个源、每源 m 条 → 总操作 ≈ m·n²/2。458 源 × 20 条时是千万级，
且每完成一个源就要重排一次列表——这就是「越搜越卡」。

→ `MultiSearch` 回调改成 `onBatch(SearchBatch)`：**只带本源新增的几条** +
体检结果 + 累计数。合并逻辑抽成纯函数 `service/SearchMerge.ets` 的 `SearchMerger`，
`add(items)` 只处理本批、返回 `MergeChange[]`（第几行变了/是不是新增）。
页面据此 append / notify，单次成本 O(m)。

页面侧再把刷新攒到 80ms 一批（`FLUSH_MS`）：458 次合并事件 → 几十次列表更新。

### 2.6 首次搜索才启动引擎

`JsEngine.init()` 要读两个 rawfile（`rules.js` 27,741 字符 + `minidom.js`）、
起 Worker、注入求值。以前是**点搜索那一刻**才做，用户先等 0.6~1.5 秒。

→ `JsEngine.warmup(ctx)`：书架首屏画完后 600ms 后台预热；搜索/换源/体检页
再 `init()` 兜底（幂等）。

顺带修掉一个**真隐患**：`init()` 原来不是并发安全的——`ready` 要等注入完才置 true，
期间第二次 `init()` 会**再起一个 Worker**。两个 Worker 同时碰 JSVM 直接 SIGTRAP
崩溃整个进程（AGENTS §1.1）。预热之后「书架在 init、用户马上点搜索」几乎必然撞上。
现在用 `initing: Promise` 把并发调用折叠成同一个。

### 2.7 同步兜底独占引擎队列

`MultiSearch` 对「预取失败 / 规则自建请求」的源会退回同步单源搜索
（`BookService.search` → Worker 里 `requestSync`，最长 15 秒）。这个调用**串行排队**在
唯一引擎队列上，于是：

- 搜索尾部：300 个失效源里有 8 个进兜底 = 凭空多出十几秒（实测过）；
- 换源：用户在搜索还没跑完时点候选，`switchSource` 的「抓详情 + 目录」
  排在兜底后面，表现就是卡在「切换中」。

→ 新增兜底策略 `fallbackPolicy`：

| 场景 | 策略 | 理由 |
|---|---|---|
| 搜索页 | `FALLBACK_RULE_ONLY` + 上限 8 | 只对「规则自己发请求」的源兜底（它们必须兜底才有结果）；**抓取失败不再兜底**——同样的网络再试一次基本还是失败 |
| 换源页 | `FALLBACK_NEVER` | 多源并发已经够出同名书，兜底只会拖慢「点候选」 |
| 体检 | `FALLBACK_RULE_ONLY` + 不限量 | 只兜真需要的（数量少），否则会把正常源误判成垃圾源 |

兜底期间进度文字显示「补抓 xxx」，不再像卡死。

### 2.8 逐条写库

- `addToShelf`：一本 2,500 章的书 `await insert()` 2,500 次，而且**不在事务里**。
- `refreshToc` / `switchSource`：同样逐条 insert（有事务但仍是 2,500 次往返）。
- 订阅导入 300 个源：每个源 `SELECT` + `INSERT/UPDATE`，全程无事务。

→ `Db.batchInsert(table, rows)`（分片 200，`RdbStore.batchInsert` 一次跨层）；
`addToShelf` 改成「网络阶段在事务外、写库阶段一个事务」；导入包一个事务；
换源/刷新目录用 `batchInsert`。

### 2.9 换源取章名要读整份目录

`switchSource` 为了拿「当前章名」调 `loadChapters(bookId)` 读全部章节（2,500 行），
再 `loadProgress` 一次（`getBook` 里已经 JOIN 过 progress，等于查两遍）。

→ 新增 `BookService.chapterNameAt(bookId, index)`（主键单行）；`getBook` 改成
「先主键直查」（旧实现先 `listShelf()` 全表扫一遍）。

### 2.10 派生状态不是 `@State`

`Search.ets` 的「能不能搜的源列表」和 `Sources.ets` 的「可见行数」原来都是普通字段。
异步赋值 / 过滤之后，界面读到的还是旧值——实测出现过「筛出 3 个里的 2 个」
和「没有匹配的书源」**同时显示**。

→ 参与渲染判断的派生态一律 `@State`（`allSearchable / scopeCount / visibleCount`）。

## 三、顺带修掉的两个正确性问题

1. **「删除垃圾源」会删掉看不见的源**：`garbageRows()` 原来遍历全部行。
   用户先过滤再点删除，会把过滤掉的正常源一起删。现在只看 `viewRows`
   （与体检范围一致）。
2. **删源后统计不归零**：顶部还挂着「可用 0 · 失败 300」。新增
   `refreshCheckTotals()`，按现存的体检结果重算。

## 四、实测数据

环境：Mate X7 折叠模拟器（展开态 2210×2416 / 折叠态 1080×2444，HarmonyOS 7.0.0 / API 26）。
数据：300 个假书源（`p500.invalid`，永远连不上，规则体积与真实源同量级）+ 3 个真实源。

| 操作 | 规模 | 改造后实测 | 备注 |
|---|---|---|---|
| 订阅导入（286 KB JSON，HTTP 拉取 + 解析 + 落库） | 300 源 | **2.4 s** | 改造前同份数据一次实测 >5 s（当时只能靠 `sleep 6` 才看到完成）；差异来自事务 + 批量 |
| 书源页体检（全部失效源） | 303 源 | **6.7 s** 墙钟 | 含 5 次 1 s 粒度的界面轮询；进度 **2 s 内就到 289/303**，全程可交互 |
| 批量停用垃圾源 | 300 源 | **< 3 s** | 一条 `UPDATE ... WHERE id IN (...)`；3 个真实源未受影响 |
| 批量删除垃圾源 | 300 源 | **~8 s** | 含 `reload()`；303 → 3 个源，书架 3 本书未受影响 |
| 多源搜索（「我的」） | 301 源（1 真 + 300 失效） | **6,135 ms**（App 内计时），命中 100 条 → 83 本 | 改造前同一场景：进度 4 s 到 300/301，之后被 8 次同步兜底拖住，**16 s 以上未结束** |
| 换源搜索 | 302 源 | **5,463 ms**（App 内计时），0 候选 | UI 全程响应，停止按钮 3.7 s 内生效 |
| 搜索中途停止 | 301 源 | 点停止后 **~1.6 s** 结束 | 剩余在飞的请求不再进引擎队列 |
| **离开页面**时是否停掉在跑的搜索（A/B） | 302 源（其中 1 个源故意慢 4 s） | 中途返回 → **完成 295/302，取消=是**；不返回 → **完成 302/302，取消=否** | 同一份数据、同一个慢源，唯一变量是「有没有离开页面」。见 §七.1 |
| 单元测试 | 82 个 | **全 PASS** | 新增 10 个 `SearchMerger` 用例 + 5 个批量写库/事务用例 |

## 五、验证方式（可复现）

```powershell
# 1) 构建 + 装机
cd p0-probe; devecocli build; devecocli run --module entry

# 2) 造压测数据（起本地 HTTP 服务，走 App 的「书源 → 添加 → 订阅链接」导入）
python -m http.server 8765 --bind 0.0.0.0        # 目录里放 sources-500.json
# App 里填 http://10.0.2.2:8765/sources-500.json（模拟器到宿主的 NAT 地址）

# 3) 观察
#    书源页：过滤「压测」→ 体检 → 停用/删除垃圾源；滚动列表
#    搜索页：范围「全部」→ 搜「我的」→ 看进度条连续推进、结果边搜边出
#    换源页：详情 → 换源 → 看候选持续出现、点候选后切换耗时

# 4) 单元测试（合并逻辑）
tools/run-tests.sh
```

压测源用完必须删掉（书源页过滤「压测」→ 体检 → 删除垃圾源），
脚本与 JSON 属于临时调试产物，不入库。

## 六、自检复查（2026-11-01 晚）

上一轮交付后自查了一遍改动，找出 4 个**真的会出问题**的点，都已修复并验证。

### 6.1 离开搜索页后，旧的一轮搜索不停（本轮最重要的一个）

`MultiSearch` 的取消检查原来只看 `cancelled` 标志。而新一轮 `run()` 一开始就会
`cancelled = false`。于是：

```
用户搜到一半 → 返回书架 → 进书源页体检 / 换源页重搜
        ↓ 新一轮把 cancelled 重置成 false
旧的一轮看不到「取消」，继续跑完剩下几百个源
        ↓
网络白跑 + 唯一的引擎队列被占 → 新页面的 prepare / 解析全排在后面
```

修法两层：
- `MultiSearch.stopped(myRun)`：`cancelled || runSeq !== myRun` —— **被新一轮接管也算停**；
- 三个页面的 `aboutToDisappear` 在「还在跑」时调 `cancel()`（搜索 / 换源 / 体检）。

A/B 证据（同一份 302 个源，其中假书源故意慢 4 秒）：

| 操作 | 日志 |
|---|---|
| 点搜索后 0.8 s 点返回 | `本轮结束: 完成 295/302, 取消=是` |
| 同样的搜索，不返回 | `本轮结束: 完成 302/302, 取消=否` |

### 6.2 `init` 失败后重试会起第二个 Worker（§1.1 的禁区）

`doInit()` 原来无条件 `new ThreadWorker`。如果上一次初始化在「读 rawfile / 注入」
阶段抛了错，或者 Worker 自己崩了（`onerror` 只把 `ready` 置 false，`workerInst`
仍指着那个已死的句柄），**下一次重试会再 new 一个**——旧的那个还是活的，
两个 Worker 同时碰 JSVM 就是 SIGTRAP 崩进程。

修法：`terminateWorker()` 收敛掉「停旧的」这件事，`doInit` 起新的之前先调一次，
初始化失败也调一次；`destroy()` 复用它。

### 6.3 换源「当前章」用错了章数字段

上一轮为了省掉「读整份目录」，把 `oldIndex` 的上界从 `oldChapters.length`
换成了 `book.total_chapter`。但 `total_chapter` 是 book 表的一列，
**历史数据里可能没跟上**（目录抓取失败过、老版本没回写）。一旦它偏小，
`oldIndex` 被 clamp 到不存在的章上 → 取不到章名 → 进度只能按索引猜。

修法：新增 `BookService.chapterCount()`（`SELECT COUNT(*) FROM chapter`），
用**实际行数**做上界。

### 6.4 行的可见下标可能已经过期

体检结果回来时用户可能已经改了过滤条件，`row.visibleIndex` 就指向别的行了。
`data.notifyAt(旧下标)` 不会显示错数据（每行读自己的字段），但会白刷一行、
看着像列表在抽动。新增 `notifyRow(row)`：位置上的对象对不上就跳过。

### 6.5 顺带的两个按钮时序

- 换源进行中还能点「重搜」：会 cancel 掉切换正在用的队列、还会清空候选列表（用户刚点的那行可能没了）。→ `switching` 时忽略重搜。
- 搜索收尾时无条件写 `notice`，会把已经在进行的「切换中…」覆盖掉。→ `switching` 时不写。

### 6.6 自检顺便验证到的一件事

示例源 `www.example-source.invalid` 在 2026-11-01 15:00 前后开始**从宿主网络也超时**（不是 App 的问题）。
为了不让「搜索 0 条」被误判成回归，用本地假书源（10.0.2.2:8766，legado 方言规则）
做了端到端验证：搜「我的」出 2 条，书名/作者/分类/来源/最新章全对——
`prepare → 异步抓取 → 规则解析 → 增量合并 → LazyForEach` 这条链路是通的。

---

## 七、遗留与后续

| 项 | 现状 | 后续 |
|---|---|---|
| 引擎队列无优先级 | 换源请求仍排在正在执行的解析后面（但不再排在兜底后面） | 可给 `JsEngine.sendSeq` 加优先级队列，把 `bookInfo/toc` 提到 `searchHtml` 之前 |
| 源 JSON 每次搜索重新序列化 | `MultiSearch.run` 里对每个源 `sourceToJson`，458 源约 1 MB | 可在 `BookSource` 上做「内容指纹 → JSON」缓存 |
| 体检只做搜索级 | 详情/目录/正文的可用性未验（见 `SourceCheck` 头注释） | 需要能并发跑的异步引擎通道 |
| 列表滚动帧率 | 无量化数据（只有「操作有响应」的定性证据） | 接 `hidumper`/帧率工具后补数值 |
| `deleteGarbage` 逐条删 | 300 个源约 8 s（有进度提示） | 可包事务 + 批量 `DELETE IN` |
| 取消只验证到「不再发起新请求」 | 已在飞的单个 fetch 无法中断（http 模块没有 abort），最坏等一个 12 s 超时；但它不占引擎队列 | 若将来要秒停，需要换可 abort 的请求方式 |
| 日志里的 `完成 X/Y` | 正常结束与取消结束都会打，`取消=是/否` 区分 | 排障时先看这一行 |
| `addToShelf` 未做端到端的耗时实测 | 逻辑与 `refreshToc`/`switchSource` 同一条 `batchInsert` 路径（已有单测覆盖批量写与事务回滚），但**没有**用一本新书在真机上量过时间 | 等真实书源可用时补一次：搜索 → 加入书架 → 记录耗时与章节数 |
