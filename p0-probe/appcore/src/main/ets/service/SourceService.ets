/**
 * 书源导入/解析。
 *
 * ## 为什么单独一层
 *
 * 解析（JSON → BookSource）和网络（订阅 URL）都不属于 BookService 的业务编排，
 * 但页面也不该自己写 `JSON.parse` + 字段映射——那份映射一旦和
 * `Models.ets` / `Db.ets` 的列名错位，就是「书源导进来了但搜索 0 条」。
 * 放在这里，导入只有一条路径。
 *
 * ## 支持的三种输入形态
 *
 * 1. **单个书源对象**：`{"bookSourceName": "...", ...}`
 * 2. **书源数组**：`[{...}, {...}]`（legado 导出的标准形态）
 * 3. **包一层**：`{"bookSources": [{...}]}`（部分订阅链接这么给）
 *
 * ## 刻意不做的事
 *
 * - 不做字段补全/猜测：缺 `bookSourceName` 或 `bookSourceUrl` 直接跳过并报原因，
 *   不猜「也许第一个 URL 就是」。
 * - 不导入非文本书源（`bookSourceType != 0`）：本项目没有音频/图片书阅读器，
 *   导进来只会在搜索时抛错。
 * - 暂不落 `header` / `loginUrl` / `bookSourceType` 等字段（见
 *   docs/legado-harmony-scope-locked.md §六·补）。导入时忽略，不影响搜索链路。
 */

import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BookSource } from '../data/Models';
import { Db } from '../data/Db';
import { BookService } from './BookService';
import { USER_AGENT } from '../engine/HttpFetch';

const DOMAIN: number = 0x0F0F;
const TAG: string = 'SourceService';

/**
 * legado 书源 JSON 里我们会读的字段。
 *
 * 全部可选：真实书源字段差异极大（27 个字段里各家只写一部分），
 * 缺字段是常态，不是错误。
 */
interface RawSource {
  bookSourceName?: string;
  bookSourceUrl?: string;
  bookSourceType?: number;
  enabled?: boolean;
  searchUrl?: string;
  exploreUrl?: string;
  header?: string | Object;
  ruleSearch?: Object;
  ruleBookInfo?: Object;
  ruleToc?: Object;
  ruleContent?: Object;
}

/** `{"bookSources": [...]}` 形态的订阅包 */
interface RawBundle {
  bookSources?: RawSource[];
}

/** 解析结果：能导的 + 跳过的（带原因） */
export class ParseOutcome {
  sources: BookSource[] = [];
  /** 每条是「书名/源名：原因」 */
  skipped: string[] = [];
}

/** 导入结果，给页面拼一句话提示 */
export class ImportResult {
  added: number = 0;
  replaced: number = 0;
  skipped: number = 0;
  /** 跳过原因，最多显示前几条 */
  messages: string[] = [];

  summary(): string {
    let s: string = '新增 ' + this.added + ' 个';
    if (this.replaced > 0) {
      s = s + '，覆盖 ' + this.replaced + ' 个';
    }
    if (this.skipped > 0) {
      s = s + '，跳过 ' + this.skipped + ' 个';
    }
    if (this.messages.length > 0) {
      s = s + '（' + this.messages[0] + (this.messages.length > 1 ? ' 等' : '') + '）';
    }
    return s;
  }

  ok(): boolean {
    return this.added + this.replaced > 0;
  }
}

export class SourceService {
  /**
   * 解析书源 JSON。不联网、不落库，纯函数式。
   *
   * @throws 内容为空 / JSON 语法错误 / 顶层类型不认识
   */
  static parse(raw: string): ParseOutcome {
    const text: string = raw.trim();
    if (text.length === 0) {
      throw new Error('内容为空');
    }
    const out: ParseOutcome = new ParseOutcome();
    if (text.startsWith('[')) {
      const arr: RawSource[] = JSON.parse(text) as RawSource[];
      SourceService.collect(arr, out);
      return out;
    }
    if (!text.startsWith('{')) {
      throw new Error('不是 JSON：开头应为 { 或 [');
    }
    const bundle: RawBundle = JSON.parse(text) as RawBundle;
    if (bundle.bookSources !== undefined && bundle.bookSources.length > 0) {
      SourceService.collect(bundle.bookSources, out);
      return out;
    }
    const one: RawSource = JSON.parse(text) as RawSource;
    SourceService.collect([one], out);
    return out;
  }

