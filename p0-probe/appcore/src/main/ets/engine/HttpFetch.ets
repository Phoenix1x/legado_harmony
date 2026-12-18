/**
 * 同步 HTTP 抓取（可复用版）。
 *
 * 从旧的 probe/HttpHelper.ets 抽出来的（那个转发层已随探针精简删除），原因是缓存层需要**原始字节**之外的
 * 中间形态：先拿到字节 → 判断能否解码 → 再决定要不要写缓存。
 * 把「取字节」和「解码」拆成两步，两边都能复用。
 *
 * 三条硬约束（都是实测踩出来的，别删）：
 *
 * 1. **必须带 User-Agent**。
 *    很多站点对无 UA 请求返回**空内容且 HTTP 200**，看起来像解析失败，
 *    实际是根本没拿到内容（见 AGENTS.md §1.2）。
 *
 * 2. **主路径用 ARRAY_BUFFER**。
 *    `requestSync` 的 `HttpResponse` 只有 result / resultType / responseCode，
 *    **没有 headers**，拿不到 `Content-Type: charset`。
 *    要 STRING 的话系统按默认编码解码，GBK 站点直接乱码。
 *    所以拿原始字节自己嗅探 charset 再解码。
 *
 * 3. **STRING 兜底不能删**。
 *    实测跟随 302 重定向时 ARRAY_BUFFER 模式会返回
 *    `{result: undefined, responseCode: 0}`（不抛异常，只是没数据），
 *    同一 URL 用 STRING 模式却正常。所以 ARRAY_BUFFER 拿不到就退回 STRING
 *    （牺牲编码嗅探，至少能拿到内容）。
 */

import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';

/**
 * 统一 UA。删掉它 → 「空响应但 HTTP 200」，见文件头约束 1。
 *
 * 导出给 `SourceService` 的订阅拉取复用，避免两处各写一份、日后只改了一处。
 */
export const USER_AGENT: string =
  'Mozilla/5.0 (Linux; Android 12; HarmonyOS) AppleWebKit/537.36 (KHTML, like Gecko)';

