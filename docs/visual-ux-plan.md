# 视觉与交互优化方案

> 状态：计划 · 执行中（2026-10-23）
> 依据：[visual-ux-report.md](visual-ux-report.md)（问题清单 V1–V22 / I1–I2 均在报告里，本文只写怎么改）。
> 用户拍板：批次 1→2→3 连做；深空主题作为全局深色模式 + 「跟随系统深色」开关；书架本地搜索纳入批次 3。

---

## 0. 设计主轴

报告 §1 的核心判断是「骨架对、执行不一致」，所以本方案**不做重设计，做收敛**，三条线：

| 线 | 内容 | 对应问题 |
|---|---|---|
| A. 统一资产 | 新建 3 个公共组件 + token 补齐，消灭「5 种提示条 / 3 种顶栏 / 2 种对话框」 | V5–V8、V12 |
| B. 底线修复 | 对比度、字号下限、热区、按压反馈、系统栏恢复 | V2–V4、V14、V18、I1 |
| C. 两个结构性改动 | 深空主题成为全局深色模式、引导统一 + 详情页收敛 | V1、V9、V11、I2 |

---

## 1. 新增公共资产（`components/`）

| 新文件 | 职责 | 替代 |
|---|---|---|
| `NoticeBar.ets`（~120 行） | 4 型提示条（info/ok/warn/err）+ 自动消失（ok 2.5s / warn 4s / err 6s）+ 可选「×」；色值全读 token | 7 页各自的 `if notice.length>0 → Text(...)` 块和 `indexOf('失败')` 颜色嗅探 |
| `TopBar.ets`（~150 行） | 三形态合一：large（书架大标题）/ nav（‹ 标题+副标题）/ center；返回热区 ≥44 | 8 页三种手写顶栏（探针台不动） |
| `ConfirmDialog.ets`（~100 行） | 标题/正文/danger 布尔（确认键红色态）/取消，跟 AppTheme | Shelf 的系统 AlertDialog + Backup 自绘浮层卡 |

**阅读页的 `ReaderNotice` 不动**——它必须在正文 Stack 里避免页码重排坑（AGENTS §5 已记录）。

---

## 2. token 改动（`common/ReaderTheme.ets`）

| 改动 | 值 |
|---|---|
| `AppTheme.FAINT` | `#B0B0B4 → #8F8F93`（对 `#F7F6F3` ≈3.2:1） |
| `ReaderTheme.SUB` 浅色三套 | 纸白 `#9A9A9E→#86868A`、暖褐 `#9B8A72→#8A7A62`、竹青 `#7C8A6E→#66755A`；深空不动 |
| 新增 `AppTheme.SUCCESS / WARN` | `#3E7A4E / #B26A1E`（体检三态、进度线槽色收编进来） |
| 批次 3：AppTheme 全字段双值化 | `bg()/card()/text()/sub()/line()/accent()...` 内部按 `appDark` 分派；深色值直接复用深空槽位（`ReaderTheme.*[2]`），不引入第二套深色 token |

---

## 3. V1 深色模式：深空主题 = 全局深色

用户拍板的路径：**深色视觉直接复用深空主题槽位，全 App 深色与阅读深空同源**。

```
系统深色模式 onConfigurationUpdate ──写──▶ AppStorage 'sys.isDark'
                                              │
「跟随系统深色」开关（默认开，书架「⋯」菜单）─┤
                                              ▼
            followDark && sysDark ─▶ 阅读主题自动切到深空（记 lastLight，恢复时切回）
                                              │
                                              ▼
            appDark = (themeIdx === 2) ─▶ AppTheme.bg()/card()/text()… 出双值
```

新增 `common/ThemeSync.ets` 单一职责门面：`EntryAbility.onConfigurationUpdate`、
书架开关、`Reader.setTheme` 三处都走它（读写 settings 表，不各写一套）。
实施前按 AGENTS §8 规程先查 `onConfigurationUpdate` / `Configuration.colorMode` 的 SDK 原文。

**实测补充（2026-10-23）**：颜色藏在 `AppTheme` 的静态 getter 里，ArkUI 最小更新看不到依赖，
`darkSignal` 变了页面不重绘 → 7 个页面根改成 `if (this.ui.dark) { this.pageBody() } else { this.pageBody() }`
强制整棵重建。坑已记入 AGENTS §5。

---

## 4. 执行序列

### 批次 1：可读性底线 + 提示条统一（V2 V3 V5 V6 V18）— 低风险，~3 提交

| 子项 | 内容 |
|---|---|
| 1-a | token 三处改（§2 前三行） |
| 1-b | 新建 `NoticeBar.ets` |
| 1-c | 7 页替换（Shelf/Sources/Search/Toc/BookDetail/ChangeSource/Backup）：notice 状态旁加 type，删 `indexOf('失败')` 嗅探；每页改动模式一致 |
| 1-d | V3：`ReaderSheet:486` 主题名、`Toc:436` 徽标、`ReaderSheet:295` 点按提示 → 10px 全部 11px；V18：`ReaderSheet:254` 禁用文字 hairline → `sub()` |

