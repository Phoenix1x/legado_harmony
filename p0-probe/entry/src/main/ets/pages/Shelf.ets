/**
 * 书架页。
 *
 * ## 本次改造
 *
 * 1. **点书进详情页**，不再直接跳阅读页。
 *    直接跳阅读页的问题：用户看不到简介、不知道自己读到第几章、
 *    也没法删书/刷新目录/跳章。详情页是必须的中转。
 *
 * 2. **长按菜单**：删除 / 刷新目录 / 清缓存。
 *
 * 3. 视觉：白底卡片 + 1 vp 细线描边（去掉了阴影堆叠），
 *    封面 76×104 并支持真实图（失败退化成首字色块），
 *    进度改成卡片底部一条 3 vp 细进度条 + 文字。
 *
 * 引擎不在这里初始化：书架只读本地库，不需要 V8（省掉 600ms 启动成本）。
 */

import {router} from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Db } from 'appcore';
import { ShelfBook } from 'appcore';
import { BookService } from 'appcore';
import { ContentCache } from 'appcore';
import { JsEngine } from 'appcore';
import { ENABLE_PROBE } from 'BuildProfile';
import { AppTheme } from 'appcore';
import { ChapterProgress } from 'appcore';
import {
  darkSignal, insetBottomSignal, insetTopSignal, SignalListener, UiSnapshot, winWpxSignal
} from 'appcore';
import { Layout, SHELF_GAP } from 'appcore';
import { AppButton, BTN_TEXT } from 'appcore';
import { EmptyState, SkeletonList } from 'appcore';
import { NoticeBar, NOTICE_INFO, NOTICE_OK, NOTICE_ERR } from 'appcore';
import { TopBar, TOP_LARGE } from 'appcore';
import { ConfirmDialog } from 'appcore';
import { ThemeSync } from 'appcore';

const DOMAIN: number = 0x0F0F;

@Entry
@Component
struct Shelf {
  @State ui: UiSnapshot = new UiSnapshot();
  @State books: ShelfBook[] = [];
  @State loading: boolean = true;
  @State errMsg: string = '';
  @State notice: string = '';
  @State noticeType: string = NOTICE_INFO;
  /** 删书确认弹层 */
  @State showDelete: boolean = false;
  @State deleteName: string = '';
  private deleteId: number = 0;
  /** 封面加载失败的书 id 集合（失败就固定用首字色块，避免反复重试） */
  @State coverFailed: string = '';
  /** 书架内找书：本地过滤，不联网 */
  @State filtering: boolean = false;
  @State keyword: string = '';
  /** 深色模式：0=跟随系统 1=开 2=关（真值在 ThemeSync，界面态跟着它走） */
  @State darkMode: number = 0;

  private onDark: SignalListener<boolean> = (v: boolean): void => { this.ui.dark = v; };
  private onInTop: SignalListener<number> = (v: number): void => { this.ui.insetTop = v; };
  private onInBot: SignalListener<number> = (v: number): void => { this.ui.insetBottom = v; };
  private onWinW: SignalListener<number> = (v: number): void => { this.ui.winWpx = v; };

  /** 窗口宽度（vp）。拿不到就用竖屏手机的经验值兜底 */
  /**
   * 书架网格的**可用宽度**（vp）：窗口宽 - 左右内边距。
   *
   * 列数按它算，所以必须是扣掉内边距之后的净宽，
   * 否则列数会按整屏宽算，卡片就会挤出去。
   */
  private shelfAvailW(): number {
    return this.winW() - Layout.pagePad(this.winW()) * 2;
  }

  /** 书架列数。按可用宽推导，**不写死**。 */
  private cols(): number {
    return Layout.shelfCols(this.shelfAvailW());
  }

  /** 单张卡片的宽度（vp） */
  private cellW(): number {
    return Layout.shelfItemW(this.shelfAvailW());
  }

