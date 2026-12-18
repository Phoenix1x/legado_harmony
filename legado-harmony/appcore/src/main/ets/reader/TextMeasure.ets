/**
 * 文本测量：把 `measureTextSize` 包一层，顺手做单位换算。
 *
 * ## 为什么单独成文件
 *
 * 测量要 `UIContext.getMeasureUtils()`，普通类拿不到 UIContext，
 * 所以由页面把 UIContext 传进来。
 * 放在这儿而不是排版器里，是为了让排版器保持「无 UI 依赖」——
 * 它只通过 `TypoHooks` 拿测量结果，不认识 ArkUI。
 *
 * ## 单位陷阱（AGENTS.md §1.7）
 *
 * `measureTextSize` 的返回值是 **px**，而 `constraintWidth` 的输入是 **vp**。
 * 不换算会差 3 倍，一页会少放好几行，正文下半截全是空白。
 */

import { UIContext } from '@kit.ArkUI';

export class TextMeasure {
  /**
   * 测量一段文本渲染出来有多高（vp）。
   *
   * @param lineHeight <= 0 表示不设行高（章节标题走这条）
   * @return 高度（vp）；测量不可用时返回 -1，由排版器走估算兜底
   */
  static height(ui: UIContext, text: string, fontSize: number, lineHeight: number,
    constraintWidth: number): number {
    try {
      let size: SizeOptions;
      if (lineHeight > 0) {
        size = ui.getMeasureUtils().measureTextSize({
          textContent: text,
          fontSize: fontSize,
          lineHeight: lineHeight,
          constraintWidth: constraintWidth
        });
      } else {
        size = ui.getMeasureUtils().measureTextSize({
          textContent: text,
          fontSize: fontSize,
          constraintWidth: constraintWidth
        });
      }
      const hVal: Length | undefined = size.height;
      const hPx: number = hVal === undefined ? 0
        : (typeof hVal === 'number' ? hVal
          : (typeof hVal === 'string' ? parseFloat(hVal) : 0));
      return px2vp(hPx);
    } catch (e) {
      return -1;
    }
  }
}