验证：`devecocli build` + 装机两态（折叠/展开）眼看提示条出现与自动消失。

### 批次 2：TopBar + ConfirmDialog + 热区 + 按压 + I1（V7 V8 V4 V14 I1）— 中风险，~4–5 提交

| 子项 | 内容 |
|---|---|
| 2-a | TopBar 替换 8 页顶栏；返回键热区 ≥44。**实现注意**：sheet 内 `Row.onClick` 不触发（AGENTS §5），热区扩展一律 `Button(Normal)` 包 |
| 2-b | ConfirmDialog 替换 Shelf AlertDialog + Backup 浮层卡 |
| 2-c | V4 热区：菜单返回 28→44、语速/定时行、StepperRow compact、书架文字链（视觉尺寸可小，热区补 ≥40） |
| 2-d | V14：AppButton / TopBar 返回 / StepperRow ± 加 `stateStyles` pressed 态（scale 0.97） |
| 2-e | **I1**：先按 8 页 `onPageShow` 补 `Immersive.setBars` 止血。**后已收敛**（见 §6 追加）：页面零调用，`setup` 只在 `EntryAbility`、图标只由 `ThemeSync.push` 驱动 |

验证：build + 装机复现 I1 路径（深空 → 返回书架 → 状态栏图标可见）+ 截图归档。

### 批次 3：深色版 + 书架搜索 + 骨架 + 收敛 + 引导（V1 V9 V11 V12 I2 3.3）— 中高风险，~7–9 提交

| 子项 | 内容 |
|---|---|
| 3-a | V1 深色（§3）：ThemeSync + AppTheme 方法化双值 + 9 页/组件读法全换 + 书架「⋯」开关（3–4 提交） |
| 3-b | 书架本地搜索：顶栏搜索图标 → 内联输入条过滤书名/作者 + 空态；顺带把「备份/调试」收进「⋯」 |
| 3-c | V9：Search / ChangeSource 结果卡骨架（复用 EmptyState 骨架模式） |
| 3-d | V11 + 3.3：详情页三按钮收敛为「目录 / 换源」，刷新目录只留「⋯」一处（书架长按、目录顶栏保留） |
| 3-e | I2：书架空态 + 搜索无源提示统一「书源 → 内置示例 → 回搜索」，删「验证台/业务闭环」内部术语 |

验证：深浅两套全页走查 + 两态截图归档 `docs/shots/`；书架搜索过滤补 hypium 单测（纯逻辑可覆盖）；每子项独立提交便于单点回滚。

### 批次 4：真机项（留给真机验证窗口）

3.4 语速实测（无效则隐藏控件）· 3.1 页脚轻量暂停热区 · V15 全章 3vp 进度线 · V19 限宽 640 偏好开关（可选）。

---

## 5. 不做 / 暂缓

- V13 探针台：暂缓（用户拍板）。
- 栈重复（Shelf → Detail → Reader → 菜单 → Detail）：返回行为正确，知悉不改。
- V16/V17/V20/V21/V22 打磨项：排批次 4 之后按需做。

---

## 6. 进度记录

- [x] 批次 1（V2 V3 V5 V6 V18）— 提交 `46dfa5f` / `6e71f50`
- [x] 批次 2（V7 V8 V4 V14 I1）— 提交见 git log；I1 实测深空返回书架后状态栏有 280 个深色图标像素
- [x] 批次 3（V1 V9 V11 V12 I2 3.3 + 书架本地搜索）— 提交 `c48daf4`
  - V1 实测：阅读页切深空 → 书架/书源页变 `#121212`；切回纸白 → 恢复 `#F7F6F3`
  - 新增坑（已记 AGENTS §5）：静态 getter + 信号（早期为 `@StorageProp`）不触发重绘 → `if/else` 同体强制重建；
    `@BuilderParam` 传 `this.builder` 时 `this` 指向子组件 → 改尾随闭包
- [x] 沉浸式单点化 + 探针台独立（2026-10-23 追加，非原批次项）
  - `Immersive.setup` 只在 `EntryAbility`（提前到 `loadContent` 之前 + 回调幂等兜底），
    图标只由 `ThemeSync.push` 驱动；7 个业务页与阅读页共 11 处调用全部删除
  - 新增 `Immersive.reset()`，窗口销毁时清引用
  - 探针台独立成 `ProbeAbility`（自持窗口，不碰 `Immersive`/`ThemeSync`），
    页面 `pages/Index.ets` → `probe/ProbePage.ets`，`pages/` 只剩 8 个业务页。
    2026-12-11 起探针域整体在 `probe` feature HAP（`probe/src/main/ets/probe/`），只挂 debug product
  - 实测：深色书架进出探针台后，书架仍 `#121212`、状态栏仍白图标；快速集 4/4 PASS；
    41 项单测 PASS
- [ ] 批次 4（真机项：语速实测 / 朗读停止入口 / V15 进度线 / V19 限宽开关）

