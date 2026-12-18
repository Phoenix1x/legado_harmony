/**
 * 探针 38 / 39：测试夹具的造与清。
 *
 * ## 为什么要有这一项
 *
 * AGENTS.md §5 记着两个真实的坑：
 *
 * - 探针 34 把**真实书源 URL** 当夹具 → `DELETE ... WHERE url=?` 把用户的真书源删了
 * - 探针 35 借用户书架上**真有的那本书** → 跑完把阅读进度抹成「第 1 章 · 偏移 0」
 *
 * 结论是「探针不能拿用户的真实数据当夹具」。光写一条注意事项不够——
 * 每次测试都去翻用户的书，既脏又不可重复。
 *
 * 现在夹具由 `test/Fixture.ets` 造：假域名、假章节、正文预填进
 * `content_cache`，**不联网也不碰用户数据**。
 *
 * 这一项要盖住三件事：
 * 1. 夹具造得出来（书源 / 书 / 章节都落了库）
 * 2. **正文真的不联网就能读到**（`fetchContent` 命中缓存，且内容一字不差）
 * 3. **确定性**：同一个 key 重复造，书的数量不变（不会越造越多）
 *
 * 第 2 条是夹具能用来做 UI 自动化的前提——
 * 正文格式固定（`第NN章-第NN行 …`），自动化才能按文字精确断言。
 */

import { common } from '@kit.AbilityKit';
import { JsvmResult } from './JsvmProbe';
import { Fixture, FixtureOpts, FixtureBook, FIXTURE_MARK } from 'appcore';
import { BookService } from 'appcore';
import { BookSource, Chapter } from 'appcore';
import { ChapterIndex } from 'appcore';
import { ChapterNo } from 'appcore';
import { Db } from 'appcore';

export class FixtureProbe {
  /**
   * 探针 38：造一本夹具书并验证。
   *
   * 默认造 **3 章 × 每章 1 行**——内容仅一行，测跨章切换最省事。
   */
  static async make(ctx: common.UIAbilityContext): Promise<JsvmResult> {
    const r: JsvmResult = new JsvmResult();
    const checks: string[] = [];
    let failed: number = 0;
    const need = (cond: boolean, name: string): void => {
      if (cond) {
        checks.push(name + '=OK');
      } else {
        checks.push(name + '=FAIL');
        failed++;
      }
    };

    const opts: FixtureOpts = new FixtureOpts();
    opts.chapters = 3;
    opts.linesPerChapter = 1;   // 内容仅一行
    opts.charsPerLine = 20;

    try {
      const fb: FixtureBook = await Fixture.make(ctx, opts);

      need(fb.sourceId > 0, '书源已建 id=' + fb.sourceId);
      need(fb.bookId > 0, '书已建 id=' + fb.bookId);
      need(fb.chapterUrls.length === opts.chapters, '章节数=' + fb.chapterUrls.length);

      // 章节表里真能查到
      const chapters: Chapter[] = await BookService.loadChapters(fb.bookId);
      need(chapters.length === opts.chapters, '章节表读到=' + chapters.length + ' 章');
      need(chapters.length > 0 && chapters[0].name === Fixture.chapterName(1),
        '首章名=' + (chapters.length > 0 ? chapters[0].name : '无'));

      // **不联网也能读到正文**——夹具能用来做 UI 自动化的前提
      const src: BookSource | undefined = await BookService.getSource(fb.sourceId);
      need(src !== undefined, '书源可读');
      if (src !== undefined && chapters.length > 0) {
        const body: string = await BookService.fetchContent(src, chapters[0].url, fb.bookId, false);
        const want: string = Fixture.chapterBody(1, opts.linesPerChapter, opts.charsPerLine);
        need(body === want, '正文与夹具一字不差（' + body.length + '/' + want.length + ' 字）');
        need(body.indexOf('第01章-第01行') >= 0, '正文行首标记正确');
      }

      // 确定性：同一个 key 重复造，不多出第二本书
      const before: number = await FixtureProbe.countFixtureBooks();
      await Fixture.make(ctx, opts);
      const after: number = await FixtureProbe.countFixtureBooks();
      need(before === after, '重复造幂等（书数 ' + before + '→' + after + '）');

      // ---- 另一本：目录里含卷名/公告，验证「卷名跳过 + 实际章号」 ----
      // 默认 3 章 + 2 个卷名 + 1 个公告 = 6 行；可读序列应为 4 行。
      const vOpts: FixtureOpts = new FixtureOpts();
      vOpts.key = 'volume';
      vOpts.bookName = FIXTURE_MARK + ' 卷名测试书';
      vOpts.chapters = 3;
      vOpts.withVolume = true;
      const vBook: FixtureBook = await Fixture.make(ctx, vOpts);
      const vChapters: Chapter[] = await BookService.loadChapters(vBook.bookId);
      need(vChapters.length === 6, '卷名目录行=' + vChapters.length);
      const ci: ChapterIndex = ChapterIndex.build(vChapters);
      need(ci.readable.length === 4, '可读序列=' + ci.readable.length);
      need(ci.readableOf(0) < 0, '第一卷=卷名');
      need(ci.readableOf(1) >= 0, '第1章=可读');
      need(ChapterNo.lastNo(vChapters) === 3, '末章往前找到第3章=' + ChapterNo.lastNo(vChapters));

      r.summary = '夹具书已就绪：' + opts.chapters + ' 章 × ' + opts.linesPerChapter + ' 行，'
        + '书名「' + opts.bookName + '」（书 id ' + fb.bookId + '）；'
        + '另有卷名书「' + vOpts.bookName + '」（书 id ' + vBook.bookId + '）';
    } catch (e) {
      failed++;
      checks.push('异常=FAIL');
      r.summary = '造夹具失败: ' + (e as Error).message;
    }

    r.ok = failed === 0;
    r.detail = checks.join('\n');
    return r;
  }

  /**
   * 探针 39：清掉所有夹具书。
   *
   * 测试跑完调一下，用户的书架就不被夹具污染。
   */
  static async clean(ctx: common.UIAbilityContext): Promise<JsvmResult> {
    const r: JsvmResult = new JsvmResult();
    const checks: string[] = [];
    let failed: number = 0;
    const need = (cond: boolean, name: string): void => {
      if (cond) {
        checks.push(name + '=OK');
      } else {
        checks.push(name + '=FAIL');
        failed++;
      }
    };
    try {
      const n: number = await Fixture.cleanup(ctx);
      const left: number = await FixtureProbe.countFixtureBooks();
      need(left === 0, '残留夹具书=' + left);
      r.summary = '已清理 ' + n + ' 本夹具书';
    } catch (e) {
      failed++;
      checks.push('异常=FAIL');
      r.summary = '清理失败: ' + (e as Error).message;
    }
    r.ok = failed === 0;
    r.detail = checks.join('\n');
    return r;
  }

  /** 书架上现在有几本夹具书 */
  private static async countFixtureBooks(): Promise<number> {
    const rows = await Db.get().query('SELECT id FROM book WHERE name LIKE ?', ['%' + FIXTURE_MARK + '%']);
    return rows.length;
  }
}
