/**
 * 阅读菜单（bindSheet 的内容）。
 *
 * ## 结构：默认两个按钮，点了才展开
 *
 * ```
 * ‹  第6章 难道他其实是天才？                        2/601
 * ‹ 上一章            第 2 / 9 页             下一章 ›
 *         左中上一页 · 中间菜单 · 其余下一页
 * [   朗读   ]        [   字体与布局   ]      ← 默认只有这两个
 * ─ 展开后的内容（同一时刻只展开一个）─────────────
 *   朗读：      [朗读本页]  语速 − 1× +   定时 [关]
 *   字体与布局：字号 − 17 +  行距 − 14 +      ← 2×2 紧凑排布
 *               段距 − 10 +  边距 − 20 +
 *               主题 ●纸白 ●暖褐 ●深空 ●竹青  ← 横排一行
 * ────────────────────────────────────────────────
 *  目录     详情     换源    刷新本章   缓存章节
 *               ↑ 前三个是高频，后两个是维护类（更淡）
 * ```
 *
 * ## 布局怎么想的（2026-10-22 重排）
 *
 * 1. **章节行夹住页码**：上一章 / 当前页 / 下一章 三个信息本来散在两处
 *    （章节切换在中间、页码在底部），现在并成一行——「我在第几页、
 *    两边能去哪」是一组信息。
 * 2. **点按提示跟着导航走**：那行「左中上一页 · 中间菜单 · 其余下一页」
 *    说的是**怎么翻页**，所以从底部挪到章节行下面，别和工具区混在一起。
 * 3. **工具区分主次**：目录 / 详情 / 换源 是常用动作，刷新本章 / 缓存章节
 *    是维护动作（一个重抓网络、一个批量下载），后者更淡并留出组间空隙，
 *    免得手滑点到「刷新本章」。
 * 4. **顶部信息不挤**：章名可省略号截断，章序靠右，中间留给章名。
 * 
 * ## 为什么两项都放在这里，不做二级页
 *
 * 朗读必须在这里：它要**边听边看**——逐句高亮、读完自动翻页，
 * 都依赖阅读页的当前页与分页结果，做成独立页面阅读页就成了背景板。
 *
 * 字体与布局也必须在这里：它调的是**背后那页正文**。
 * 在二级页里得额外做一个预览块，而真正文就在下面——
 * 展开面板、改一个数值、上面那页立刻重排，这才是所见即所得。
 * （所以这里没有「预览」，正文本身就是预览。）
 *
 * 折叠是为了不让菜单一开就顶到屏幕一半：默认只有两个按钮，
 * 调排版／调朗读才展开对应那一组。
 *
 * ## ⚠️ 三个反复踩过的 ArkUI 坑（都在这一个文件里踩过）
 *
 * 1. `@Builder` 的**参数是值传递**，参数变了不会重跑节点 → 选中态/数值不刷新。
 *    可点的、要随状态变的，一律内联，或做成 `@Component`（如 `StepperRow`）。
 * 2. **`Row.onClick` 在 bindSheet 里不触发**（包 @Builder 也一样）。
 *    要整行可点就用 `Button({ type: ButtonType.Normal })` 包一层。
 * 3. 面板用 `SheetSize.FIT_CONTENT`，不能放 Scroll/List；展开后高度变化会带动画，
 *    别在 `onAreaChange` 里做重排。
 */

import { ReaderTheme } from '../common/ReaderTheme';
import { ChapterNo } from '../common/ChapterNo';
import { ChapterProgress } from '../common/ChapterProgress';
import { SHEET_MAX_W } from '../common/Layout';
import {
  ReaderPrefs, FONT_MIN, FONT_MAX,
  LINE_MIN, LINE_MAX, LINE_STEP, MARGIN_MIN, MARGIN_MAX,
  PARA_MIN, PARA_MAX, PARA_STEP
} from '../common/ReaderPrefs';
import { StepperRow } from './StepperRow';
import { TAP_MODE_NAMES } from '../reader/BodyTap';

