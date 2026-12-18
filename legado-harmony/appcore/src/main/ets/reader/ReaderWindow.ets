/**
 * 阅读窗口模型（纯函数，可单测）。
 *
 * ## 窗口结构
 *
 * ```
 * [头槽] + 当前章的页[0..N-1] + [尾槽]        长度恒为 N + 2
 * ```
 *
 * 头槽 = 阅读顺序中紧邻当前章**之前**的那一页（上一章的最后一页）
 * 尾槽 = 阅读顺序中紧邻当前章**之后**的那一页（下一章的第一页）
 *
 * ## 三条不变量
 *
 * 1. **`.index()` 恒为 `pageIndex + 1`** —— 换章、改字号、邻章到货，下标一次都不平移。
 * 2. **窗口长度只随当前章页数 N 变**（换章 / 改字号），两个槽位恒在。
 * 3. **槽位内容只由 `curIndex` 决定**：头槽 = 上一章末页，尾槽 = 下一章首页。
 *
 * 不变量 1 + 2 的意义：不存在「children 变了但 index 没跟上」的那一帧。
 * 旧实现（窗口变长、头部插入接力页）正是因为这条不成立，才会闪一下错位页。
 *
 * ## 为什么不需要 carry
 *
 * 「用户刚离开的那一页」**恰好就是**新章在阅读顺序上的相邻页：
 * 往后跨章时它落在新章的头槽，往回跨章时它落在新章的尾槽。
 * 这是阅读顺序的必然，不需要任何搬运动作 —— 也就没有搬运的竞态。
 *
 * ## 槽位没内容时用提示页，不用重复页
 *
 * 旧设计拿「本章边界页副本」占位，用户滑过去看到**同一页又出现一遍**，
 * 比橡皮筋还让人困惑。这里改成说明性的提示页（正在加载 / 已经是最后一章）。
 */

/** 头槽的身份前缀。ForEach key 用它和章内页号区分开 */
export const SLOT_HEAD: string = 'H';
/** 尾槽的身份前缀 */
export const SLOT_TAIL: string = 'T';

/** 窗口里的一页 */
export class WindowPage {
  /** 正文。提示页为空串 */
  text: string = '';
  /** 顶部标题。提示页与头槽为空串 */
  title: string = '';
  /**
   * 章内页号。
   *
   * 头槽 = −1，尾槽 = `pages.length`（都是越界值）→ 天然不会命中朗读高亮。
   */
  chapterIndex: number = -1;
  /** 是不是提示页（邻章没备好 / 没有邻章） */
  placeholder: boolean = false;
  /** 提示页文案 */
  hint: string = '';
  /** ForEach key：内容身份，**与窗口下标无关** */
  key: string = '';
}

/** 算窗口要用的输入 */
export class WindowInput {
  /** 当前章号（0 基） */
  curIndex: number = 0;
  /** 全书章数。用来判断有没有上一章 / 下一章 */
  chapterCount: number = 0;
  /** 当前章分好的页 */
  pages: string[] = [];
  /** 上一章的最后一页。空串 = 还没备好 */
  prevText: string = '';
  /** 下一章的第一页。空串 = 还没备好 */
  nextText: string = '';
  /** 下一章的标题（尾槽要显示） */
  nextTitle: string = '';
  /** 当前章的标题（本章首页要显示） */
  curTitle: string = '';
}

export class ReaderWindow {
  /**
   * 本章第 1 页在窗口里的下标。
   *
   * 头槽恒在 → 恒为 1。换章、改字号、邻章到货都不变。
   */
  static base(): number {
    return 1;
  }

  /**
   * 拼出整个窗口。
   *
   * 顺序固定：头槽 → 本章各页 → 尾槽。
   */
  static build(inp: WindowInput): WindowPage[] {
    const out: WindowPage[] = [];

    // ---- 头槽：上一章的最后一页 ----
    const head: WindowPage = new WindowPage();
    head.chapterIndex = -1;
    if (inp.curIndex <= 0) {
      head.placeholder = true;
      head.hint = '已经是第一章';
    } else if (inp.prevText.length === 0) {
      head.placeholder = true;
      head.hint = '正在准备上一章';
    } else {
      head.text = inp.prevText;
    }
    head.key = SLOT_HEAD + '_' + ReaderWindow.fnv1a(head.text + '|' + head.hint);
    out.push(head);

    // ---- 本章各页 ----
    for (let i = 0; i < inp.pages.length; i++) {
      const p: WindowPage = new WindowPage();
      p.text = inp.pages[i];
      p.chapterIndex = i;
      if (i === 0) {
        p.title = inp.curTitle;
      }
      // key 用「章内页号 + 内容指纹」：与窗口下标无关，
      // 邻章到货（只换槽内文本）不会波及本章已有的节点。
      // 首页的标题也进 key：标题是渲染字段（AGENTS.md §1.6）。
      p.key = i.toString() + '_' + ReaderWindow.fnv1a(p.text + '|' + p.title);
      out.push(p);
    }

    // ---- 尾槽：下一章的第一页 ----
    const tail: WindowPage = new WindowPage();
    tail.chapterIndex = inp.pages.length;
    if (inp.curIndex >= inp.chapterCount - 1) {
      tail.placeholder = true;
      tail.hint = '已经是最后一章';
    } else if (inp.nextText.length === 0) {
      tail.placeholder = true;
      tail.hint = '正在加载下一章';
    } else {
      tail.text = inp.nextText;
      tail.title = inp.nextTitle;
    }
    // 尾槽的标题也进 key（同 §1.6）
    tail.key = SLOT_TAIL + '_' + ReaderWindow.fnv1a(tail.text + '|' + tail.hint + '|' + tail.title);
    out.push(tail);

    return out;
  }

  /**
   * 窗口下标 → 章内页号。
   *
   * @return −1 = 头槽；`pagesLen` = 尾槽；其余 = 本章页号
   */
  static toChapterIndex(i: number, pagesLen: number): number {
    return i - ReaderWindow.base();
  }

  /**
   * FNV-1a 32 位指纹。
   *
   * 用移位加法代替乘法：`h * 16777619` 会超出 2^53 丢精度，
   * 而 `h + (h<<1) + (h<<4) + (h<<7) + (h<<8) + (h<<24)` 等价于
   * 模 2^32 的 16777619 乘法，中间值不超 2^53，最后 `>>> 0` 截成无符号 32 位。
   */
  static fnv1a(s: string): string {
    let h: number = 0x811c9dc5;
    for (let i = 0; i < s.length; i++) {
      h = h ^ s.charCodeAt(i);
      h = (h + (h << 1) + (h << 4) + (h << 7) + (h << 8) + (h << 24)) >>> 0;
    }
    return h.toString(16);
  }
}
