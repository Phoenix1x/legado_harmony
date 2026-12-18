/**
 * 单元测试：正文点击的九宫格分区（`reader/BodyTap.ets`）。
 *
 * ## 为什么要有
 *
 * 分区分界算错 = 「点左边不翻页」「点中间不开菜单」。
 * 之前踩过一次：横向分界按**正文文字宽度**算，而展开态正文限宽 640vp，
 * 结果分界只覆盖中间那段，两边点不动（AGENTS.md §5）。
 *
 * 所以必须钉死：**横向按正文区宽度三分，纵向按正文区高度三分**。
 */

import { describe, it, expect } from '@ohos/hypium';
import { BodyTap, TapZone, TAP_MODE_CLASSIC, TAP_MODE_SIDES } from 'appcore';

const W: number = 1080;
const H: number = 2444;

export default function bodyTapTest() {
  describe('BodyTap', () => {

    it('中中格→菜单', 0, () => {
      expect(BodyTap.zone(W / 2, H / 2, W, H)).assertEqual(TapZone.MENU);
    });

    it('左中格→上一页', 0, () => {
      expect(BodyTap.zone(W / 6, H / 2, W, H)).assertEqual(TapZone.PREV);
    });

    it('右中格→下一页', 0, () => {
      expect(BodyTap.zone(W * 5 / 6, H / 2, W, H)).assertEqual(TapZone.NEXT);
    });

    it('上排与下排全部→下一页', 0, () => {
      // 上排
      expect(BodyTap.zone(W / 6, H / 6, W, H)).assertEqual(TapZone.NEXT);
      expect(BodyTap.zone(W / 2, H / 6, W, H)).assertEqual(TapZone.NEXT);
      expect(BodyTap.zone(W * 5 / 6, H / 6, W, H)).assertEqual(TapZone.NEXT);
      // 下排
      expect(BodyTap.zone(W / 6, H * 5 / 6, W, H)).assertEqual(TapZone.NEXT);
      expect(BodyTap.zone(W / 2, H * 5 / 6, W, H)).assertEqual(TapZone.NEXT);
      expect(BodyTap.zone(W * 5 / 6, H * 5 / 6, W, H)).assertEqual(TapZone.NEXT);
    });

    it('横向分界按正文区宽度，不受文字宽度影响', 0, () => {
      // 同样宽度的正文区，分界位置必须一致
      const a: TapZone = BodyTap.zone(100, H / 2, W, H);
      const b: TapZone = BodyTap.zone(100, H / 2, 600, H);
      expect(a).assertEqual(b);
      // 正文区宽 600 时，左三分之一是 200 → 100 在左中
      expect(b).assertEqual(TapZone.PREV);
    });

    it('纵向分界按正文区高度', 0, () => {
      // 正文区高 300 时，纵向三分是 100/200 → 150 在中排
      expect(BodyTap.zone(W / 6, 150, W, 300)).assertEqual(TapZone.PREV);
      // 50 在上排
      expect(BodyTap.zone(W / 6, 50, W, 300)).assertEqual(TapZone.NEXT);
    });

    // ---- 两种分区模式（2026-10-23 新增可切换）----

    it('经典九宫格：左上/左下→下一页', 0, () => {
      expect(BodyTap.zone(W / 6, H / 6, W, H, TAP_MODE_CLASSIC)).assertEqual(TapZone.NEXT);
      expect(BodyTap.zone(W / 6, H * 5 / 6, W, H, TAP_MODE_CLASSIC)).assertEqual(TapZone.NEXT);
    });

    it('左侧回翻：整个左列→上一页', 0, () => {
      expect(BodyTap.zone(W / 6, H / 6, W, H, TAP_MODE_SIDES)).assertEqual(TapZone.PREV);
      expect(BodyTap.zone(W / 6, H / 2, W, H, TAP_MODE_SIDES)).assertEqual(TapZone.PREV);
      expect(BodyTap.zone(W / 6, H * 5 / 6, W, H, TAP_MODE_SIDES)).assertEqual(TapZone.PREV);
    });

    it('左侧回翻：中中仍是菜单，中列上下角是下一页', 0, () => {
      expect(BodyTap.zone(W / 2, H / 2, W, H, TAP_MODE_SIDES)).assertEqual(TapZone.MENU);
      expect(BodyTap.zone(W / 2, H / 6, W, H, TAP_MODE_SIDES)).assertEqual(TapZone.NEXT);
      expect(BodyTap.zone(W / 2, H * 5 / 6, W, H, TAP_MODE_SIDES)).assertEqual(TapZone.NEXT);
    });

    it('左侧回翻：右列全部→下一页', 0, () => {
      expect(BodyTap.zone(W * 5 / 6, H / 6, W, H, TAP_MODE_SIDES)).assertEqual(TapZone.NEXT);
      expect(BodyTap.zone(W * 5 / 6, H / 2, W, H, TAP_MODE_SIDES)).assertEqual(TapZone.NEXT);
      expect(BodyTap.zone(W * 5 / 6, H * 5 / 6, W, H, TAP_MODE_SIDES)).assertEqual(TapZone.NEXT);
    });

    it('默认模式 = 经典九宫格（不传 mode 与传 CLASSIC 一致）', 0, () => {
      expect(BodyTap.zone(W / 6, H / 6, W, H))
        .assertEqual(BodyTap.zone(W / 6, H / 6, W, H, TAP_MODE_CLASSIC));
    });
  });
}