/**
 * 菜单的层级（2026-12-03 用户复核后重排）。
 *
 * 一级只放**高频动作**：目录（跳章）、夜间（一键深/浅）、字体与布局（字号）。
 * 朗读 / 换源 / 详情 放次级行；刷新本章 / 缓存章节收进「⋯」。
 *
 * 旧实现把 5 个工具平铺在一级（目录/详情/换源/刷新本章/缓存章节），
 * 视觉上「朗读」「字体与布局」两个大按钮最重，而真正高频的「目录」只是一行小字，
 * 「退出」更是只有一个箭头——优先级和实际频次对不上（见 docs/ux-first-use-review.md P1-9）。
 */

/** 展开面板的标识 */
export const PANEL_NONE: number = 0;
export const PANEL_SPEAK: number = 1;
export const PANEL_LAYOUT: number = 2;
/** 「⋯」展开的维护类动作面板（刷新本章 / 缓存章节） */
export const PANEL_MORE: number = 3;

/**
 * 菜单向上请求的动作。
 *
 * 打包成一个对象而不是 17 个回调参数：
 * 阅读页的 @Builder 里就不用堆 17 段 lambda，只传一个对象。
 *
 * 这些回调由阅读页用 lambda 绑定（lambda 捕获组件的 `this`），
 * 所以页面改了状态，这里立刻能读到最新值。
 */
export class SheetActions {
  /** 关闭阅读页 */
  onBack: () => void = (): void => {};
  /** 点两个按钮：把面板切到 p（同一个再点一次则收起，由父组件决定） */
  onPanel: (p: number) => void = (_p: number): void => {};
  onPrevChapter: () => void = (): void => {};
  onNextChapter: () => void = (): void => {};
  onSpeakToggle: () => void = (): void => {};
  /** 彻底停止朗读（区别于 toggle 的暂停语义） */
  onSpeakStop: () => void = (): void => {};
  onSpeed: (delta: number) => void = (_d: number): void => {};
  onTimer: () => void = (): void => {};
  onFont: (delta: number) => void = (_d: number): void => {};
  onLine: (delta: number) => void = (_d: number): void => {};
  onMargin: (delta: number) => void = (_d: number): void => {};
  onPara: (delta: number) => void = (_d: number): void => {};
  onTheme: (i: number) => void = (_i: number): void => {};
  /** 一键切换夜间：深空 ↔ 上次浅色主题 */
  onToggleNight: () => void = (): void => {};
  /** 切换正文点击分区模式（0=经典九宫格 1=左侧回翻） */
  onTapMode: (m: number) => void = (_m: number): void => {};
  onOpenToc: () => void = (): void => {};
  onOpenDetail: () => void = (): void => {};
  onRefreshChapter: () => void = (): void => {};
  onCacheChapter: () => void = (): void => {};
  onChangeSource: () => void = (): void => {};
}

@Component
export struct ReaderSheet {
  // ---- 当前状态（只读展示）----
  @Prop themeIdx: number = 0;
  @Prop chapterTitle: string = '';
  @Prop chapterIndex: number = 0;
  @Prop chapterCount: number = 0;
  /**
   * 全书最后一章的实际章号（-1 = 解析不到）。
   *
   * 顶部右侧原来显示「目录行号 + 1 / 目录总数」，和正文标题里的「第N章」
   * 不是一套数字；现在统一显示实际章号（见 `common/ChapterProgress`）。
   */
  @Prop lastChapterNo: number = -1;
  @Prop pageIndex: number = 0;
  @Prop pageCount: number = 0;
  /** 展开哪个面板：0 收起 / 1 朗读 / 2 字体与布局 */
  @Prop panel: number = PANEL_NONE;

