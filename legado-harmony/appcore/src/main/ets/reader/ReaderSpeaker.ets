/**
 * 朗读会话（逐段朗读 + 高亮 + 自动翻页 + 语速 + 定时停止）。
 *
 * ## 为什么独立成文件
 *
 * 朗读是阅读页最重的一块逻辑（约 400 行），而且踩过的坑最多：
 * 引擎无声、回调不来、高亮漂移、后台任务不释放……
 * 混在页面文件里既看不清主线，也让页面越改越大。
 *
 * ## 为什么用「钩子」而不是直接改组件状态
 *
 * ArkUI 的 `@State` 只能待在 `@Entry` 组件里（见 `Reader.ets` 顶部说明），
 * 所以朗读逻辑不能自己持有渲染状态。做法是：逻辑类通过 `SpeakerHooks`
 * 里的回调读写页面状态。回调由页面用 lambda 绑定，逻辑类完全不知道 UI 存在。
 *
 * ## 三条铁律
 *
 * 1. **高亮不估算**（AGENTS.md §5）：按段落切分，`speak(一段)` 完成一次才推进一次高亮。
 *    高亮的段就是正在发声的段，没有漂移。
 * 2. **单页 >40 字却 <400 ms 就算「疑似无声」**，连续 2 次即停并报错。
 *    自渲染（方案 A）下无声在 TtsService 里就是确定性失败（PCM 零字节），
 *    这条是对上层再加一道保险。
 * 3. **短段跳过、长段报错**：单段失败连续 3 次且是长段时，停下并提示，
 *    不无声卡死也不无限重试。
 */

import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { TtsService } from '../service/TtsService';
import { TtsInterruptHandler } from '../service/TtsService';
import { BackgroundService, BgEvent } from '../service/BackgroundService';
import { AvSessionService, AvSessionCallbacks } from '../service/AvSessionService';
import { ReaderPrefs } from '../common/ReaderPrefs';
import { ParaRange, ParaSplitter } from './ParaSplitter';
import { ReaderTrace } from './ReaderTrace';
import { DOMAIN, TAG, HINT_FIRST_PAGE } from './ReaderConst';

/**
 * 朗读会话需要页面的哪些能力。
 *
 * 全部是回调，页面用 lambda 绑定（lambda 会捕获组件的 `this`）。
 */
export class SpeakerHooks {
  // ---- 读页面状态 ----
  /** 当前章分好页的正文 */
  pages: () => string[] = (): string[] => [];
  /** 当前页号（章内） */
  pageIndex: () => number = (): number => 0;
  /** 当前章号 */
  curIndex: () => number = (): number => 0;
  /** 全书章数 */
  chapterCount: () => number = (): number => 0;
  /** 当前章标题（媒体会话要显示） */
  chapterTitle: () => string = (): string => '';
  /** 书名/作者/封面 URL（媒体会话卡片展示用） */
  bookName: () => string = (): string => '';
  bookAuthor: () => string = (): string => '';
  bookCover: () => string = (): string => '';
  /** 语速倍数 */
  speed: () => number = (): number => 1.0;
  /** 定时停止档位（0 = 关） */
  timerMin: () => number = (): number => 0;
  /** 是否正在朗读 */
  speaking: () => boolean = (): boolean => false;
  /** 页面级错误文案（非空表示出错） */
  error: () => string = (): string => '';
  /** 应用的 Ability 上下文（后台任务要用） */
  ctx: () => common.UIAbilityContext = (): common.UIAbilityContext => {
    throw new Error('SpeakerHooks.ctx 未绑定');
  };

