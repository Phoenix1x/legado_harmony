/**
 * 阅读页事件轨迹（进程内环形缓冲）。
 *
 * ## 为什么需要它
 *
 * 「闪屏 / 回声 / 吞滑动 / 滑着滑着就没了」这类问题**单看一帧代码是对的**，
 * 只有把 `onChange` / `onAnimationEnd` / 换章 / 槽位就位的**先后顺序**摊开才看得见。
 *
 * 而官方文档对最关键的一处是**空白**的：编程改 `.index()` 会不会触发 `onChange`、
 * 报的是哪个下标，SDK `swiper.d.ts` 与 FAQ 都没写（只说「索引变化时触发」）。
 * 所以「回声怎么挡」只能靠实测，不能靠推理。
 *
 * ## 两条取证通道
 *
 * - **hilog**：tag `RDTRACE`，每行以 `trace #序号` 开头。
 *   `devecocli log --device <串> --keyword trace` 直接抓。
 * - **内存缓冲**：探针 38 读它断言事件序列；导出报告时也带上（见 `probe/ProbeCore.ets`）。
 *
 * ## 用法
 *
 * ```ts
 * ReaderTrace.mark('onChange i=' + i + ' k=' + k);
 * ```
 *
 * 环形缓冲默认留 400 条，够覆盖一次完整的跨章往返；再早就把最旧的挤掉。
 */

import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0F0F;
const TAG: string = 'RDTRACE';

export class ReaderTrace {
  /** 已记录的轨迹行 */
  private static lines: string[] = [];
  /** 自增序号。跨行看顺序时用它对齐，比时间戳更可靠 */
  private static seq: number = 0;
  /** 环形缓冲上限 */
  private static max: number = 400;
  /** 第一条轨迹的时刻，用来算相对毫秒 */
  private static t0: number = 0;

  /**
   * 记一行轨迹。
   *
   * @param msg 内容。**不要带前缀**，序号与时间戳由本方法加。
   */
  static mark(msg: string): void {
    if (ReaderTrace.t0 === 0) {
      ReaderTrace.t0 = Date.now();
    }
    ReaderTrace.seq++;
    const ms: number = Date.now() - ReaderTrace.t0;
    const line: string = 'trace #' + ReaderTrace.seq + ' +' + ms + 'ms ' + msg;
    ReaderTrace.lines.push(line);
    if (ReaderTrace.lines.length > ReaderTrace.max) {
      ReaderTrace.lines.shift();
    }
    hilog.info(DOMAIN, TAG, '%{public}s', line);
  }

  /** 全部轨迹行（换行分隔） */
  static text(): string {
    return ReaderTrace.lines.join('\n');
  }

  /** 轨迹行数 */
  static count(): number {
    return ReaderTrace.lines.length;
  }

  /** 清空。探针跑完可以把上一次的内容丢掉 */
  static clear(): void {
    ReaderTrace.lines = [];
    ReaderTrace.seq = 0;
    ReaderTrace.t0 = 0;
  }

  /** 统计包含某个关键字的行数（探针用来分类事件） */
  static countOf(keyword: string): number {
    let n: number = 0;
    for (let i = 0; i < ReaderTrace.lines.length; i++) {
      if (ReaderTrace.lines[i].indexOf(keyword) >= 0) {
        n++;
      }
    }
    return n;
  }
}