  // ---- 朗读状态 ----
  @Prop speaking: boolean = false;
  /** 暂停中（循环退出但会话保留，随时可续读） */
  @Prop paused: boolean = false;
  @Prop ttsProgress: number = 0;
  /** 本页共几段、正在念第几段。高亮以段为单位，这里就按段显示 */
  @Prop paraIndex: number = 0;
  @Prop paraCount: number = 0;
  @Prop speed: number = 1.0;
  @Prop timerMin: number = 0;
  @Prop timerLeft: number = 0;

  // ---- 排版状态 ----
  @Prop fontVp: number = 17;
  /** 行距（vp，行与行之间的距离），和字号/边距同一单位 */
  @Prop lineGap: number = 14;
  @Prop marginVp: number = 20;
  /** 段距（vp）：段落与段落之间，和行距独立 */
  @Prop paraGap: number = 10;
  /** 正文点击分区模式：0=经典九宫格 1=左侧回翻 */
  @Prop tapMode: number = 0;

  // ---- 向上请求 ----
  /**
   * 菜单要向页面请求的动作。
   *
   * 打包成一个对象，而不是 17 个散落的回调参数：
   * 阅读页的 @Builder 里就不用堆 17 段 lambda，只传一个对象。
   */
  actions: SheetActions = new SheetActions();

  private bg(): string {
    return ReaderTheme.sheetBg(this.themeIdx);
  }

  private fg(): string {
    return ReaderTheme.body(this.themeIdx);
  }

  private sub(): string {
    return ReaderTheme.sub(this.themeIdx);
  }

  private accent(): string {
    return ReaderTheme.accent(this.themeIdx);
  }

  private hair(): string {
    return ReaderTheme.hairline(this.themeIdx);
  }

  private onAccent(): string {
    return ReaderTheme.onAccent(this.themeIdx);
  }

  /**
   * 顶部右侧的紧凑章号：显示正文标题里的实际章号（如「240/600」）。
   * 解析不到就不显示，不再用目录行号冒充。
   */
  private headNoText(): string {
    return ChapterProgress.head(ChapterNo.parse(this.chapterTitle), this.lastChapterNo);
  }

  private timerText(): string {
    if (this.timerMin === 0 || this.timerLeft <= 0) {
      return '定时关闭';
    }
    const m: number = Math.floor(this.timerLeft / 60);
    const s: number = this.timerLeft % 60;
    return '剩 ' + m + ':' + (s < 10 ? '0' : '') + s;
  }

  /** 顶部两个入口按钮。选中态填充，未选中描边 */
  @Builder
  entryBtn(label: string, target: number) {
    Text(label)
      .fontSize(14)
      .fontWeight(this.panel === target ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.panel === target ? this.onAccent() : this.fg())
      .height(40)
      .layoutWeight(1)
      .textAlign(TextAlign.Center)
      .backgroundColor(this.panel === target ? this.accent() : '#00000000')
      .borderRadius(20)
      .border({ width: this.panel === target ? 0 : 1, color: this.hair() })
      .onClick(() => { this.actions.onPanel(target); })
  }

  /** 一级动作按钮（目录）：没有面板，点了就走 */
  @Builder
  actionBtn(label: string, onTap: () => void) {
    Text(label)
      .fontSize(14)
      .fontColor(this.fg())
      .height(40)
      .layoutWeight(1)
      .textAlign(TextAlign.Center)
      .borderRadius(20)
      .border({ width: 1, color: this.hair() })
      .onClick(onTap)
  }

  /**
   * 夜间快捷：深空时按钮填充（表示已开），点一下在「深空 ↔ 上次浅色」之间切。
   *
   * 这是用户复核 P1-8 的直接修复：以前要「菜单 → 字体与布局 → 主题 → 深空」3 次点击，
   * 现在一级一步到位。状态读 this.themeIdx（@Builder 参数值传递坑，见文件头）。
   */
  @Builder
  nightBtn() {
    Text(this.themeIdx === 2 ? '日间' : '夜间')
      .fontSize(14)
      .fontWeight(this.themeIdx === 2 ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.themeIdx === 2 ? this.onAccent() : this.fg())
      .height(40)
      .layoutWeight(1)
      .textAlign(TextAlign.Center)
      .backgroundColor(this.themeIdx === 2 ? this.accent() : '#00000000')
      .borderRadius(20)
      .border({ width: this.themeIdx === 2 ? 0 : 1, color: this.hair() })
      .onClick(() => { this.actions.onToggleNight(); })
  }