  // ---- 写页面状态 ----
  /** 切到指定页（章内页号） */
  setPageIndex: (i: number) => void = (_i: number): void => {};
  /** 换章。silent=true 时不闪 loading */
  loadChapter: (idx: number, silent: boolean, hint: number) => Promise<void> =
    async (_idx: number, _silent: boolean, _hint: number): Promise<void> => {};
  /** 保存阅读进度 */
  saveOffset: () => Promise<void> = async (): Promise<void> => {};
  /** 是否正在朗读 */
  setSpeaking: (b: boolean) => void = (_b: boolean): void => {};
  /** 暂停态写回（菜单按钮三态显示用） */
  setPaused: (b: boolean) => void = (_b: boolean): void => {};
  /** 设置朗读高亮区间 [start, end)，属于第 page 页 */
  setHighlight: (start: number, end: number, page: number) => void =
    (_s: number, _e: number, _p: number): void => {};
  /** 本页朗读进度 0~1 */
  setProgress: (p: number) => void = (_p: number): void => {};
  /** 当前第几段 / 共几段 */
  setPara: (index: number, count: number) => void = (_i: number, _c: number): void => {};
  /** 设置语速 */
  setSpeed: (v: number) => void = (_v: number): void => {};
  /** 设置定时档位与剩余秒数 */
  setTimer: (min: number, left: number) => void = (_m: number, _l: number): void => {};
  /** 报错（页面级错误态） */
  setError: (msg: string) => void = (_msg: string): void => {};
}

/**
 * 朗读会话。
 *
 * 用法：页面建一个实例、`setup(hooks)`，然后调 `toggle()` 开停。
 * 页面销毁前调 `dispose()`。
 */
export class ReaderSpeaker {
  private h: SpeakerHooks = new SpeakerHooks();

  /** 段落边界（页内字符偏移）。[paraStart[i], paraEnd[i]) 是第 i 段 */
  private paraStart: number[] = [];
  private paraEnd: number[] = [];
  /** 当前段序号（0 基） */
  private paraCur: number = 0;
  /** 段落总数 */
  private paraCount: number = 0;
  /** 当前段所属页（-1 = 无效）。手翻页后与当前页不等，据此重建 */
  private paraPage: number = -1;
  /**
   * 朗读循环刚设置的目标页。
   *
   * `Swiper.onChange` 收到它就说明翻页动画到站，收掉标记。
   * 没有它，翻页动画期间的**中间态**回调会把页码写回去，
   * 表现就是页码 3 → 2 → 3 来回跳、高亮在页间乱窜。
   */
  private autoPage: number = -1;
  /** 定时停止的计时器 */
  private timerId: number = -1;
  /**
   * 长时任务被系统收走后的重试次数。
   *
   * 官方：「音频重启播放时，需要再次申请长时任务」——所以要重试。
   * 但如果系统是因为「后台负载过高」收走的，重申请也活不久，
   * 无限重试会变成后台反复申请/被拒的抖动。所以限次。
   */
  private bgRetry: number = 0;
  /**
   * 章内累计朗读时长（毫秒）。喂给 AVSession 当播放进度。
   *
   * 基准是**本章**：换章时清零，与 metadata 的 duration（本章预估总时长）
   * 同口径，锁屏/通知栏进度条显示的才是「本章读到百分之几」。
   */
  private elapsedMs: number = 0;
  /**
   * 长时任务监听的代号。
   *
   * 每轮朗读 +1。`finally` 里只在自己仍是最新那轮时才清监听——
   * 否则上一轮朗读收尾晚到，会把新一轮的监听清掉，后台就再也听不到系统干预了。
   */
  private bgToken: number = 0;
  /**
   * 暂停中：媒体会话与段落信息都保留——播控中心/通知卡片显示暂停态
   * （条目不消失），随时可从断点续读。
   *
   * 自渲染改造（docs/tts-media-card.md 方案 A）后是真暂停：
   * renderer 挂起、朗读循环停在 `await speak` 上，恢复从 PCM 断点续播，
   * 不再「打断引擎重念当前段」。
   */
  private paused: boolean = false;
  /** 因音频焦点被打断（来电等）而暂停。打断结束（如挂断）时自动恢复 */
  private interrupted: boolean = false;
  /** 朗读循环是否还活着。真暂停下循环挂在 await 上不退出；死了则 resume 重拉 */
  private loopAlive: boolean = false;

