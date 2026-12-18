/**
 * 章节标题解析（纯函数）。
 *
 * ## 为什么需要它
 *
 * 目录里的「第几章」有两套完全不同的口径：
 *
 * - **目录行号**（数据库 `chapter.idx`）：包含卷名、公告、空标题等条目，
 *   是阅读页内部定位用的位置，不是书里的章号。
 * - **章节标题里的实际章号**（「第240章 风起」里的 240）：作者写作时的编号，
 *   也是用户看正文标题时认的号。
 *
 * 以前详情页/书架/阅读菜单直接显示「行号 + 1」，于是「读到第 300 章」
 * 和正文标题「第240章」对不上——目录里每夹一个卷名/公告，两套数字就差一格。
 * 现在所有「读到哪里」的展示都走这里解析出的实际章号。
 *
 * ## 为什么还要区分「卷名」
 *
 * 很多书源的目录会把分卷标题（「第一卷 风起」）也解析成章节条目。
 * 这类条目没有正文，点进去必然报「正文为空」。判出来之后：
 * - 目录页标「卷名」、不可点；
 * - 阅读页用 `ChapterIndex` 把它从可读序列里剔掉，滑动/换章自动跳过。
 *
 * 判定必须**保守**：宁可把卷名当正文（最多点进去报一次错），
 * 也不能把正文当卷名（那会直接吞掉正文，用户看不到）。
 * 所以只认明确的卷名格式，且标题里出现「章/节/回/话」时一律当正文。
 */

import { Chapter } from '../data/Models';

/** 中文数字字符 → 数值。`两` 按 2 处理（"第两百章"很常见） */
function cnDigit(ch: string): number {
  if (ch === '零' || ch === '〇') {
    return 0;
  }
  if (ch === '一') {
    return 1;
  }
  if (ch === '二' || ch === '两') {
    return 2;
  }
  if (ch === '三') {
    return 3;
  }
  if (ch === '四') {
    return 4;
  }
  if (ch === '五') {
    return 5;
  }
  if (ch === '六') {
    return 6;
  }
  if (ch === '七') {
    return 7;
  }
  if (ch === '八') {
    return 8;
  }
  if (ch === '九') {
    return 9;
  }
  return -1;
}

/**
 * 中文数字 → 阿拉伯数字。0 = 不是合法中文数字。
 *
 * 支持到「万」段：二百四十、一千零一、两百、十二、一百二十三。
 * 不追求覆盖「亿」以上的章号（现实里不存在）。
 */
function cnToNumber(text: string): number {
  if (text.length === 0) {
    return 0;
  }
  let total: number = 0;   // 「万」以上累计
  let section: number = 0; // 当前「万」段内累计
  let number: number = 0;  // 当前待乘单位的数字
  for (let i = 0; i < text.length; i++) {
    const ch: string = text.charAt(i);
    const d: number = cnDigit(ch);
    if (d >= 0) {
      number = d;
      continue;
    }
    if (ch === '万') {
      section = (section + number) * 10000;
      total += section;
      section = 0;
      number = 0;
      continue;
    }
    let unit: number = 0;
    if (ch === '十') {
      unit = 10;
    } else if (ch === '百') {
      unit = 100;
    } else if (ch === '千') {
      unit = 1000;
    } else {
      return 0; // 出现不认识的字符
    }
    if (number === 0) {
      number = 1; // 「十二」「一百一十」里的前导单位
    }
    section += number * unit;
    number = 0;
  }
  return total + section + number;
}

export class ChapterNo {
  /**
   * 从章节标题解析实际章号。
   *
   * 只认「章/节/回/话」四种单位（「卷/部/篇/集」是卷名，不是章号）。
   * 解析顺序：阿拉伯数字 → 中文数字 → 不带「第」的阿拉伯数字。
   *
   * @returns 章号（>=1）；-1 = 标题里没有章号
   */
  static parse(title: string): number {
    if (title === undefined || title === null) {
      return -1;
    }
    const t: string = String(title).trim();
    if (t.length === 0) {
      return -1;
    }
    // ① 第123章 / 第 123 节 / 第45回 / 第7话
    let m: RegExpExecArray | null = /第\s*(\d+)\s*[章节回话]/.exec(t);
    if (m !== null) {
      const n: number = parseInt(m[1], 10);
      return Number.isNaN(n) ? -1 : n;
    }
    // ② 第一百二十三章 / 第两百章 / 第十二节
    m = /第\s*([零〇一二三四五六七八九十百千万两]+)\s*[章节回话]/.exec(t);
    if (m !== null) {
      const n: number = cnToNumber(m[1]);
      if (n > 0) {
        return n;
      }
    }
    // ③ 不带「第」的：123 风起 / 45 回
    m = /(?:^|\s)(\d+)\s*[章节回话]/.exec(t);
    if (m !== null) {
      const n: number = parseInt(m[1], 10);
      return Number.isNaN(n) ? -1 : n;
    }
    return -1;
  }

  /**
   * 是否是卷名/分卷标题。
   *
   * 判定口径（刻意保守）：
   * - 空标题 → 卷名（目录里的空白行不可能有正文）
   * - 标题里出现「章/节/回/话」→ **不是**卷名（"第一卷 第1章"是一章）
   * - 「第X卷/部/篇/集」「上卷/中卷/下卷/续卷」「卷一」「正文卷」→ 卷名
   */
  static isVolume(title: string): boolean {
    if (title === undefined || title === null) {
      return true;
    }
    const t: string = String(title).trim();
    if (t.length === 0) {
      return true;
    }
    // 有章号单位的一律当正文——哪怕标题里同时带「第一卷」
    if (/[章节回话]/.test(t)) {
      return false;
    }
    // 第X卷 / 第X部 / 第X篇 / 第X集
    if (/^第\s*[0-9零〇一二三四五六七八九十百千万两]+\s*[卷部篇集]/.test(t)) {
      return true;
    }
    // 上卷 / 中卷 / 下卷 / 续卷（允许后面跟标题，如「上卷 风起」）
    if (/^(上|中|下|续)卷/.test(t)) {
      return true;
    }
    // 卷一 / 卷 2
    if (/^卷\s*[0-9零〇一二三四五六七八九十百千万两]+/.test(t)) {
      return true;
    }
    // 正文卷 / 正文卷 xxx
    if (/^正文卷/.test(t)) {
      return true;
    }
    return false;
  }

  /**
   * 全量目录里从后往前第一个可解析的章号。
   *
   * 末章常常是「番外」「后记」这类无章号条目，这时往前找最近的有号章节——
   * 比直接拿「目录总章数」当分母更接近书里的实际编号。
   *
   * @returns 章号；-1 = 全书都没有可解析的章号
   */
  static lastNo(chapters: Chapter[]): number {
    if (chapters === undefined || chapters === null) {
      return -1;
    }
    for (let i = chapters.length - 1; i >= 0; i--) {
      const n: number = ChapterNo.parse(chapters[i].name);
      if (n > 0) {
        return n;
      }
    }
    return -1;
  }
}