/** 扫前 4 KB 找 charset 声明。找不到就按 UTF-8。 */
function sniffCharset(bytes: Uint8Array): string {
  const n: number = Math.min(bytes.length, 4096);
  let head: string = '';
  for (let i = 0; i < n; i++) {
    head += String.fromCharCode(bytes[i]);
  }
  const m: RegExpExecArray | null = /charset\s*=\s*["']?([\w-]+)/i.exec(head);
  if (m === null) {
    return 'utf-8';
  }
  let cs: string = m[1].toLowerCase();
  // gb2312 是 gbk 的子集，用 gbk 解更稳
  if (cs === 'gb2312' || cs === 'gb_2312-80') {
    cs = 'gbk';
  }
  return cs;
}

/** 把异常压成一行，保留 code（网络错误码是定位问题的第一手信息）。 */
function errText(e: Object | undefined): string {
  if (e === undefined || e === null) {
    return 'undefined';
  }
  const be = e as Record<string, Object>;
  const parts: string[] = [];
  const code = be['code'];
  if (code !== undefined) {
    parts.push('code=' + String(code));
  }
  const name = be['name'];
  if (name !== undefined) {
    parts.push('name=' + String(name));
  }
  const msg = be['message'];
  if (msg !== undefined) {
    parts.push('msg=' + String(msg));
  }
  return parts.length === 0 ? String(e) : parts.join(' ');
}

/**
 * 「原始」抓取结果：只保证「拿到了什么」，不保证能读。
 *
 * 当 `text` 非空时表示走的是 STRING 兜底，此时 `bytes` 不可用——
 * 解码时直接拿 `text`，并把 charset 记为 `system-default`，
 * 与改造前的观测值保持完全一致（探针 21 的历史数据可比）。
 */
export class RawFetch {
  ok: boolean = false;
  bytes: Uint8Array | undefined = undefined;
  text: string = '';
  code: number = 0;
  codeRaw: string = '';
  resultType: string = '';
  /** arraybuffer | string(fallback) */
  mode: string = '';
  error: string = '';
}

/** 解码后的抓取结果（字段与改造前的 FetchResult 完全一致）。 */
export class FetchResult {
  ok: boolean = false;
  body: string = '';
  charset: string = '';
  bytes: number = 0;
  code: number = 0;
  codeRaw: string = '';
  resultType: string = '';
  error: string = '';
  mode: string = '';
}

/**
 * 合并请求头：统一 UA + 书源自定义 header。
 *
 * 书源的 header 是 JSON 文本（`{"Referer":"..."}`）。传进来是非法 JSON、
 * 或以 `@js:` / `<js>` 开头的动态 header，一律忽略（ArkTS 侧求值不了 JS），
 * 退回只有 UA 的基线行为——保证「有头更好，没头也不能崩」。
 */
export function buildHeaders(extra: string): Object {
  const base: Record<string, string> = {
    'User-Agent': USER_AGENT
  };
  const text: string = extra === undefined || extra === null ? '' : String(extra).trim();
  if (text.length > 0 && text.charAt(0) === '{') {
    try {
      const parsed: Record<string, string> = JSON.parse(text) as Record<string, string>;
      const keys: string[] = Object.keys(parsed);
      for (let i = 0; i < keys.length; i++) {
        base[keys[i]] = String(parsed[keys[i]]);
      }
    } catch (e) {
      // header 写坏了不影响请求：只带 UA 继续
    }
  }
  return base;
}

/** 发一次请求，拿指定数据类型的结果。永不抛异常。 */
function requestOnce(url: string, timeoutMs: number, dataType: http.HttpDataType,
                     header: Object): RawFetch {
  const r = new RawFetch();
  const client: http.HttpRequest = http.createHttp();
  try {
    const resp: http.HttpResponse = client.requestSync(url, {
      method: http.RequestMethod.GET,
      connectTimeout: timeoutMs,
      readTimeout: timeoutMs,
      expectDataType: dataType,
      header: header
    });
    r.code = typeof resp.responseCode === 'number' ? resp.responseCode : 0;
    r.codeRaw = String(resp.responseCode);
    r.resultType = String(resp.resultType);
    const raw = resp.result;

    if (dataType === http.HttpDataType.STRING) {
      r.mode = 'string';
      if (typeof raw === 'string' && raw.length > 0) {
        r.text = raw;
        r.ok = true;
      } else {
        r.error = 'string mode: empty result';
      }
      return r;
    }

    r.mode = 'arraybuffer';
    if (raw instanceof ArrayBuffer) {
      const bytes: Uint8Array = new Uint8Array(raw);
      r.bytes = bytes;
      r.ok = bytes.length > 0;
      if (!r.ok) {
        r.error = 'arraybuffer mode: empty body';
      }
    } else {
      r.error = 'result is not ArrayBuffer: ' + typeof raw;
    }
  } catch (e) {
    r.error = errText(e as Object);
  } finally {
    client.destroy();
  }
  return r;
}

/**
 * 同步取原始内容。永不抛异常——失败靠 `ok` / `error` 判断。
 *
 * 调这个就要自己负责解码（或写缓存）。只想拿文本用 `fetchSync`。
 */
export function fetchRaw(url: string, timeoutMs: number, headerJson: string = ''): RawFetch {
  const header: Object = buildHeaders(headerJson);
  const first: RawFetch = requestOnce(url, timeoutMs, http.HttpDataType.ARRAY_BUFFER, header);
  if (first.ok) {
    return first;
  }
  // ARRAY_BUFFER 拿不到（常见于 302 重定向）→ 退回 STRING
  const second: RawFetch = requestOnce(url, timeoutMs, http.HttpDataType.STRING, header);
  if (second.ok) {
    second.error = '';   // 已成功，清掉首次失败的痕迹
    second.mode = 'string(fallback)';
    return second;
  }
  // 两种都失败：把两条错误都带上，便于定位
  first.error = first.error + ' | fallback: ' + second.error;
  return first;
}

/** 把原始结果解码成文本（自动嗅探 GBK / Big5 / UTF-8）。 */
export function decodeBody(raw: RawFetch): FetchResult {
  const r = new FetchResult();
  r.code = raw.code;
  r.codeRaw = raw.codeRaw;
  r.resultType = raw.resultType;
  if (!raw.ok) {
    r.mode = raw.mode;
    r.error = raw.error;
    return r;
  }

  // STRING 兜底路径：系统已经解码过，不再嗅探
  if (raw.text.length > 0) {
    r.mode = raw.mode;
    r.body = raw.text;
    r.charset = 'system-default';
    r.bytes = raw.text.length;
    r.ok = true;
    return r;
  }

  const bytes: Uint8Array | undefined = raw.bytes;
  if (bytes === undefined) {
    r.mode = raw.mode;
    r.error = 'empty body';
    return r;
  }
  r.mode = 'arraybuffer';
  r.bytes = bytes.length;
  r.charset = sniffCharset(bytes);
  try {
    const decoder: util.TextDecoder = util.TextDecoder.create(r.charset);
    r.body = decoder.decodeToString(bytes);
  } catch (e) {
    r.charset = 'utf-8(fallback)';
    const decoder2: util.TextDecoder = util.TextDecoder.create('utf-8');
    r.body = decoder2.decodeToString(bytes);
  }
  r.ok = r.body.length > 0;
  if (!r.ok) {
    r.error = 'arraybuffer mode: empty body';
  }
  return r;
}

/**
 * 把一段字节按嗅探到的 charset 解码成文本。
 *
 * 给异步 HTTP 用（多书源并发搜索）：异步响应只有 bytes，
 * 解码规则必须和同步路径完全一致（GBK/Big5 站点不能变乱码）。
 */
export function decodeBytes(bytes: Uint8Array): string {
  const charset: string = sniffCharset(bytes);
  try {
    const decoder: util.TextDecoder = util.TextDecoder.create(charset);
    return decoder.decodeToString(bytes);
  } catch (e) {
    const decoder2: util.TextDecoder = util.TextDecoder.create('utf-8');
    return decoder2.decodeToString(bytes);
  }
}

/** 一步到位的同步取文本，自动解码。永不抛异常。 */
export function fetchSync(url: string, timeoutMs: number, headerJson: string = ''): FetchResult {
  return decodeBody(fetchRaw(url, timeoutMs, headerJson));
}