  /** 绑定页面能力 */
  setup(h: SpeakerHooks): void {
    this.h = h;
    // 音频焦点：被来电/其它媒体打断 → 真暂停；打断结束 → 只自动恢复因打断暂停的
    const handler: TtsInterruptHandler = {
      onForciblyPaused: (): void => {
        if (this.h.speaking() && !this.paused) {
          this.interrupted = true;
          this.pause();
          ReaderTrace.mark('音频焦点被打断，朗读已暂停');
        }
      },
      onResumeSuggested: (): void => {
        if (this.paused && this.interrupted) {
          this.interrupted = false;
          this.resume();
          ReaderTrace.mark('打断结束，自动恢复朗读');
        }
      }
    };
    TtsService.get().setInterruptHandler(handler);
  }

  // ============================ 翻页标记 ============================

  /** 是否正等着某个页号到达（朗读循环翻页中） */
  hasAutoPage(): boolean {
    return this.autoPage >= 0;
  }

  /**
   * 收到 `Swiper.onChange` 的章内页号。
   *
   * @return true = 正是我们要的那页（标记已收掉）
   */
  consumeAutoPage(k: number): boolean {
    if (this.autoPage < 0 || k !== this.autoPage) {
      return false;
    }
    this.autoPage = -1;
    return true;
  }

  /** 收掉标记。换章时用：强制定位不该被未兑现的标记挡住 */
  clearAutoPage(): void {
    this.autoPage = -1;
  }

  // ============================ 开关 ============================

  /**
   * 朗读开关，三态：
   * 朗读中 → 暂停（会话保留，从当前段续读）
   * 暂停中 → 继续
   * 空闲 → 从当前页开始朗读
   *
   * 彻底停止（销毁会话、清高亮）走 `stopAll`。
   */
  async toggle(): Promise<void> {
    if (this.paused) {
      await this.resume();
      return;
    }
    if (this.h.speaking()) {
      this.pause();
      return;
    }
    if (this.h.pages().length === 0) {
      return;
    }
    this.h.setSpeaking(true);
    this.h.setPaused(false);
    this.h.setError('');
    // 新的一轮朗读：重置重试计数与播放进度
    this.bgRetry = 0;
    this.elapsedMs = 0;
    // 开播前申请后台运行，否则切后台就会被挂起
    BackgroundService.start(this.h.ctx());
    await this.loop();
  }

  /** 是否暂停中（菜单按钮三态显示用） */
  isPaused(): boolean {
    return this.paused;
  }

  /**
   * 真暂停：renderer 挂起，朗读循环停在 `await speak` 上（不退出）。
   *
   * - 声音从 PCM 断点停住，恢复后从断点续播（不重念当前段）；
   * - 播控中心/通知卡片变成暂停态，条目**不消失**；
   * - 高亮停在当前段；段落表（paraCur/paraStart/paraEnd）与 elapsedMs 原样保留；
   * - 长时任务立刻释放：暂停中没有音频，不该占 AUDIO_PLAYBACK 任务
   *   （官方规范），恢复时重新申请即可（`BackgroundService.start` 幂等）。
   */
  private pause(): void {
    this.paused = true;
    this.h.setPaused(true);
    TtsService.get().pause();          // renderer 挂起 → 循环停在 await speak 上
    BackgroundService.stop(this.h.ctx());
    AvSessionService.get().pause();    // 卡片立刻变暂停态（循环不退出，finally 到不了）
  }

  /** 继续：恢复 renderer，挂在 await 上的循环自然往下走。循环死了（暂停中出错）则重拉 */
  private async resume(): Promise<void> {
    if (!this.paused) {
      return;
    }
    this.paused = false;
    this.h.setPaused(false);
    this.h.setError('');
    BackgroundService.start(this.h.ctx());
    if (this.loopAlive) {
      TtsService.get().resume();
      await AvSessionService.get().setPlaybackState(true, this.elapsedMs);
      return;
    }
    // 循环已死（暂停中出错/被换章作废）：从当前段落重开
    this.h.setSpeaking(true);
    await this.loop();
  }