  /** 次级面板按钮（朗读）：选中态填充 */
  @Builder
  smallPanelBtn(label: string, target: number) {
    Text(label)
      .fontSize(13)
      .fontColor(this.panel === target ? this.onAccent() : this.sub())
      .height(34)
      .layoutWeight(1)
      .textAlign(TextAlign.Center)
      .borderRadius(17)
      .backgroundColor(this.panel === target ? this.accent() : '#00000000')
      .onClick(() => { this.actions.onPanel(target); })
  }

  /** 次级动作按钮（换源 / 详情） */
  @Builder
  smallBtn(label: string, onTap: () => void) {
    Text(label)
      .fontSize(13)
      .fontColor(this.sub())
      .height(34)
      .layoutWeight(1)
      .textAlign(TextAlign.Center)
      .borderRadius(17)
      .onClick(onTap)
  }

  /** 「⋯」维护类：展开「刷新本章 / 缓存章节」 */
  @Builder
  moreBtn() {
    Text('⋯')
      .fontSize(16)
      .fontColor(this.panel === PANEL_MORE ? this.onAccent() : this.sub())
      .height(34)
      .width(44)
      .textAlign(TextAlign.Center)
      .borderRadius(17)
      .backgroundColor(this.panel === PANEL_MORE ? this.accent() : '#00000000')
      .onClick(() => { this.actions.onPanel(PANEL_MORE); })
  }

