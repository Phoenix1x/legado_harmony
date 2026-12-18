/**
 * 书籍详情页。
 *
 * ## 为什么需要它
 *
 * 改造前「搜索结果 → 直接进阅读页」，用户看不到简介、不知道自己读到第几章、
 * 也没法删书或刷新目录。一本书 601 章却只能从第 1 章顺着看，等于目录功能不存在。
 *
 * 这个页面是书架和目录之间的枢纽：
 *   书架 → 详情 → 目录 → 阅读
 *
 * ## 数据从哪来
 *
 * **全部从本地库读，进页不联网**。加书架时已经抓过详情和目录了。
 * 只有点「刷新详情 / 刷新目录」才联网——这样进页是瞬时的，
 * 弱网下也不会卡在 loading。
 */

import { router } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Db } from 'appcore';
import { BookSource, Progress, ShelfBook } from 'appcore';
import { BookService } from 'appcore';
import { ContentCache } from 'appcore';
import { JsEngine } from 'appcore';
import { AppTheme } from 'appcore';
import { ChapterNo } from 'appcore';
import { ChapterIndex } from 'appcore';
import { ChapterProgress } from 'appcore';
import { NoticeBar, NOTICE_INFO, NOTICE_OK } from 'appcore';
import { TopBar, TOP_CENTER } from 'appcore';
import { CONTENT_MAX_W } from 'appcore';
import {
  darkSignal, insetBottomSignal, insetTopSignal, SignalListener, UiSnapshot
} from 'appcore';
import { AppButton, BTN_FILLED, BTN_OUTLINE, BTN_DANGER } from 'appcore';
import { EmptyState } from 'appcore';

const DOMAIN: number = 0x0F0F;
const TAG: string = 'BookDetail';

interface DetailParams {
  bookId: number;
  sourceId: number;
}

@Entry
@Component
struct BookDetail {
  @State ui: UiSnapshot = new UiSnapshot();
  @State book: ShelfBook | undefined = undefined;
  @State chapterCount: number = 0;
  @State readIndex: number = 0;
  /** 是否读到过（progress.updated_at > 0）。没读过时按钮显示「开始阅读」 */
  @State readStarted: boolean = false;
  /** 当前章的标题与标题里的实际章号（-1 = 该章没有章号，如「上架感言」） */
  @State readName: string = '';
  @State readNo: number = -1;
  /** 全书最后一章的实际章号。进度分母用它，不用目录总章数（含卷名会错位） */
  @State lastNo: number = -1;
  @State loading: boolean = true;
  @State busy: boolean = false;
  @State errMsg: string = '';
  @State notice: string = '';
  @State noticeType: string = NOTICE_INFO;
  @State introExpanded: boolean = false;
  /** 封面加载失败就退化成「首字色块」，不额外发请求 */
  @State coverFailed: boolean = false;

  private bookId: number = 0;
  private sourceId: number = 0;

  /** 沉浸式：状态栏 / 手势条高度（vp） */

  private onDark: SignalListener<boolean> = (v: boolean): void => { this.ui.dark = v; };
  private onInTop: SignalListener<number> = (v: number): void => { this.ui.insetTop = v; };
  private onInBot: SignalListener<number> = (v: number): void => { this.ui.insetBottom = v; };

  aboutToAppear(): void {
    darkSignal.bind(this.onDark);
    insetTopSignal.bind(this.onInTop);
    insetBottomSignal.bind(this.onInBot);
    const p = router.getParams() as DetailParams;
    if (p !== undefined && p !== null) {
      this.bookId = p.bookId;
      this.sourceId = p.sourceId;
    }
    this.boot();
  }

  aboutToDisappear(): void {
    darkSignal.unbind(this.onDark);
    insetTopSignal.unbind(this.onInTop);
    insetBottomSignal.unbind(this.onInBot);
  }

  /**
   * 回页时刷新：
   * - 从目录页回来 → 进度变了；
   * - 从换源页回来 → 连 source_id / 目录都变了，必须整页重读本地库，
   *   否则「继续阅读」会带着旧 sourceId 进阅读页，正文和目录对不上。
   */
  onPageShow(): void {
    if (!this.loading) {
      this.boot();
    }
  }