  /**
   * 换章前的暂停：当前段**作废**（引擎停、缓冲清），置暂停态。
   *
   * 与 `pause()` 的区别：用户点「暂停」要断点续播；换章后旧段不该再续，
   * 恢复时从新章当前页重开。暂停态/空闲态调用无事发生。
   *
   * ⚠️ 不能用 `toggle()`——暂停态下 toggle 的语义是「恢复朗读」，
   * 用户在暂停中切章会被误开局。
   */
  pauseForNav(): void {
    if (this.paused || !this.h.speaking()) {
      return;
    }
    this.paused = true;
    this.h.setPaused(true);
    TtsService.get().stop();           // 当前段作废，循环醒来见 paused 退出
    BackgroundService.stop(this.h.ctx());
    AvSessionService.get().pause();
  }

  /**
   * 彻底停止（区别于暂停）：销毁媒体会话、清高亮与段落。
   * 菜单「停止」、页面销毁、定时到点、全书读完都走这里。
   *
   * 循环还在跑时先让它退出（`finally` 会完成剩余清场）；
   * 已经退出（暂停态/空闲态）时这里直接清。
   */
  stopAll(): void {
    this.paused = false;
    this.interrupted = false;
    this.h.setPaused(false);
    this.h.setSpeaking(false);
    this.stopHighlight();
    TtsService.get().stop();           // 打断挂起的 speak（真暂停下循环停在 await 上）
    BackgroundService.stop(this.h.ctx());
    AvSessionService.get().stop();
  }