  /** 解析 + 落库 */
  static async importJson(raw: string): Promise<ImportResult> {
    return await SourceService.saveAll(SourceService.parse(raw));
  }

  /**
   * 订阅链接：拉回来再按同一套规则导入。
   *
   * 为什么用异步 `request` 而不是 `requestSync`：
   * `requestSync` 会阻塞到响应返回（AGENTS.md 禁区 9），放在页面线程上
   * 拉一个几百 KB 的订阅会把 UI 冻住。这里只拉一次文本，异步足够。
   */
  static async importFromUrl(url: string): Promise<ImportResult> {
    const text: string = await SourceService.fetchText(url);
    return await SourceService.importJson(text);
  }

  private static async fetchText(url: string): Promise<string> {
    const target: string = url.trim();
    if (target.length === 0) {
      throw new Error('链接为空');
    }
    if (target.indexOf('http://') !== 0 && target.indexOf('https://') !== 0) {
      throw new Error('链接必须以 http:// 或 https:// 开头');
    }
    const client: http.HttpRequest = http.createHttp();
    try {
      const resp: http.HttpResponse = await client.request(target, {
        method: http.RequestMethod.GET,
        connectTimeout: 15000,
        readTimeout: 15000,
        expectDataType: http.HttpDataType.STRING,
        header: {
          'User-Agent': USER_AGENT
        }
      });
      const code: number = typeof resp.responseCode === 'number' ? resp.responseCode : 0;
      if (code !== 200) {
        throw new Error('HTTP ' + code);
      }
      const body: string = String(resp.result);
      if (body.length === 0) {
        throw new Error('响应为空');
      }
      hilog.info(DOMAIN, TAG, '订阅拉取成功 %{public}d 字节', body.length);
      return body;
    } finally {
      client.destroy();
    }
  }