  async boot(): Promise<void> {
    this.loading = true;
    this.errMsg = '';
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      await Db.get().init(ctx);
      const b: ShelfBook | undefined = await BookService.getBook(this.bookId);
      if (b === undefined) {
        this.errMsg = '这本书不在书架里（可能已被删除）';
        this.loading = false;
        return;
      }
      this.book = b;
      this.bookId = b.id;
      this.sourceId = b.sourceId;
      await this.reloadProgress();
      this.loading = false;
    } catch (e) {
      this.errMsg = '打开失败: ' + (e as Error).message;
      this.loading = false;
    }
  }

  private async reloadProgress(): Promise<void> {
    try {
      const prog: Progress = await BookService.loadProgress(this.bookId);
      this.readStarted = prog.updatedAt > 0;
      this.readIndex = prog.updatedAt > 0 ? prog.chapterIndex : 0;
      const chapters = await BookService.loadChapters(this.bookId);
      this.chapterCount = chapters.length;
      // 历史进度可能越界（刷新目录后章数变少），先夹到合法范围再取章名
      if (this.readIndex < 0 || this.readIndex >= chapters.length) {
        this.readIndex = 0;
      }
      if (chapters.length > 0) {
        // 进度可能落在卷名/空标题上（旧版本把这类条目也当章节读过）。
        // 显示口径和阅读页保持一致：取它后面第一个可读章——用户点「继续阅读」
        // 时阅读页也会落到那一章，不能这边显示「读到：第一卷」、点进去却是第1章。
        const ci: ChapterIndex = ChapterIndex.build(chapters);
        let shown: number = this.readIndex;
        if (ci.readableOf(shown) < 0) {
          const r: number = ci.firstReadableAtOrAfter(shown);
          shown = r >= 0 ? ci.dbOf(r) : 0;
        }
        if (shown < 0 || shown >= chapters.length) {
          shown = 0;
        }
        // ⚠ 按 `Chapter.index`（DB 行号）查，不能直接 `chapters[shown]`：
        // `progress.chapter_index` 存的是 DB 行号，而数组下标**不一定**等于行号
        // （目录 idx 不保证从 0 连续，比如刷新目录后留下空洞）。
        // 直接当下标用时，读到第 250 章会显示成第 253 章。
        let pos: number = -1;
        for (let i = 0; i < chapters.length; i++) {
          if (chapters[i].index === shown) {
            pos = i;
            break;
          }
        }
        if (pos < 0) {
          pos = 0;
        }
        this.readName = chapters[pos].name;
        this.readNo = ChapterNo.parse(this.readName);
      } else {
        this.readName = '';
        this.readNo = -1;
      }
      // 分母 = 全书最后一章解析出的实际章号；末章是「番外」时往前找
      this.lastNo = ChapterNo.lastNo(chapters);
      const b = this.book;
      if (b !== undefined && b.totalChapter !== chapters.length) {
        // 库里 total_chapter 与真实章节数不一致时以真实为准（列表显示会用错）
        this.chapterCount = chapters.length;
      }
    } catch (e) {
      // 读进度失败不影响详情展示
    }
  }

  /**
   * 进度文案。
   *
   * 口径见 `common/ChapterProgress`：显示**章节标题里的实际章号**，
   * 不再用「目录行号 + 1」——目录里每夹一个卷名/公告，两套数字就错一格，
   * 用户会看到「详情页说第 300 章，正文标题写第 240 章」。
   */
  private progressText(): string {
    if (this.chapterCount === 0) {
      return '尚无目录';
    }
    if (!this.readStarted) {
      return '尚未开始 · 共 ' + this.chapterCount + ' 章';
    }
    const line: string = ChapterProgress.line(this.readName, this.readNo, this.lastNo);
    return line.length > 0 ? line : '已开始阅读';
  }

  /**
   * 主按钮文案。
   *
   * 继续阅读时带上**正文标题里的章名**——用户刚在阅读页看过这个标题，
   * 按名字认比按数字认可靠（数字口径不一致正是本次要修的问题）。
   */
  private primaryLabel(): string {
    if (this.chapterCount === 0) {
      return '拉取目录';
    }
    if (!this.readStarted) {
      return '开始阅读';
    }
    const name: string = this.readName;
    if (name.length === 0) {
      return '继续阅读';
    }
    // 按钮是单行 + ellipsis；先按 14 字截断，避免省略号把「继续阅读」吃掉
    const short: string = name.length > 14 ? (name.substring(0, 14) + '…') : name;
    return '继续阅读 · ' + short;
  }

  private openReader(index: number): void {
    router.pushUrl({
      url: 'pages/Reader',
      params: {
        bookId: this.bookId,
        sourceId: this.sourceId,
        chapterIndex: index
      }
    });
  }

  private openToc(): void {
    router.pushUrl({
      url: 'pages/Toc',
      params: {
        bookId: this.bookId,
        sourceId: this.sourceId,
        chapterIndex: this.readIndex,
        from: 'detail'
      }
    });
  }

  /** 换源：跳到候选页，选完回来 onPageShow 会把整页重读一遍 */
  private openChangeSource(): void {
    router.pushUrl({
      url: 'pages/ChangeSource',
      params: { bookId: this.bookId }
    });
  }

  private async onPrimary(): Promise<void> {
    if (this.chapterCount === 0) {
      await this.refreshToc();
      return;
    }
    this.openReader(this.readIndex);
  }

  /** 懒拿书源：详情页大部分操作不需要书源，避免无谓初始化 */
  private async ensureSource(): Promise<BookSource | undefined> {
    const s = await BookService.getSource(this.sourceId);
    return s;
  }

  async refreshInfo(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.notice = '正在刷新详情…';
    this.noticeType = NOTICE_INFO;
    this.errMsg = '';
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      await JsEngine.get().init(ctx);
      const src: BookSource | undefined = await this.ensureSource();
      if (src === undefined) {
        throw new Error('书源已被删除，无法刷新');
      }
      await BookService.refreshBookInfo(src, this.bookId);
      this.book = await BookService.getBook(this.bookId);
      this.notice = '详情已刷新';
      this.noticeType = NOTICE_OK;
    } catch (e) {
      this.notice = '';
      this.errMsg = '刷新详情失败: ' + (e as Error).message;
    }
    this.busy = false;
  }

  async refreshToc(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.notice = '正在刷新目录（可能要几秒）…';
    this.noticeType = NOTICE_INFO;
    this.errMsg = '';
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      await JsEngine.get().init(ctx);
      const src: BookSource | undefined = await this.ensureSource();
      if (src === undefined) {
        throw new Error('书源已被删除，无法刷新目录');
      }
      const n: number = await BookService.refreshToc(src, this.bookId);
      await this.reloadProgress();
      this.notice = '目录已刷新：' + n + ' 章';
      this.noticeType = NOTICE_OK;
      hilog.info(DOMAIN, TAG, '目录刷新 %{public}d 章', n);
    } catch (e) {
      this.notice = '';
      this.errMsg = '刷新目录失败: ' + (e as Error).message;
    }
    this.busy = false;
  }

  /** 删书：连带章节、进度、正文缓存一起清掉 */
  private confirmDelete(): void {
    AlertDialog.show({
      title: '从书架移除',
      message: '会同时删除这本书的目录、阅读进度和已缓存的正文。书源本身不受影响。',
      autoCancel: true,
      primaryButton: {
        value: '取消',
        action: (): void => {}
      },
      secondaryButton: {
        value: '移除',
        fontColor: AppTheme.DANGER,
        action: (): void => { this.doDelete(); }
      }
    });
  }

  private async doDelete(): Promise<void> {
    try {
      await BookService.deleteBook(this.bookId);
      // 详情页是从书架进来的，删完直接回书架
      router.back();
    } catch (e) {
      this.errMsg = '删除失败: ' + (e as Error).message;
    }
  }

  /** 封面：网络图失败就退化成首字色块，绝不出现破图 */
  @Builder
  coverView() {
    Stack() {
      if (this.book !== undefined && this.book.coverUrl.length > 0 && !this.coverFailed) {
        Image(this.book.coverUrl)
          .width('100%')
          .height('100%')
          .objectFit(ImageFit.Cover)
          .onError(() => { this.coverFailed = true; })
      } else {
        Column() {
          Text(this.book !== undefined && this.book.name.length > 0
            ? this.book.name.substring(0, 1) : '书')
            .fontSize(40)
            .fontWeight(FontWeight.Bold)
            .fontColor('#FFFFFF')
          Text('暂无封面')
            .fontSize(11)
            .fontColor('#FFFFFFCC')
            .margin({ top: 4 })
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .backgroundColor(AppTheme.ACCENT)
      }
    }
    .width(112)
    .height(156)
    .borderRadius(10)
    .clip(true)
    .backgroundColor(AppTheme.LINE)
  }

  @Builder
  topTrailing() {
    Text('⋯')
      .fontSize(20)
      .fontColor(AppTheme.TEXT)
      .width(44)
      .height(44)
      .textAlign(TextAlign.Center)
      .borderRadius(22)
      .stateStyles({
        pressed: {
          .opacity(0.55)
        }
      })
      .bindMenu([
        {
          value: '刷新详情',
          action: (): void => { this.refreshInfo(); }
        },
        {
          value: '刷新目录',
          action: (): void => { this.refreshToc(); }
        },
        {
          value: '清空本书缓存',
          action: (): void => {
            ContentCache.clearBook(this.bookId);
            this.notice = '已清空本书的正文缓存';
            this.noticeType = NOTICE_OK;
          }
        },
        {
          value: '从书架移除',
          action: (): void => { this.confirmDelete(); }
        }
      ])
  }

  /**
   * 页面主体。抽成 @Builder 是为了深浅色切换时整棵重建（见 build）。
   */
  @Builder
  pageBody() {
    Column() {
      // ---- 顶栏 ----
      TopBar({
        variant: TOP_CENTER,
        title: '书籍详情',
        bg: AppTheme.BG
      }) {
        this.topTrailing()
      }

      if (this.loading) {
        Column({ space: 10 }) {
          Text('读取中…').fontSize(13).fontColor(AppTheme.SUB)
        }
        .width('100%').layoutWeight(1).justifyContent(FlexAlign.Center)
      } else if (this.errMsg.length > 0 && this.book === undefined) {
        EmptyState({
          title: '打不开这本书',
          desc: this.errMsg,
          actionLabel: '返回书架',
          isError: true,
          onAction: (): void => { router.back(); }
        })
          .layoutWeight(1)
      } else {
        Scroll() {
          Column() {
            // ---- 头部：封面 + 基本信息 ----
            Row() {
              this.coverView()

              Column({ space: 8 }) {
                Text(this.book !== undefined ? this.book.name : '')
                  .fontSize(19)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(AppTheme.TEXT)
                  .maxLines(3)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .width('100%')

                Text(this.book !== undefined && this.book.author.length > 0
                  ? this.book.author : '佚名')
                  .fontSize(13)
                  .fontColor(AppTheme.SUB)
                  .width('100%')

                // 分类胶囊。书源给的是「玄幻·魔法 连载」这种串，原样展示
                if (this.book !== undefined && this.book.kind.length > 0) {
                  Text(this.book.kind)
                    .fontSize(11)
                    .fontColor(AppTheme.ACCENT)
                    .backgroundColor(AppTheme.ACCENT_SOFT)
                    .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                    .borderRadius(6)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }

                Blank()

                Text(this.progressText())
                  .fontSize(12)
                  .fontColor(AppTheme.ACCENT)
                  .width('100%')
                  // 窄屏下「读到第 240 / 600 章 · 40%」会占两行，允许换行但别无限撑高
                  .maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .layoutWeight(1)
              .height(156)
              .alignItems(HorizontalAlign.Start)
              .margin({ left: 16 })
            }
            .width('100%')
            .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, top: 4, bottom: 20 })

            // ---- 操作区 ----
            Column({ space: 10 }) {
              AppButton({
                label: this.busy ? '处理中…' : this.primaryLabel(),
                variant: BTN_FILLED,
                active: !this.busy,
                onTap: (): void => { this.onPrimary(); }
              })

              // 三个 110vp 固定宽按钮在宽屏上右边空一大片（V11）。
              // 收敛为「目录 / 换源」两个等分按钮；「刷新目录」只在右上角「⋯」里
              // ——详情页内部原来重复出现了两次（按钮 + 菜单）。
              Row({ space: 10 }) {
                Column() {
                  AppButton({
                    label: '目录',
                    variant: BTN_OUTLINE,
                    active: !this.busy && this.chapterCount > 0,
                    onTap: (): void => { this.openToc(); }
                  })
                }
                .layoutWeight(1)
                Column() {
                  AppButton({
                    label: '换源',
                    variant: BTN_OUTLINE,
                    active: !this.busy,
                    onTap: (): void => { this.openChangeSource(); }
                  })
                }
                .layoutWeight(1)
              }
              .width('100%')
            }
            .width('100%')
            .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, bottom: 20 })

            if (this.notice.length > 0) {
              NoticeBar({
                text: this.notice,
                type: this.noticeType,
                onDismiss: (): void => { this.notice = ''; }
              })
              .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, bottom: 12 })
            }
            if (this.errMsg.length > 0) {
              Text(this.errMsg)
                .fontSize(12)
                .fontColor(AppTheme.DANGER)
                .width('100%')
                .padding({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, bottom: 12 })
            }

            // ---- 简介 ----
            if (this.book !== undefined && this.book.intro.length > 0) {
              Column() {
                Row() {
                  Text('简介')
                    .fontSize(13)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(AppTheme.TEXT)
                  Blank()
                  if (this.book.intro.length > 80) {
                    Text(this.introExpanded ? '收起' : '展开')
                      .fontSize(12)
                      .fontColor(AppTheme.ACCENT)
                      .onClick(() => { this.introExpanded = !this.introExpanded; })
                  }
                }
                .width('100%')
                .margin({ bottom: 8 })

                Text(this.book.intro)
                  .fontSize(14)
                  .lineHeight(23)
                  .fontColor(AppTheme.SUB)
                  .maxLines(this.introExpanded ? 200 : 4)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .width('100%')
              }
              .width('100%')
              .padding(16)
              .backgroundColor(AppTheme.CARD)
              .borderRadius(AppTheme.R_CARD)
              .margin({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, bottom: 12 })
            }

            // ---- 目录入口 ----
            Row() {
              Column({ space: 4 }) {
                Text('目录')
                  .fontSize(13)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(AppTheme.TEXT)
                Text(this.chapterCount > 0
                  ? (this.chapterCount + ' 章')
                  : '尚未拉取')
                  .fontSize(12)
                  .fontColor(AppTheme.SUB)
              }
              .alignItems(HorizontalAlign.Start)

              Blank()

              Text('查看全部 ›')
                .fontSize(13)
                .fontColor(AppTheme.ACCENT)
            }
            .width('100%')
            .padding(16)
            .backgroundColor(AppTheme.CARD)
            .borderRadius(AppTheme.R_CARD)
            .margin({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE, bottom: 12 })
            .onClick(() => {
              if (this.chapterCount > 0) {
                this.openToc();
              }
            })

            // ---- 最新章 ----
            if (this.book !== undefined && this.book.lastChapter.length > 0) {
              Row() {
                Column({ space: 4 }) {
                  Text('最新章')
                    .fontSize(13)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(AppTheme.TEXT)
                  Text(this.book.lastChapter)
                    .fontSize(12)
                    .fontColor(AppTheme.SUB)
                    .maxLines(2)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
              }
              .width('100%')
              .padding(16)
              .backgroundColor(AppTheme.CARD)
              .borderRadius(AppTheme.R_CARD)
              .margin({ left: AppTheme.PAD_PAGE, right: AppTheme.PAD_PAGE })
            }

            Row().height(24)
          }
          .width('100%')
        }
        .layoutWeight(1)
        .width('100%')
        // 阔折叠/平板：详情内容限宽居中
        .constraintSize({ maxWidth: CONTENT_MAX_W })
        .scrollBar(BarState.Off)
        .align(Alignment.Top)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(AppTheme.BG)
    .padding({ top: this.ui.insetTop, bottom: this.ui.insetBottom })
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
  }}