  /**
   * 连续朗读：**一段一段念**。
   *
   * ## 为什么不是「整页一次性念，再按时间推算高亮」
   *
   * 上一版就是这么干的：`speak(整页)` 一次，然后用 `已过时间 × 实测语速`
   * 反推「现在读到第几个字」，每 200ms 更新一次高亮。
   * 结果是**经常对不齐**，原因全是实测出来的：
   *
   * | 漂移来源 | 具体表现 |
   * |---|---|
   * | 标点停顿不固定 | 「……」和「！」的停顿差好几秒，按字数算必然超前一截 |
   * | 引擎合成延迟 | `speak()` 返回后还有排队/启动，前 1~2 秒几乎不动 |
   * | 语速临时改 | 只有下一次 `speak` 才生效，但估算已按新语速跑 |
   * | 长句/短句混排 | 一个 60 字长句和三个 8 字短句，字/秒完全不同 |
   * | 分页边界切在句中 | 页面开头半句，估算从 0 起算就整体错位 |
   *
   * 误差会累积：一页念完往往偏一整段。调参也救不了——它不是常数偏差。
   *
   * ## 现在怎么做
   *
   * 按**段落**（正文里的换行）切分，一次只 `speak` 一段。于是：
   *
   * - **高亮的段 = 正在发声的段**，这是事实而不是估算，不存在漂移；
   * - 每段结束才推进一次高亮，界面更新从 ~25 次/秒 降到 1 次/段，不再抖；
   * - 语速、定时、暂停都作用在段粒度上，响应更快；
   * - 进度百分比 = 段尾偏移 / 页长，也是真实值。
   *
   * 代价是段与段之间有极短的启动间隙，听感上就是正常换气。
   */
  private async loop(): Promise<void> {
    const tts: TtsService = TtsService.get();
    /** 连续多少次「快得不可能」的完成，见下面的保护逻辑 */
    let fastDone: number = 0;
    /** 连续多少次没有完成回调。短段直接跳过，长段才判定引擎坏了 */
    let hangCount: number = 0;
    /**
     * 本轮朗读的长时任务监听代号。
     *
     * 声明在 try 外面：`finally` 里要用它判断「自己是不是最新那轮」。
     */
    const myToken: number = this.bgToken + 1;
    this.bgToken = myToken;
    this.loopAlive = true;
    try {
      await tts.init();
      await AvSessionService.get().start(this.h.ctx(), this.makeAvCallbacks());
      // 带 elapsedMs：从暂停恢复时进度条不从 0 跳（全新开播时它是 0）
      await AvSessionService.get().setPlaybackState(true, this.elapsedMs);
      this.syncAvMetadata();
      // 监听系统对长时任务的干预（取消 / 挂起）。
      // 不监听的话，系统一收走长时任务，应用就完全不知情，
      // 表现为「后台读着读着停了，界面上一点提示都没有」。
      BackgroundService.setListener((e: BgEvent): void => {
        this.onBgEvent(e);
      });

      if (this.paraPage !== this.h.pageIndex()) {
        this.buildParas(this.h.pageIndex(), 0);
      }

      while (this.h.speaking()) {
        // 真暂停：循环挂起等恢复（暂停多发生在 await speak 里——renderer
        // 背压把 write 卡住；只有暂停落在段间空隙时才会走到这里转圈）
        if (this.paused) {
          await ReaderSpeaker.delay(200);
          continue;
        }

        // 用户中途手翻页：段落信息是上一页的，按新页重建
        if (this.paraPage !== this.h.pageIndex()) {
          this.buildParas(this.h.pageIndex(), 0);
        }

        if (this.paraCur >= this.paraStart.length) {
          // 本页念完 → 翻页 / 下一章
          const pages: string[] = this.h.pages();
          if (this.h.pageIndex() < pages.length - 1) {
            this.autoPage = this.h.pageIndex() + 1;   // 告诉 onChange：这页是我们设的
            this.h.setPageIndex(this.h.pageIndex() + 1);
            await this.h.saveOffset();
            this.buildParas(this.h.pageIndex(), 0);
            if (this.paraStart.length === 0) {
              // 分页偶尔会产出只有空白字符的页（实测见过一次，
              // 表现为朗读「跳过一整页」）。这种页没有可念内容，
              // 记一条日志继续往后走，别在这里空转。
              hilog.error(DOMAIN, TAG, '第 %{public}d 页没有可朗读段落，跳过（长度 %{public}d）',
                this.h.pageIndex() + 1, pages[this.h.pageIndex()].length);
              continue;
            }
            this.syncAvMetadata();
            continue;
          }
          if (this.h.curIndex() < this.h.chapterCount() - 1) {
            // 本章念完，静默抓下一章（不闪 loading）
            await this.h.loadChapter(this.h.curIndex() + 1, true, HINT_FIRST_PAGE);
            if (this.h.error().length > 0 || this.h.pages().length === 0) {
              break;
            }
            // 进度条口径切换到新章：position 从 0 起算
            this.elapsedMs = 0;
            this.buildParas(this.h.pageIndex(), 0);
            this.syncAvMetadata();
            continue;
          }
          break;   // 全书读完
        }

        const pageText: string = this.h.pages()[this.h.pageIndex()];
        const s: number = this.paraStart[this.paraCur];
        const e: number = this.paraEnd[this.paraCur];
        const piece: string = pageText.substring(s, e);

        // 先把高亮挪到这一段，再开口。这样「看到的就是正在念的」
        this.h.setHighlight(s, e, this.h.pageIndex());
        this.h.setProgress(pageText.length > 0 ? e / pageText.length : 0);

        const t0: number = Date.now();
        // 语速在每次 speak 时读取，用户在菜单里改完下一段就生效
        const ok: boolean = await tts.speak(piece, this.h.speed());
        const durSec: number = (Date.now() - t0) / 1000;
        if (!ok) {
          // 用户点停止（speaking 已置 false）/ 换章作废（paused）不算错误
          if (!this.h.speaking() || this.paused) {
            break;
          }
          hangCount++;
          hilog.error(DOMAIN, TAG, '段落 %{public}d 没有完成回调（第 %{public}d 次），长度 %{public}d',
            this.paraCur + 1, hangCount, piece.length);
          // 短段（「嗯……」这种）引擎偶尔不回声：跳过它继续，别为一句卡死整页
          if (hangCount < 3 && piece.length <= 12) {
            this.advancePara();
            await ReaderSpeaker.delay(200);
            continue;
          }
          this.h.setError('朗读中断：引擎连续没有返回播放完成（已做超时保护）。'
            + '可以再点一次「朗读本页」重试。');
          break;
        }
        if (!this.h.speaking() || this.paused) {
          break;   // 刚好被停止 / 刚好被暂停（含换章作废）
        }
        hangCount = 0;

        // 「秒完成」保护。
        //
        // 实测：模拟器音频通道异常时（hilog 里 AudioRenderProxySetExtraParams error -1），
        // `onStart` 和 `onComplete(type=1)` 会在**同一毫秒**到达——引擎根本没出声，
        // 却报"播放完成"。循环于是毫不停顿地往下推，几秒钟就把整章甚至整本书滚过去。
        if (piece.length > 40 && durSec < 0.4) {
          fastDone++;
          if (fastDone >= 2) {
            this.h.setError('朗读引擎没有出声（合成立即返回）。已停止，避免进度被瞬间推到书尾。'
              + '请检查设备音频输出或重启应用后重试。');
            hilog.error(DOMAIN, TAG, '疑似无声：连续 %{public}d 段在 400ms 内完成', fastDone);
            break;
          }
        } else {
          fastDone = 0;
        }

        hilog.info(DOMAIN, TAG, '朗读段落 %{public}d/%{public}d [%{public}d,%{public}d) %{public}d 字 %{public}s 秒',
          this.paraCur + 1, this.paraStart.length, s, e, e - s, durSec.toFixed(1));

        this.advancePara();
        // 把播放进度喂给媒体会话。
        //
        // 官方要求「应用播放状态（播放进度、状态、倍速等）也需**及时**通过
        // setAVPlaybackState 更新」。状态长期不更新，系统会判成
        // SYSTEM_CANCEL_AUDIO_PLAYBACK_NOT_RUNNING（音视频未在播放），
        // 然后收走长时任务——后台就断了。
        this.elapsedMs += Math.round(durSec * 1000);
        AvSessionService.get().setPlaybackState(true, this.elapsedMs);
        // 每段都记进度：中断后回到阅读页能落在同一位置
        await this.h.saveOffset();
        // 段间留一个小间隔再下一次 speak。
        //
        // 实测：上一段 `onComplete` 与下一次 `speak` 只隔 20ms 时，
        // 引擎有时**一次回调都不给**（watchdog 5 秒后才救回来）。
        // 200ms 足够让它收拾完上一段播放会话，听感上就是一个自然停顿。
        if (this.h.speaking()) {
          await ReaderSpeaker.delay(200);
        }
      }
    } catch (e) {
      this.h.setError('朗读失败: ' + (e as Error).message);
    } finally {
      this.loopAlive = false;
      // 只清「自己注册的那个」：上一轮朗读的 finally 晚到时，
      // 不能把新一轮刚注册的监听清掉。
      if (this.bgToken === myToken) {
        BackgroundService.setListener(undefined);
      }
      if (this.paused) {
        // 暂停中退出（换章作废、暂停中出错）：卡片置暂停态即可。
        // 段落、高亮、elapsedMs 都留给恢复用；长时任务在 pause() 里已释放。
        AvSessionService.get().pause();
        return;
      }
      this.stopHighlight();
      this.h.setSpeaking(false);
      this.h.setPaused(false);
      // 朗读结束（用户停止 / 全书读完 / 出错）都要释放后台运行，
      // 否则进程会一直以前台服务身份常驻，耗电且会被系统警告
      BackgroundService.stop(this.h.ctx());
      AvSessionService.get().stop();
    }
  }

