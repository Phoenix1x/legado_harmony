/**
 * 阅读进度的展示文案（纯函数）。
 *
 * ## 为什么要集中
 *
 * 「读到第几章」出现在四个地方：书籍详情、书架卡片、阅读菜单、目录高亮。
 * 它们的数据来源不同（详情页有全量目录、书架只有批量补的两行章名、
 * 阅读页只有可读序列），但**显示口径必须一样**：
 *
 * - 有实际章号 → 「读到第 240 / 600 章 · 40%」
 * - 当前章没有章号（上架感言/楔子）→ 「读到：上架感言」（不给假数字）
 * - 章号不单调（分卷后重新编号）→ 也退回「读到：<章名>」，不显示错误百分比
 *
 * 以前各处各写一份 `chapterIndex + 1`，口径是目录行号，和正文标题里的
 * 「第240章」必然对不上（目录里每夹一个卷名就错一格）。现在只在
 * `ChapterNo` 解析、`ChapterProgress` 拼文案，页面不再自己算数字。
 */

export class ChapterProgress {
  /** 兜底：拿不到章号时只显示章名 */
  private static readonly PREFIX: string = '读到：';

  /**
   * 进度整行文案。
   *
   * @param readName 当前章标题（可空）
   * @param readNo   当前章实际章号，-1 = 没有章号
   * @param lastNo   全书最后一章的实际章号，-1 = 全书都没有章号
   */
  static line(readName: string, readNo: number, lastNo: number): string {
    const name: string = readName === undefined || readName === null ? '' : readName;
    if (name.length === 0) {
      return '';
    }
    // 没有当前章号 → 只显示章名（不硬编一个行号）
    if (readNo <= 0) {
      return ChapterProgress.PREFIX + name;
    }
    // 有当前章号但没有末章号 → 只报到当前章，不编分母
    if (lastNo <= 0) {
      return '读到第 ' + readNo + ' 章';
    }
    // 章号非单调（分卷重置/解析错）→ 退化为章名，避免 240/120 这种怪数
    if (readNo > lastNo) {
      return ChapterProgress.PREFIX + name;
    }
    const pct: number = Math.max(0, Math.min(100, Math.round(readNo / lastNo * 100)));
    return '读到第 ' + readNo + ' / ' + lastNo + ' 章 · ' + pct + '%';
  }

  /**
   * 阅读菜单右上角的紧凑章号。
   *
   * 有末章号 → 「240/600」；只有当前章号 → 「第240章」；没有 → 空串。
   */
  static head(readNo: number, lastNo: number): string {
    if (readNo <= 0) {
      return '';
    }
    if (lastNo > 0 && readNo <= lastNo) {
      return readNo + '/' + lastNo;
    }
    return '第' + readNo + '章';
  }

  /**
   * 进度条比例（0~1）。
   *
   * 有实际章号时按章号算；否则调用方传回退值（通常按目录位置算）。
   */
  static ratio(readNo: number, lastNo: number, fallback: number): number {
    if (readNo > 0 && lastNo > 0 && readNo <= lastNo) {
      return Math.max(0, Math.min(1, readNo / lastNo));
    }
    return Math.max(0, Math.min(1, fallback));
  }
}