  /** 逐个落库；同 URL 视为覆盖（saveSource 内部就是先删后插） */
  private static async saveAll(parsed: ParseOutcome): Promise<ImportResult> {
    const r: ImportResult = new ImportResult();
    r.skipped = parsed.skipped.length;
    r.messages = parsed.skipped.slice();
    if (parsed.sources.length === 0) {
      return r;
    }
    const existing: BookSource[] = await BookService.listSourcesAll();
    const known: Map<string, number> = new Map<string, number>();
    for (let i = 0; i < existing.length; i++) {
      known.set(existing[i].url, existing[i].id);
    }
    // 整个导入包在一个事务里。
    //
    // 导入 300 个源 = 300 次 SELECT + 300 次 INSERT/UPDATE；不开事务时
    // SQLite 每条都要 fsync，实测「点导入后要等好几秒」。事务里 fsync 只做一次。
    // 单个源入库失败不该中断整包，所以 try/catch 仍在循环内部。
    const db: Db = Db.get();
    let inTx: boolean = false;
    try {
      await db.begin();
      inTx = true;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '开事务失败，退回逐条写入: %{public}s', (e as Error).message);
    }
    for (let i = 0; i < parsed.sources.length; i++) {
      const s: BookSource = parsed.sources[i];
      try {
        await BookService.saveSource(s);
        if (known.has(s.url)) {
          r.replaced++;
        } else {
          r.added++;
          known.set(s.url, 1);
        }
      } catch (e) {
        r.skipped++;
        r.messages.push(s.name + '：入库失败 ' + (e as Error).message);
      }
    }
    if (inTx) {
      try {
        await db.commit();
      } catch (e) {
        await db.rollback();
        hilog.error(DOMAIN, TAG, '导入事务提交失败，已回滚: %{public}s', (e as Error).message);
        throw new Error('导入失败（已回滚）: ' + (e as Error).message);
      }
    }
    hilog.info(DOMAIN, TAG, '导入完成 %{public}s', r.summary());
    return r;
  }

  /** 把一批原始对象映射成 BookSource，不合规的记原因 */
  private static collect(list: RawSource[], out: ParseOutcome): void {
    if (list === undefined || list === null) {
      return;
    }
    for (let i = 0; i < list.length; i++) {
      SourceService.mapOne(list[i], out);
    }
  }

  private static mapOne(raw: RawSource, out: ParseOutcome): void {
    if (raw === undefined || raw === null) {
      out.skipped.push('第 ' + (out.sources.length + out.skipped.length + 1) + ' 项不是对象');
      return;
    }
    const name: string = SourceService.textOf(raw.bookSourceName).trim();
    const url: string = SourceService.textOf(raw.bookSourceUrl).trim();
    if (name.length === 0) {
      out.skipped.push('有一项缺 bookSourceName');
      return;
    }
    if (url.length === 0) {
      out.skipped.push(name + '：缺 bookSourceUrl');
      return;
    }
    const type: number = raw.bookSourceType === undefined || raw.bookSourceType === null
      ? 0 : Number(raw.bookSourceType);
    if (type !== 0) {
      out.skipped.push(name + '：非文本书源（bookSourceType=' + type + '）');
      return;
    }

    const s: BookSource = new BookSource();
    s.name = name;
    s.url = url;
    s.searchUrl = SourceService.textOf(raw.searchUrl);
    s.exploreUrl = SourceService.textOf(raw.exploreUrl);
    s.header = SourceService.headerText(raw.header);
    s.ruleSearch = SourceService.ruleJson(raw.ruleSearch);
    s.ruleBookInfo = SourceService.ruleJson(raw.ruleBookInfo);
    s.ruleToc = SourceService.ruleJson(raw.ruleToc);
    s.ruleContent = SourceService.ruleContentJson(raw.ruleContent);
    s.enabled = raw.enabled === undefined || raw.enabled === null ? true : raw.enabled;
    out.sources.push(s);
  }

  /** 规则对象 → JSON 字符串；缺省给 `{}`（引擎见到空对象会返回空结果，不会崩） */
  private static ruleJson(rule: Object | undefined): string {
    if (rule === undefined || rule === null) {
      return '{}';
    }
    return JSON.stringify(rule);
  }

  /**
   * 正文规则单独处理。
   *
   * 兼容书源里 `ruleContent` 直接写成字符串（不带 `{"content": ...}` 外壳）的写法，
   * 这种源在 legado 里可用；如果原样 stringify 会变成 `"规则文本"`，
   * 引擎按对象取 `content` 字段就取不到。
   */
  private static ruleContentJson(rule: Object | undefined): string {
    if (rule === undefined || rule === null) {
      return '{}';
    }
    if (typeof rule === 'string') {
      return '{"content":' + JSON.stringify(rule) + '}';
    }
    return JSON.stringify(rule);
  }

  private static textOf(v: string | undefined): string {
    if (v === undefined || v === null) {
      return '';
    }
    return String(v);
  }

  /**
   * 书源 header：legado 里是字符串，但实际 JSON 里两种写法都有
   * （字符串 `"{\"Referer\":...}"` 或直接对象）。统一存成 JSON 文本。
   *
   * 含 `@js:` / `<js>` 的动态 header 这里原样保留，但请求层不会执行它
   * （ArkTS 侧没有 JS 求值），会在发送时按「无自定义头」降级。
   */
  private static headerText(h: string | Object | undefined): string {
    if (h === undefined || h === null) {
      return '';
    }
    if (typeof h === 'string') {
      return String(h).trim();
    }
    try {
      return JSON.stringify(h);
    } catch (e) {
      return '';
    }
  }
}