  /** 段序号 +1，并把新段号同步给页面（菜单显示「第 2/6 段」） */
  private advancePara(): void {
    this.paraCur++;
    this.h.setPara(this.paraCur, this.paraCount);
  }

  /**
   * 系统干预了长时任务（被取消 / 被挂起）。
   *
   * ## 为什么要处理
   *
   * 长时任务不是「申请一次管到底」——官方《长时任务约束与限制》列了几种
   * 系统会把它收走的情况：后台负载超出所申请类型的典型负载、
   * 音频被打断（来电、别的 App 播媒体）、业务类型与申请的不一致……
   *
   * 不处理的话，App 毫不知情，用户只看到「停了」。
   *
   * ## 怎么处理
   *
   * - **挂起**：只是暂时冻结，进前台会自动激活。记一笔就行，不打断朗读。
   * - **取消**：长时任务没了，进程随时会被挂起。官方要求
   *   「音频重启播放时，需要再次申请长时任务」，所以重申请一次。
   *   反复失败（多半是被系统判了「后台负载过高」）就停下来明确告诉用户，
   *   而不是无声无息地卡住。
   */
  private onBgEvent(e: BgEvent): void {
    const detail: string = e.detail.length > 0 ? ('（' + e.detail + '）') : '';
    ReaderTrace.mark('长时任务 ' + e.kind + '：' + e.reasonName + detail);
    if (e.kind !== 'cancel') {
      return;   // 挂起是暂时的，不打断
    }
    if (!this.h.speaking()) {
      return;   // 已经停了
    }
    if (this.bgRetry >= 2) {
      this.failBackground(e.reasonName);
      return;
    }
    this.bgRetry++;
    hilog.warn(DOMAIN, TAG, '长时任务被取消（第 %{public}d 次重试申请）', this.bgRetry);
    this.reacquireBackground();
  }