  build() {
    Column({ space: 10 }) {
      // ---- 顶部信息行 ----
      // ‹ 收小一号：它只是「退出阅读页」，不该抢章名的视觉重量。
      // 但热区必须够大：视觉 22px 箭头放在 44×44 的可点区里（V4）。
      Row() {
        // 「退出」给文字，不再只是一个箭头：用户原话「找不到退出」。
        // 视觉 13px，热区仍是 44 高（V4）。
        Text('‹ 退出')
          .fontSize(13)
          .fontColor(this.sub())
          .width(64)
          .height(44)
          .textAlign(TextAlign.Center)
          .borderRadius(22)
          .stateStyles({
            pressed: {
              .opacity(0.5)
            }
          })
          .onClick(() => { this.actions.onBack(); })

        Text(this.chapterTitle.length > 0 ? this.chapterTitle : '未加载')
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.fg())
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
          .margin({ left: 6, right: 8 })

        Text(this.headNoText())
          .fontSize(12)
          .fontColor(this.sub())
      }
      .width('100%')

      // ---- 章节切换 + 当前页码（并成一行）----
      // 翻章比翻页更高频，但翻页已经有「点正文左右两侧」了，不必再占两个按钮；
      // 这里只做章节粒度，且放在标题正下方——用户的第一直觉就是「标题附近换章」。
      // 页码原来在底部单开一行，现在夹在两个章节按钮中间：
      // 「我在第几页 / 两边能去哪」是一组信息，不该拆到两个地方。
      Row() {
        Text('‹ 上一章')
          .fontSize(13)
          .fontColor(this.chapterIndex > 0 ? this.fg() : this.sub())
          .height(34)
          .padding({ left: 14, right: 14 })
          .textAlign(TextAlign.Center)
          .borderRadius(17)
          .border({ width: 1, color: this.hair() })
          .onClick(() => {
            if (this.chapterIndex > 0) {
              this.actions.onPrevChapter();
            }
          })

        Blank()

        Text(this.pageCount > 1
          ? ('第 ' + (this.pageIndex + 1) + ' / ' + this.pageCount + ' 页')
          : '本页')
          .fontSize(12)
          .fontColor(this.sub())

        Blank()

        Text('下一章 ›')
          .fontSize(13)
          .fontColor(this.chapterIndex < this.chapterCount - 1 ? this.fg() : this.sub())
          .height(34)
          .padding({ left: 14, right: 14 })
          .textAlign(TextAlign.Center)
          .borderRadius(17)
          .border({ width: 1, color: this.hair() })
          .onClick(() => {
            if (this.chapterIndex < this.chapterCount - 1) {
              this.actions.onNextChapter();
            }
          })
      }
      .width('100%')

      // ---- 点按提示 ----
      // 说的是「怎么翻页」，所以跟章节导航放一起，
      // 别和底部的工具区混在一起（那行以前在工具区上方，看着像工具的说明）。
      // 文案跟着「翻页区」模式走，否则开了左侧回翻提示还在讲九宫格。
      Text(this.tapMode === 0 ? '左中上一页 · 中间菜单 · 其余下一页' : '左侧回翻 · 中间菜单 · 右侧下一页')
        .fontSize(11)
        .fontColor(this.sub())
        .width('100%')
        .textAlign(TextAlign.Center)

      // ---- 一级主操作（高频）：目录 / 夜间 / 字体与布局 ----
      // 「夜间」是动作（深空 ↔ 上次浅色），不是面板；深空时按钮填充表示已开。
      Row({ space: 10 }) {
        this.actionBtn('目录', (): void => { this.actions.onOpenToc(); })
        this.nightBtn()
        this.entryBtn('字体与布局', PANEL_LAYOUT)
      }
      .width('100%')

      // ---- 次级动作：朗读 / 换源 / 详情 / 更多 ----
      // 朗读对只看文字的人是低频，降为次级；换源/详情同理。
      // 刷新本章 / 缓存章节是维护类，收进「⋯」。
      Row({ space: 4 }) {
        this.smallPanelBtn('朗读', PANEL_SPEAK)
        this.smallBtn('换源', (): void => { this.actions.onChangeSource(); })
        this.smallBtn('详情', (): void => { this.actions.onOpenDetail(); })
        this.moreBtn()
      }
      .width('100%')

      // ---- 朗读面板 ----
      if (this.panel === PANEL_SPEAK) {
        Column({ space: 10 }) {
          Row({ space: 10 }) {
            // 三态：未朗读「朗读本页」/ 朗读中「暂停」/ 暂停中「继续朗读」
            Text(this.paused ? '继续朗读' : (this.speaking ? '暂停' : '朗读本页'))
              .fontSize(14)
              .fontColor(this.speaking || this.paused ? this.onAccent() : this.accent())
              .layoutWeight(1)
              .height(38)
              .textAlign(TextAlign.Center)
              .backgroundColor(this.speaking || this.paused ? this.accent() : '#00000000')
              .borderRadius(19)
              .border({ width: this.speaking || this.paused ? 0 : 1, color: this.accent() })
              .onClick(() => { this.actions.onSpeakToggle(); })

            if (this.speaking || this.paused) {
              Text('停止')
                .fontSize(14)
                .fontColor(this.sub())
                .width(64)
                .height(38)
                .textAlign(TextAlign.Center)
                .borderRadius(19)
                .border({ width: 1, color: this.hair() })
                .onClick(() => { this.actions.onSpeakStop(); })
            }
          }
          .width('100%')

          Row() {
            Text('语速').fontSize(11).fontColor(this.sub())

            Text('−')
              .fontSize(17)
              .fontColor(this.speed <= 0.5 ? this.sub() : this.fg())
              .width(30).height(30)
              // 视觉 30，热区 40（V4）
              .responseRegion({ x: -5, y: -5, width: 40, height: 40 })
              .textAlign(TextAlign.Center)
              .borderRadius(15)
              .border({ width: 1, color: this.hair() })
              .margin({ left: 10 })
              .onClick(() => {
                if (this.speed > 0.5) {
                  this.actions.onSpeed(-0.1);
                }
              })

            Text(ReaderPrefs.speedText(this.speed))
              .fontSize(13)
              .fontColor(this.fg())
              .width(46)
              .textAlign(TextAlign.Center)

            Text('+')
              .fontSize(17)
              .fontColor(this.speed >= 2.0 ? this.sub() : this.fg())
              .width(30).height(30)
              // 视觉 30，热区 40（V4）
              .responseRegion({ x: -5, y: -5, width: 40, height: 40 })
              .textAlign(TextAlign.Center)
              .borderRadius(15)
              .border({ width: 1, color: this.hair() })
              .onClick(() => {
                if (this.speed < 2.0) {
                  this.actions.onSpeed(0.1);
                }
              })

            if (this.speaking || this.paused) {
              Text(this.paraCount > 0
                ? ('第 ' + Math.min(this.paraIndex + 1, this.paraCount) + '/' + this.paraCount + ' 段')
                : ('本页 ' + Math.round(Math.min(1, Math.max(0, this.ttsProgress)) * 100) + '%'))
                .fontSize(11)
                .fontColor(this.sub())
                .margin({ left: 10 })
            }

            Blank()

            Text(this.timerText())
              .fontSize(12)
              .fontColor(this.timerMin > 0 ? this.onAccent() : this.sub())
              .height(40)
              .padding({ left: 14, right: 14 })
              .textAlign(TextAlign.Center)
              .backgroundColor(this.timerMin > 0 ? this.accent() : '#00000000')
              .borderRadius(20)
              .border({ width: this.timerMin > 0 ? 0 : 1, color: this.hair() })
              .stateStyles({
                pressed: {
                  .opacity(0.55)
                }
              })
              .onClick(() => { this.actions.onTimer(); })
          }
          .width('100%')
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 12, bottom: 12 })
        .backgroundColor(this.themeIdx === 2 ? '#00000000' : '#00000006')
        .borderRadius(12)
        .border({ width: 1, color: this.hair() })
      }