  /**
   * 卡片走「竖排封面网格」还是「横排行卡」。
   *
   * - **1 列**（手机竖屏，窗口 ~317vp）：横排。封面在左、文字在右，
   *   一行就装得下，是最省垂直空间的样子。
   * - **≥2 列**（展开态 / 平板）：竖排。横排在宽卡片里会让封面只占
   *   左边一小条，右边空一大片——那正是「展开态布局异常」的成因。
   *
   * 判据只看**列数**（列数本身又是按宽度算的），所以是纯宽度自适应，
   * 没有写死的「几列用哪种」。
   */
  private isGrid(): boolean {
    return this.cols() >= 2;
  }

  /**
   * 封面宽度（vp）。
   *
   * 横排：固定 76vp（手机尺寸）。
   * 竖排：随格宽连续变化（`Layout.shelfCoverW`），封顶 200vp 后居中。
   */
  private coverW(): number {
    if (!this.isGrid()) {
      return 76;
    }
    return Layout.shelfCoverW(this.cellW() - 24);
  }

  /** 封面高度（vp）。横排固定 104vp；竖排按宽高比推。 */
  private coverH(): number {
    if (!this.isGrid()) {
      return 104;
    }
    return Layout.shelfCoverH(this.cellW() - 24);
  }

  private winW(): number {
    return this.ui.winWpx > 0 ? px2vp(this.ui.winWpx) : 360;
  }

  aboutToAppear(): void {
    hilog.info(DOMAIN, 'Shelf', 'aboutToAppear');
    darkSignal.bind(this.onDark);
    insetTopSignal.bind(this.onInTop);
    insetBottomSignal.bind(this.onInBot);
    winWpxSignal.bind(this.onWinW);
    this.darkMode = ThemeSync.darkMode();
    this.reload();
    // 首屏画完再预热书源引擎（读 rules.js + 起 Worker，实测 0.6~1.5 秒）。
    //
    // 为什么不在 aboutToAppear 里直接 init：那会和书架首屏抢主线程，
    // 进 App 先白一下。放到 600ms 之后，用户还在看书架，引擎已经就绪，
    // 点「搜索」时不用再等启动（以前是「点下去先愣一两秒」）。
    // warmup 幂等；搜索页/换源页自己也会 init 兜底。
    setTimeout((): void => {
      const ctx = getContext(this) as common.UIAbilityContext;
      JsEngine.get().warmup(ctx);
    }, 600);
  }

  aboutToDisappear(): void {
    darkSignal.unbind(this.onDark);
    insetTopSignal.unbind(this.onInTop);
    insetBottomSignal.unbind(this.onInBot);
    winWpxSignal.unbind(this.onWinW);
  }

  onPageShow(): void {
    // 从阅读页返回时刷新进度
    this.reload();
    this.darkMode = ThemeSync.darkMode();
  }

  /**
   * 深色模式三态（用户复核 P1-8）。
   *
   * 以前只有一个「跟随系统深色」开关：系统是浅色时，用户想强制变暗只能进阅读页改主题。
   * 现在书架「⋯」里直接给「跟随系统 / 开 / 关」。
   */
  private setDarkMode(mode: number): void {
    this.darkMode = mode;
    ThemeSync.setDarkMode(mode);
  }

  /**
   * 「⋯」更多菜单。
   *
   * 「验证台」只在带探针模块的构建里出现（debug product）。release product 不打包
   * probe feature HAP，编译期由 buildProfileFields 的 ENABLE_PROBE 置 false。
   */
  private overflowMenu(): MenuElement[] {
    const items: MenuElement[] = [];
    items.push({
      value: '备份与恢复',
      action: (): void => { router.pushUrl({ url: 'pages/Backup' }); }
    });
    if (ENABLE_PROBE) {
      items.push({
        value: '验证台',
        action: (): void => { this.openProbe(); }
      });
    }
    // 深色模式三态：勾选当前项。以前只有「跟随系统」，系统是浅色时切不了深色。
    items.push({
      value: (this.darkMode === 0 ? '✓ ' : '    ') + '深色模式：跟随系统',
      action: (): void => { this.setDarkMode(0); }
    });
    items.push({
      value: (this.darkMode === 1 ? '✓ ' : '    ') + '深色模式：开（深空）',
      action: (): void => { this.setDarkMode(1); }
    });
    items.push({
      value: (this.darkMode === 2 ? '✓ ' : '    ') + '深色模式：关',
      action: (): void => { this.setDarkMode(2); }
    });
    return items;
  }