  /** 重新申请长时任务。失败就把原因告诉用户并停掉朗读 */
  private async reacquireBackground(): Promise<void> {
    try {
      await ReaderSpeaker.delay(1500);
      const ok: boolean = await BackgroundService.reacquire();
      if (ok) {
        ReaderTrace.mark('长时任务重新申请成功，继续朗读');
        return;
      }
      this.failBackground('重新申请失败');
    } catch (e) {
      this.failBackground('重新申请异常: ' + (e as Error).message);
    }
  }

  /** 后台保活彻底没了：停朗读 + 给用户一句明确的话 */
  private failBackground(reason: string): void {
    ReaderTrace.mark('后台保活失败，停止朗读：' + reason);
    this.h.setError('后台任务被系统回收（' + reason + '），朗读已停止。'
      + '回到前台再点一次「朗读本页」即可继续。');
    this.paused = false;
    this.h.setPaused(false);
    this.h.setSpeaking(false);
    // 让当前这一段的 await 立刻返回，循环才会退出
    TtsService.get().stop();
  }

  /**
   * 把某一页切成**段落**：一个非空行 = 一段 = 一次 `speak` = 一块高亮。
   *
   * 切分算法在 `reader/ParaSplitter.ets`（纯函数）。
   */
  private buildParas(pageIdx: number, fromPara: number): void {
    this.paraPage = pageIdx;
    this.paraCur = fromPara;
    this.paraStart = [];
    this.paraEnd = [];
    const pages: string[] = this.h.pages();
    const text: string = (pageIdx >= 0 && pageIdx < pages.length) ? pages[pageIdx] : '';
    if (text.length === 0) {
      this.paraCount = 0;
      this.h.setPara(fromPara, 0);
      return;
    }
    const ranges: ParaRange[] = ParaSplitter.split(text);
    for (let i = 0; i < ranges.length; i++) {
      this.paraStart.push(ranges[i].start);
      this.paraEnd.push(ranges[i].end);
    }
    this.paraCount = this.paraStart.length;
    this.h.setPara(fromPara, this.paraCount);
    hilog.info(DOMAIN, TAG, '朗读分段 第 %{public}d 页 → %{public}d 段（%{public}d 字）',
      pageIdx + 1, this.paraStart.length, text.length);
  }

  /**
   * 清掉高亮。
   *
   * 只改状态，**没有定时器**——上一版那个每 200ms 推算位置的
   * `setInterval` 是漂移的根源，已整体删除。
   */
  private stopHighlight(): void {
    this.h.setHighlight(-1, -1, -1);
    this.h.setProgress(0);
    this.h.setPara(0, 0);
    this.paraPage = -1;
    this.autoPage = -1;   // 收掉标记，避免残留后把用户的手翻页挡住
    this.paraStart = [];
    this.paraEnd = [];
    this.paraCur = 0;
    this.paraCount = 0;
  }

  /**
   * 语速 ±0.1，夹到 0.5~2.0。
   *
   * 只影响下一次 `speak`，正在念的这一段不打断。
   * 自渲染（playType=0）下引擎是否认 `speed` 未实证：认了播放语速真变
   * （`cpsEma` 按 PCM 字节自动跟上）；不认则播放速度恒定、高亮也稳定。
   */
  applySpeed(delta: number): void {
    let v: number = Math.round((this.h.speed() + delta) * 10) / 10;
    if (v < 0.5) {
      v = 0.5;
    }
    if (v > 2.0) {
      v = 2.0;
    }
    v = Math.round(v * 10) / 10;
    if (v === this.h.speed()) {
      return;
    }
    this.h.setSpeed(v);
    ReaderPrefs.saveSpeed(v);
  }

