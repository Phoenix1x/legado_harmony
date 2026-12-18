/**
 * 正文点击的翻页分区（纯函数）。
 *
 * ## 为什么用坐标分区而不是叠九层热区
 *
 * 叠九层透明热区会和 Swiper 的滑动手势抢触摸事件，
 * 表现是「滑动偶尔失灵」。坐标分区没有额外节点，不抢事件。
 *
 * ## 分界按「正文区实际尺寸」算，不按正文宽度算
 *
 * 横向分界要用**正文区的宽度**（含左右内边距），不是正文文字的宽度。
 * 展开态正文一旦限宽（比如原来限 640vp），用文字宽度算出来的分界
 * 就只覆盖中间那一段，两边点不动——表现是「点左边不翻页」。
 *
 * ## 两种分区模式（2026-10-23 新增可切换）
 *
 * ### 经典（TAP_MODE_CLASSIC，默认）
 *
 * ```
 * ┌─────────┬─────────┬─────────┐
 * │ 下一页  │ 下一页  │ 下一页  │
 * ├─────────┼─────────┼─────────┤
 * │ 上一页  │  菜单   │ 下一页  │   ← 只有「左中」「中中」两个格子特殊
 * ├─────────┼─────────┼─────────┤
 * │ 下一页  │ 下一页  │ 下一页  │
 * └─────────┴─────────┴─────────┘
 * ```
 *
 * 理由：读书时手指停在屏幕上半部或底部边缘的概率很高，那些位置划给
 * 「下一页」最不容易误触；想回上一页就把手指放到左侧中间——一个明确的、
 * 需要刻意去够的位置。
 *
 * ### 左侧回翻（TAP_MODE_SIDES）
 *
 * ```
 * ┌─────────┬─────────┬─────────┐
 * │ 上一页  │ 下一页  │ 下一页  │
 * ├─────────┼─────────┼─────────┤
 * │ 上一页  │  菜单   │ 下一页  │   ← 整个左列回翻
 * ├─────────┼─────────┼─────────┤
 * │ 上一页  │ 下一页  │ 下一页  │
 * └─────────┴─────────┴─────────┘
 * ```
 *
 * 理由：符合「左侧=回退」的翻书心智。经典模式里左上/左下是下一页，
 * 第一次用的用户想回翻本能点左侧，结果往前跳。
 *
 * 两种模式都保留「中中=菜单」，切换只影响左列的两角。
 */

import { PAD_TOP, PAD_BOTTOM } from './ReaderConst';

/** 点击落在哪个格子里 */
export enum TapZone {
  /** 上一页 */
  PREV = 0,
  /** 打开菜单 */
  MENU = 1,
  /** 下一页 */
  NEXT = 2
}

/** 经典九宫格：只有左中回翻 */
export const TAP_MODE_CLASSIC: number = 0;
/** 左侧回翻：整个左列回翻 */
export const TAP_MODE_SIDES: number = 1;
/** 模式数量。菜单里的选项卡和持久化校验都用它 */
export const TAP_MODE_COUNT: number = 2;
/** 模式文案（阅读菜单里显示） */
export const TAP_MODE_NAMES: string[] = ['九宫格', '左侧回翻'];

export class BodyTap {
  /**
   * 判断点击落在哪个格子。
   *
   * @param x 点击横坐标（相对**正文区**，即带 padding 的整页 Column）
   * @param y 点击纵坐标（相对**正文区**）
   * @param viewW 正文区宽度（vp，含左右内边距）——横向三分用它
   * @param viewH 正文区高度（vp，含上下内边距）——纵向三分用它
   * @param mode 分区模式，见 TAP_MODE_*。默认经典九宫格
   */
  static zone(x: number, y: number, viewW: number, viewH: number,
    mode: number = TAP_MODE_CLASSIC): TapZone {
    const thirdW: number = viewW / 3;
    const thirdH: number = viewH / 3;
    const midRow: boolean = y >= thirdH && y <= thirdH * 2;
    if (midRow && x < thirdW) {
      return TapZone.PREV;
    }
    if (midRow && x <= thirdW * 2) {
      return TapZone.MENU;
    }
    // 左侧回翻：左列的两角也算上一页（中中仍是菜单，已在上面拦掉）
    if (mode === TAP_MODE_SIDES && x < thirdW) {
      return TapZone.PREV;
    }
    return TapZone.NEXT;
  }
}