  /**
   * 打开探针台。
   *
   * 探针台是**独立 Ability**（`probe/ProbeAbility.ets`），有自己的窗口与代码域，
   * 所以走 `startAbility` 而不是 `router.pushUrl`。
   */
  private openProbe(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    ctx.startAbility({
      bundleName: ctx.abilityInfo.bundleName,
      abilityName: 'ProbeAbility'
    }).catch((e: Error): void => {
      hilog.error(DOMAIN, 'Shelf', '打开探针台失败: %{public}s', e.message);
    });
  }


  /** 打开/关闭书架内找书 */
  private toggleFilter(): void {
    this.filtering = !this.filtering;
    if (!this.filtering) {
      this.keyword = '';
    }
  }

  /** 书架内找书：按书名/作者本地过滤 */
  private visibleBooks(): ShelfBook[] {
    const k: string = this.keyword.trim().toLowerCase();
    if (k.length === 0) {
      return this.books;
    }
    return this.books.filter((b: ShelfBook) => {
      const name: string = (b.name === undefined || b.name === null) ? '' : b.name;
      const author: string = (b.author === undefined || b.author === null) ? '' : b.author;
      return name.toLowerCase().includes(k) || author.toLowerCase().includes(k);
    });
  }

  async reload(): Promise<void> {
    this.errMsg = '';
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      await Db.get().init(ctx);
      const list: ShelfBook[] = await BookService.listShelf();
      // 先清空再赋值：确保 @State 一定感知到变化
      this.books = [];
      this.books = list;
    } catch (e) {
      this.errMsg = '加载失败: ' + (e as Error).message;
      hilog.error(DOMAIN, 'Shelf', 'reload 失败: %{public}s', (e as Error).message);
    }
    this.loading = false;
  }

  private openBook(b: ShelfBook): void {
    router.pushUrl({
      url: 'pages/BookDetail',
      params: { bookId: b.id, sourceId: b.sourceId }
    });
  }

  private isCoverFailed(id: number): boolean {
    return this.coverFailed.indexOf('|' + id + '|') >= 0;
  }

  private markCoverFailed(id: number): void {
    if (!this.isCoverFailed(id)) {
      this.coverFailed = this.coverFailed + '|' + id + '|';
    }
  }

  private async refreshTocOf(b: ShelfBook): Promise<void> {
    this.notice = '正在刷新《' + b.name + '》的目录…';
    this.noticeType = NOTICE_INFO;
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      await JsEngine.get().init(ctx);
      const src = await BookService.getSource(b.sourceId);
      if (src === undefined) {
        throw new Error('书源已删除');
      }
      const n: number = await BookService.refreshToc(src, b.id);
      this.notice = '《' + b.name + '》目录已更新：' + n + ' 章';
      this.noticeType = NOTICE_OK;
      await this.reload();
    } catch (e) {
      this.notice = '刷新失败: ' + (e as Error).message;
      this.noticeType = NOTICE_ERR;
    }
  }

  private confirmDelete(b: ShelfBook): void {
    this.deleteId = b.id;
    this.deleteName = b.name;
    this.showDelete = true;
  }

  private doDelete(): void {
    const id: number = this.deleteId;
    const name: string = this.deleteName;
    BookService.deleteBook(id).then(() => {
      this.notice = '已移除《' + name + '》';
      this.noticeType = NOTICE_OK;
      this.reload();
    }).catch((e: Object) => {
      this.notice = '移除失败: ' + (e as Error).message;
      this.noticeType = NOTICE_ERR;
    });
  }

  /** 删书确认。用 bindContentCover 弹，不占布局流（V8：与备份页同一套对话框） */
  @Builder
  deleteDialog() {
    ConfirmDialog({
      title: '移除《' + this.deleteName + '》',
      message: '会同时删除目录、阅读进度和已缓存的正文。书源本身不受影响。',
      confirmLabel: '移除',
      danger: true,
      onCancel: (): void => { this.showDelete = false; },
      onConfirm: (): void => {
        this.showDelete = false;
        this.doDelete();
      }
    })
  }

  private progressPct(b: ShelfBook): number {
    if (b.totalChapter <= 0) return 0;
    // 有实际章号按章号算；没有就退回目录位置（章名解析失败的老书）
    const fallback: number = (b.chapterIndex + 1) / b.totalChapter;
    return ChapterProgress.ratio(b.readChapterNo, b.lastChapterNo, fallback);
  }

  /** 书架进度文案。口径与详情页一致（`common/ChapterProgress`）：用实际章号 */
  private progressText(b: ShelfBook): string {
    if (b.totalChapter <= 0) return '目录未加载';
    const line: string = ChapterProgress.line(b.readChapterName, b.readChapterNo, b.lastChapterNo);
    return line.length > 0 ? line : ('未开始 · 共 ' + b.totalChapter + ' 章');
  }

  /** 封面：有图且没失败过就显示图，否则退化成首字色块 */
  @Builder
  coverView(b: ShelfBook) {
    Stack() {
      if (b.coverUrl.length > 0 && !this.isCoverFailed(b.id)) {
        Image(b.coverUrl)
          .width('100%').height('100%')
          .objectFit(ImageFit.Cover)
          .onError(() => { this.markCoverFailed(b.id); })
      } else {
        Column() {
          Text(b.name.length > 0 ? b.name.substring(0, 1) : '书')
            .fontSize(24)
            .fontWeight(FontWeight.Bold)
            .fontColor('#FFFFFF')
        }
        .width('100%').height('100%')
        .justifyContent(FlexAlign.Center)
        .backgroundColor(AppTheme.ACCENT)
      }
    }
    .width(this.coverW()).height(this.coverH())
    .borderRadius(8)
    .clip(true)
    .backgroundColor(AppTheme.LINE)
  }

  /**
   * 横排行卡（单列时用）：封面在左，文字在右。
   *
   * 只在**一列**时出现——窄窗口里它是纵向最省空间的样子；
   * 一旦列数 ≥2，卡片变宽，横排会让封面只占左边一小条、右边空一大片，
   * 所以那时改走 `bookCard`（竖排封面网格）。
   */
  @Builder
  bookRow(b: ShelfBook) {
    Column() {
      Row() {
        this.coverView(b)

        Column({ space: 6 }) {
          // 书名 + 「⋯」：长按菜单是隐藏交互，很多人在书架上一辈子发现不了。
          // 这里给每张卡片一个**看得见**的入口，点它弹同一份菜单（含「从书架移除」）。
          Row() {
            Text(b.name)
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(AppTheme.TEXT)
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
              .textAlign(TextAlign.Start)

            Text('⋯')
              .fontSize(18)
              .fontColor(AppTheme.SUB)
              .width(30)
              .height(30)
              .textAlign(TextAlign.Center)
              .bindMenu(this.rowMenu(b))
          }
          .width('100%')
          .alignItems(VerticalAlign.Top)

          Text(b.author.length > 0 ? b.author : '佚名')
            .fontSize(12)
            .fontColor(AppTheme.SUB)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .textAlign(TextAlign.Start)

          Blank()

          Text(this.progressText(b))
            .fontSize(11)
            .fontColor(AppTheme.ACCENT)
            .width('100%')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .textAlign(TextAlign.Start)
        }
        .layoutWeight(1)
        .height(this.coverH())
        .margin({ left: 14 })
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)

      // 细进度条：比文字更直观地表示「读到哪了」
      Stack({ alignContent: Alignment.Start }) {
        Row()
          .width('100%').height(3)
          .backgroundColor(AppTheme.LINE)
          .borderRadius(2)
        Row()
          .width((this.progressPct(b) * 100) + '%')
          .height(3)
          .backgroundColor(AppTheme.ACCENT)
          .borderRadius(2)
      }
      .width('100%')
      .height(3)
      .margin({ top: 12 })
    }
    .width('100%')
    .padding(14)
    .backgroundColor(AppTheme.CARD)
    .borderRadius(AppTheme.R_CARD)
    .border({ width: 1, color: AppTheme.LINE })
  }

  /**
   * 竖排封面卡（多列时用）：封面在上，文字在下。
   *
   * ## 为什么换布局而不是「把横排拉宽」
   *
   * 横排在宽卡片里，封面只占左边 76vp，右边两三百 vp 全是空白——
   * 展开态看着就像「排版坏了」。竖排让封面**撑满格宽**（封顶 200vp 后居中），
   * 空白就没有了：格子越宽，封面越大，不是越大越空。
   *
   * 尺寸全部来自格宽（`Layout.shelfCoverW/H`），没有写死的封面尺寸。
   */
  @Builder
  bookCard(b: ShelfBook) {
    Column() {
      // 封面：封顶 200vp 后在格子里居中，多出来的宽度左右对称留白
      Row() {
        this.coverView(b)
      }
      .width('100%')
      .justifyContent(FlexAlign.Center)

      Row() {
        // 书名块固定高度（两行）：同一行里别的书名只有一行时，
        // 作者和进度条也会对齐，不会一张高一张矮。
        Column() {
          Text(b.name)
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(AppTheme.TEXT)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .textAlign(TextAlign.Start)
        }
        .layoutWeight(1)
        .height(40)
        .justifyContent(FlexAlign.Start)

        // 「⋯」：可见的删书入口（长按菜单是隐藏交互，很多人发现不了）
        Text('⋯')
          .fontSize(16)
          .fontColor(AppTheme.SUB)
          .width(26)
          .height(26)
          .textAlign(TextAlign.Center)
          .bindMenu(this.rowMenu(b))
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)
      .margin({ top: 8 })

      Text(b.author.length > 0 ? b.author : '佚名')
        .fontSize(11)
        .fontColor(AppTheme.SUB)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
        .textAlign(TextAlign.Start)

      // 细进度条：比文字更直观地表示「读到哪了」
      Stack({ alignContent: Alignment.Start }) {
        Row()
          .width('100%').height(3)
          .backgroundColor(AppTheme.LINE)
          .borderRadius(2)
        Row()
          .width((this.progressPct(b) * 100) + '%')
          .height(3)
          .backgroundColor(AppTheme.ACCENT)
          .borderRadius(2)
      }
      .width('100%')
      .height(3)
      .margin({ top: 8 })
    }
    .width('100%')
    .padding(12)
    .backgroundColor(AppTheme.CARD)
    .borderRadius(AppTheme.R_CARD)
    .border({ width: 1, color: AppTheme.LINE })
  }

  @Builder
  topTrailing() {
    // 书源入口。没有它，装好书源只能进「调试」跑探针——
    // 对外部用户等于没有入口（见 docs/legado-harmony-scope-locked.md §六·补）。
    Text('书源')
      .fontSize(12)
      .fontColor(AppTheme.ACCENT)
      .height(44)
      .padding({ left: 8, right: 6 })
      .textAlign(TextAlign.Center)
      .stateStyles({
        pressed: {
          .opacity(0.55)
        }
      })
      .onClick(() => { router.pushUrl({ url: 'pages/Sources' }); })

    // 书架内找书：只在本地过滤，不联网（与全局「搜索」是两件事）
    Text('找书')
      .fontSize(12)
      .fontColor(this.filtering ? AppTheme.ACCENT : AppTheme.SUB)
      .height(44)
      .padding({ left: 4, right: 6 })
      .textAlign(TextAlign.Center)
      .stateStyles({
        pressed: {
          .opacity(0.55)
        }
      })
      .onClick(() => {
        this.toggleFilter();
      })

    // 低频入口收进「⋯」：备份、验证台、深色模式。
    // 验证台启动页改成书架后只能从这里进，用最弱的文案避免抢注意力。
    Text('⋯')
      .fontSize(20)
      .fontColor(AppTheme.SUB)
      .width(44)
      .height(44)
      .textAlign(TextAlign.Center)
      .borderRadius(22)
      .stateStyles({
        pressed: {
          .opacity(0.55)
        }
      })
      .bindMenu(this.overflowMenu())

    AppButton({
      label: '+ 搜索',
      variant: BTN_TEXT,
      h: 34,
      fs: 14,
      w: 80,
      onTap: (): void => { router.pushUrl({ url: 'pages/Search' }); }
    })
  }

  /**
   * 页面主体。抽成 @Builder 是为了深浅色切换时整棵重建（见 build）。
   */
  @Builder
  pageBody() {
    Column() {
      // ---- 顶栏 ----
      TopBar({
        variant: TOP_LARGE,
        title: '书架',
        subtitle: this.books.length > 0 ? (this.books.length + ' 本') : '暂无藏书',
        padH: Layout.pagePad(this.winW()),
        bg: AppTheme.BG
      }) {
        this.topTrailing()
      }

      if (this.notice.length > 0) {
        NoticeBar({
          text: this.notice,
          type: this.noticeType,
          onDismiss: (): void => { this.notice = ''; }
        })
        .padding({
          left: Layout.pagePad(this.winW()),
          right: Layout.pagePad(this.winW()),
          bottom: 8
        })
      }

      // ---- 书架内找书（本地过滤，不联网）----
      if (this.filtering) {
        Row({ space: 8 }) {
          TextInput({ placeholder: '找书名或作者', text: this.keyword })
            .layoutWeight(1)
            .height(40)
            .fontSize(14)
            .fontColor(AppTheme.TEXT)
            .placeholderColor(AppTheme.FAINT)
            .backgroundColor(AppTheme.CARD)
            .borderRadius(10)
            .onChange((v: string) => { this.keyword = v; })
          Text('取消')
            .fontSize(13)
            .fontColor(AppTheme.ACCENT)
            .height(40)
            .padding({ left: 8, right: 8 })
            .textAlign(TextAlign.Center)
            .stateStyles({
              pressed: {
                .opacity(0.55)
              }
            })
            .onClick(() => {
              this.filtering = false;
              this.keyword = '';
            })
        }
        .width('100%')
        .padding({
          left: Layout.pagePad(this.winW()),
          right: Layout.pagePad(this.winW()),
          bottom: 10
        })
      }

      if (this.loading) {
        SkeletonList({ count: 5, withCover: true })
          .layoutWeight(1)
      } else if (this.errMsg.length > 0) {
        EmptyState({
          title: '书库打不开',
          desc: this.errMsg,
          actionLabel: '重试',
          isError: true,
          onAction: (): void => { this.loading = true; this.reload(); }
        })
          .layoutWeight(1)
      } else if (this.books.length === 0) {
        Column() {
          // 引导统一（I2）：原来指向「验证台跑业务闭环」这种内部术语，
          // 外部用户看不懂。正确路径是「书源 → 添加书源」。
          EmptyState({
            title: '书架还是空的',
            desc: '先去「书源」添加一个书源，再回「搜索」找书。',
            actionLabel: '去书源',
            secondLabel: '去搜索',
            onAction: (): void => { router.pushUrl({ url: 'pages/Sources' }); },
            onSecond: (): void => { router.pushUrl({ url: 'pages/Search' }); }
          })
        }
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.visibleBooks().length === 0) {
        Column() {
          EmptyState({
            title: '没找到匹配的书',
            desc: '书架里没有书名或作者含「' + this.keyword.trim() + '」的书。',
            actionLabel: '清除筛选',
            onAction: (): void => {
              this.filtering = false;
              this.keyword = '';
            }
          })
        }
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        // 宽屏/阔折叠：单列会被拉成一条长条，改成按宽度换列（1/2/3/… 列）。
        // 用 Scroll + Flex(wrap) 而不是 Grid：卡片高度随书名行数变化，
        // Grid 需要固定行高，Flex 能按内容自然排。
        //
        // 排布全由宽度推导：
        //   列数 = floor((可用宽 + 间隙) / (理想宽 + 间隙))   → Layout.shelfCols
        //   卡宽 = (可用宽 - (列数-1) × 间隙) / 列数          → Layout.shelfItemW
        // 每行刚好占满可用宽，间隙由「不是最后一列」那张卡的右外边距给出。
        Scroll() {
          Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
            ForEach(this.visibleBooks(), (b: ShelfBook, i: number) => {
              Column() {
                if (this.isGrid()) {
                  this.bookCard(b)
                } else {
                  this.bookRow(b)
                }
              }
              .width(Layout.shelfItemW(this.shelfAvailW()))
              .margin({
                bottom: AppTheme.GAP,
                // 每行最后一列不加右间隙，否则整行会宽出 12vp 把最后一张挤到下一行
                right: (i % this.cols()) === this.cols() - 1 ? 0 : SHELF_GAP
              })
              .onClick(() => { this.openBook(b); })
              .bindContextMenu(this.rowMenu(b), ResponseType.LongPress)
            }, (b: ShelfBook) => String(b.id) + '_' + b.chapterIndex + '_' + b.totalChapter
              + '_' + b.readChapterNo + '_' + b.lastChapterNo + '_' + b.readChapterName
              + '_' + this.isCoverFailed(b.id)
              // 布局模式进 key：横排 ↔ 竖排是**结构**不同，
              // ForEach 遇到同 key 的项只更新属性、不重建节点，
              // 不加这一段的话折叠展开后卡片会停留在旧布局上。
              + '_' + (this.isGrid() ? 'g' : 'r'))
          }
          .width('100%')
        }
        .layoutWeight(1)
        .width('100%')
        .align(Alignment.Top)
        .padding({
          left: Layout.pagePad(this.winW()),
          right: Layout.pagePad(this.winW()),
          bottom: 16
        })
        .scrollBar(BarState.Off)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(AppTheme.BG)
    // 沉浸式：背景铺满，内容避开状态栏与手势条
    .padding({ top: this.ui.insetTop, bottom: this.ui.insetBottom })
    .bindContentCover($$this.showDelete, this.deleteDialog)
  }


  /**
   * 深浅色切换时整棵重建。
   *
   * 为什么还要 if/else 双分支：ArkUI 是最小更新，只有**读过**
   * appDark 的节点才会更新；颜色藏在 AppTheme 的静态 getter 里，框架看不到依赖。
   * 用 if/else 让条件翻转一次，整棵子树重建，getter 重新求值。
   */
  build() {
    if (this.ui.dark) {
      this.pageBody()
    } else {
      this.pageBody()
    }
  }
  /** 长按菜单 */
  @Builder
  rowMenu(b: ShelfBook) {
    Column() {
      Text('继续阅读')
        .fontSize(14)
        .fontColor(AppTheme.TEXT)
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .onClick(() => { this.openBook(b); })
      Text('查看目录')
        .fontSize(14)
        .fontColor(AppTheme.TEXT)
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .onClick(() => {
          router.pushUrl({
            url: 'pages/Toc',
            params: {
              bookId: b.id, sourceId: b.sourceId,
              chapterIndex: b.chapterIndex, from: 'shelf'
            }
          });
        })
      Text('刷新目录')
        .fontSize(14)
        .fontColor(AppTheme.TEXT)
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .onClick(() => { this.refreshTocOf(b); })
      Text('从书架移除')
        .fontSize(14)
        .fontColor(AppTheme.DANGER)
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .onClick(() => { this.confirmDelete(b); })
    }
    .width(180)
    .padding({ top: 4, bottom: 4 })
    .backgroundColor(AppTheme.CARD)
    .borderRadius(12)
  }
}