  /** 定时停止：点一次循环 关 → 1 → 15 → 30 → 60 → 关 */
  cycleTimer(): void {
    // 1 分钟档不是给正常使用的，是「听完这一段就睡」和自动化验证用的
    const opts: number[] = [0, 1, 15, 30, 60];
    const at: number = opts.indexOf(this.h.timerMin());
    const next: number = opts[(at + 1) % opts.length];
    this.h.setTimer(next, next === 0 ? 0 : next * 60);
    this.clearTimer();
    if (next === 0) {
      return;
    }
    let left: number = next * 60;
    this.timerId = setInterval(() => {
      left--;
      this.h.setTimer(next, left);
      if (left <= 0) {
        this.clearTimer();
        this.h.setTimer(0, 0);
        // 到点要的是「停」，不能走 toggle：暂停态下 toggle 会变成恢复朗读
        if (this.h.speaking() || this.paused) {
          this.stopAll();
        }
      }
    }, 1000);
  }

  private clearTimer(): void {
    if (this.timerId >= 0) {
      clearInterval(this.timerId);
      this.timerId = -1;
    }
  }

  /** 锁屏/耳机线控的指令 → 业务动作（播放=继续、暂停=暂停、停止=彻底停） */
  private makeAvCallbacks(): AvSessionCallbacks {
    return {
      onPlay: (): void => {
        if (this.paused) {
          this.resume();
        }
      },
      onPause: (): void => {
        if (this.h.speaking()) {
          this.pause();
        }
      },
      onStop: (): void => {
        if (this.h.speaking() || this.paused) {
          this.stopAll();
        }
      },
      onNext: (): void => {
        if (this.h.curIndex() < this.h.chapterCount() - 1) {
          this.h.loadChapter(this.h.curIndex() + 1, false, 0);
        }
      },
      onPrevious: (): void => {
        if (this.h.curIndex() > 0) {
          this.h.loadChapter(this.h.curIndex() - 1, false, 0);
        }
      }
    };
  }

  /** 把当前章/页写进媒体会话的元信息（锁屏/通知栏卡片显示） */
  private syncAvMetadata(): void {
    const book: string = this.h.bookName()
      + (this.h.bookAuthor().length > 0 ? ' · ' + this.h.bookAuthor() : '');
    AvSessionService.get().updateMetadata(
      this.h.chapterTitle(), book, (this.h.pageIndex() + 1) + '/' + this.h.pages().length,
      ReaderSpeaker.estimateDurationMs(
        ReaderSpeaker.chapterChars(this.h.pages()), TtsService.get().getCps()),
      this.h.bookCover());
  }

  /** 段间让出主线程一小会儿。朗读循环里用它给引擎留出收尾时间 */
  private static delay(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(resolve, ms);
    });
  }

  /** 全章总字数（各页长度之和）。喂给媒体会话估总时长用 */
  static chapterChars(pages: string[]): number {
    let n: number = 0;
    for (let i = 0; i < pages.length; i++) {
      n += pages[i].length;
    }
    return n;
  }

  /**
   * 按实测语速估算朗读总时长（毫秒）。
   *
   * 不设 duration 的话锁屏/通知栏卡片进度条永远是 `--:--`。
   * 语速必须用 `TtsService.getCps()` 的实测值（见 TtsService.cpsEma 说明）。
   */
  static estimateDurationMs(chars: number, cps: number): number {
    if (chars <= 0) {
      return 0;
    }
    const c: number = cps > 0 ? cps : 1;
    return Math.round(chars / c * 1000);
  }

  /** 页面离开时清理：彻底停止朗读、停定时、解绑焦点回调 */
  dispose(): void {
    this.stopAll();
    this.clearTimer();
    TtsService.get().setInterruptHandler(undefined);
  }
}