      // ---- 字体与布局面板 ----
      // 改的数值直接作用在**下面那页正文**上，所以不需要额外预览块。
      //
      // 2026-10-19 紧凑化：原来 4 个步进行竖排（每行 36vp + 12 间距）+ 主题行，
      // 面板高 240vp，弹窗一开就顶到半个屏幕，正文几乎看不见。
      // 现在 2×2 排布 + 28vp 行高 + 主题横排，整体约 120vp。
      if (this.panel === PANEL_LAYOUT) {
        Column({ space: 8 }) {
          Row({ space: 12 }) {
            Column() {
              StepperRow({
                label: '字号',
                valueText: String(this.fontVp),
                canMinus: this.fontVp > FONT_MIN,
                canPlus: this.fontVp < FONT_MAX,
                themeIdx: this.themeIdx,
                compact: true,
                onMinus: (): void => { this.actions.onFont(-1); },
                onPlus: (): void => { this.actions.onFont(1); }
              })
            }
            .layoutWeight(1)

            Column() {
              StepperRow({
                label: '行距',
                valueText: String(this.lineGap),
                canMinus: this.lineGap > LINE_MIN,
                canPlus: this.lineGap < LINE_MAX,
                themeIdx: this.themeIdx,
                compact: true,
                onMinus: (): void => { this.actions.onLine(-LINE_STEP); },
                onPlus: (): void => { this.actions.onLine(LINE_STEP); }
              })
            }
            .layoutWeight(1)
          }
          .width('100%')

          Row({ space: 12 }) {
            Column() {
              StepperRow({
                label: '段距',
                valueText: String(this.paraGap),
                canMinus: this.paraGap > PARA_MIN,
                canPlus: this.paraGap < PARA_MAX,
                themeIdx: this.themeIdx,
                compact: true,
                onMinus: (): void => { this.actions.onPara(-PARA_STEP); },
                onPlus: (): void => { this.actions.onPara(PARA_STEP); }
              })
            }
            .layoutWeight(1)

            Column() {
              StepperRow({
                label: '边距',
                valueText: String(this.marginVp),
                canMinus: this.marginVp > MARGIN_MIN,
                canPlus: this.marginVp < MARGIN_MAX,
                themeIdx: this.themeIdx,
                compact: true,
                onMinus: (): void => { this.actions.onMargin(-4); },
                onPlus: (): void => { this.actions.onMargin(4); }
              })
            }
            .layoutWeight(1)
          }
          .width('100%')

          // 主题横排：色点 22 + 名字 9px，一行高 26vp。
          // 不用「圆点在上、名字在下」的竖排——那样单这一行就要 39vp。
          Row() {
            Text('主题')
              .fontSize(11)
              .fontColor(this.sub())
              .width(30)

            Row({ space: 12 }) {
              ForEach([0, 1, 2, 3], (i: number) => {
                Row({ space: 4 }) {
                  Stack() {
                    Circle()
                      .width(22).height(22)
                      .fill(ReaderTheme.SWATCH[i])
                      .stroke(i === 2 ? '#3A3A3C' : '#D8D4CC')
                      .strokeWidth(1)
                    if (this.themeIdx === i) {
                      Circle()
                        .width(28).height(28)
                        .fill('#00000000')
                        .stroke(this.accent())
                        .strokeWidth(2)
                    }
                  }
                  .width(28).height(28)

                  Text(ReaderTheme.NAMES[i])
                    .fontSize(11)
                    .fontColor(this.themeIdx === i ? this.accent() : this.sub())
                }
                .onClick(() => { this.actions.onTheme(i); })
              }, (i: number) => 'thm' + i)
            }
            .layoutWeight(1)
          }
          .width('100%')
          .height(28)

          // 翻页区：点正文哪个位置回上一页。
          // 「九宫格」=只有左中回翻（防误触）；「左侧回翻」=整个左列回翻（合翻书心智）。
          // 读的是 this.tapMode，不是值传参（@Builder 值传递坑，见文件头）。
          Row() {
            Text('翻页区')
              .fontSize(11)
              .fontColor(this.sub())
              .width(30)

            Row({ space: 8 }) {
              ForEach([0, 1], (i: number) => {
                Text(TAP_MODE_NAMES[i])
                  .fontSize(11)
                  .fontColor(this.tapMode === i ? this.onAccent() : this.sub())
                  .height(24)
                  .padding({ left: 10, right: 10 })
                  .borderRadius(12)
                  .backgroundColor(this.tapMode === i ? this.accent() : '#00000000')
                  .border({ width: this.tapMode === i ? 0 : 1, color: this.hair() })
                  .onClick(() => { this.actions.onTapMode(i); })
              }, (i: number) => 'tap' + i)
            }
            .layoutWeight(1)
          }
          .width('100%')
          .height(28)
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 8, bottom: 8 })
        .backgroundColor(this.themeIdx === 2 ? '#00000000' : '#00000006')
        .borderRadius(12)
        .border({ width: 1, color: this.hair() })
      }

      // ---- 更多（维护类）：刷新本章 / 缓存章节 ----
      // 这两个会重抓网络 / 批量写缓存，误触代价大，收进「⋯」不占一级。
      if (this.panel === PANEL_MORE) {
        Row({ space: 10 }) {
          this.actionBtn('刷新本章', (): void => { this.actions.onRefreshChapter(); })
          this.actionBtn('缓存章节', (): void => { this.actions.onCacheChapter(); })
        }
        .width('100%')
      }
    }
    .width('100%')
    // 阔折叠/平板上弹窗会被拉到 800vp，控件全散开；限宽后居中更像一个面板
    .constraintSize({ maxWidth: SHEET_MAX_W })
    // 底部留出手势条的高度：sheet 是 FIT_CONTENT，内容贴到底会被小横条压住
    .padding({ left: 20, right: 20, top: 6, bottom: 24 })
    .backgroundColor(this.bg())
  }
}
