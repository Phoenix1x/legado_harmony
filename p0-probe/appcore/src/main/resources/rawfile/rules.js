/*
 * RuleEngine —— legado 书源规则语法的最小实现（L1 范围）
 *
 * 只做 HTML + CSS 选择器这一级，依赖 MiniDom。
 * 刻意不做的：@json:（L2）、@js:（L3）、java.connect / cookie（L4）。
 *
 * 实现的语法（对齐 legado AnalyzeRule 的行为）：
 *   1. @css: 前缀          —— 显式声明规则类型，L1 里可省略
 *   2. 选择器@取值          —— @text / @html / @href / @src / @attr.xxx / @attr(xxx)
 *   3. 多段下钻             —— div.list@li@a@href（逐级 selectOne）
 *   4. ## 正则替换          —— 规则##正则##替换内容
 *   5. || 备选              —— 前一个结果为空就试下一个
 *   6. {{page}} 模板        —— 只替换调用方传入的变量，不做表达式求值
 *
 * 已知与 legado 的差异（P1 要补齐）：
 *   - 不支持 :nth-child 等伪类（MiniDom 未实现）
 *   - ## 里的正则用 JS RegExp，不支持 Java 特有的 \\Q...\\E
 *   - {{}} 只做简单字符串替换，不求值
 */
var RuleEngine = (function () {
  'use strict';

  var VALUE_OPS = {
    text: 1, ownText: 1, html: 1, all: 1, href: 1, src: 1,
    content: 1, title: 1, alt: 1
  };

  /**
   * 只在顶层切分：避开引号内的 ||、方括号字符类内的 ##、括号分组内的分隔符。
   *
   * 三条必须遵守的细节（都踩过）：
   *   1. **转义字符成对跳过**。正则里的 `\(` / `\)` 不是分组，不能计深度——
   *      否则 `##（本章未完）|第\d+章[^<(]*\(第\d+/\d+页\)##` 这类规则
   *      因深度收不回 0，末尾的 ## 会被并进正则体，最后一个分支永远匹配不上。
   *   2. **方括号字符类是整体**，里面的 `(` `##` 都不算结构。
   *   3. 引号内的内容原样保留。
   */
  function splitTop(str, sep) {
    var out = [];
    var buf = '';
    var depth = 0;
    var quote = 0;
    var inClass = 0;
    for (var i = 0; i < str.length; i++) {
      var ch = str.charAt(i);
      if (ch === '\\') {
        buf += ch;
        if (i + 1 < str.length) { buf += str.charAt(i + 1); i++; }
        continue;
      }
      if (quote) {
        if (ch === quote) { quote = 0; }
        buf += ch;
        continue;
      }
      if (ch === '"' || ch === "'") { quote = ch; buf += ch; continue; }
      if (inClass) {
        if (ch === ']') { inClass = 0; }
        buf += ch;
        continue;
      }
      if (ch === '[') { inClass = 1; buf += ch; continue; }
      if (ch === '(') { depth++; }
      if (ch === ')') { depth--; if (depth < 0) { depth = 0; } }
      if (depth <= 0 && str.substr(i, sep.length) === sep) {
        out.push(buf);
        buf = '';
        i += sep.length - 1;
        continue;
      }
      buf += ch;
    }
    out.push(buf);
    return out;
  }

  // 拆 ##正则##替换
  function splitReplace(rule) {
    var parts = splitTop(rule, '##');
    if (parts.length >= 2) {
      return {
        rule: parts[0],
        pattern: parts[1],
        repl: parts.length >= 3 ? parts[2] : ''
      };
    }
    return { rule: rule, pattern: '', repl: '' };
  }

  function applyReplace(val, pattern, repl) {
    if (!pattern) {
      return val;
    }
    try {
      var re = new RegExp(pattern, 'g');
      return val.replace(re, repl);
    } catch (e) {
      return val; // 正则非法时原样返回，不中断整条规则
    }
  }

  function attrOf(node, name) {
    if (!node || !node.attrs) { return ''; }
    var v = node.attrs[name.toLowerCase()];
    return v === undefined ? '' : v;
  }

  // 取节点的某个值
  function takeValue(node, op) {
    if (!node) { return ''; }
    if (op === 'html' || op === 'all') {
      return MiniDom.htmlOf(node);
    }
    if (op === 'href') {
      return attrOf(node, 'href');
    }
    if (op === 'src') {
      return attrOf(node, 'src');
    }
    if (op === 'content') {
      return attrOf(node, 'content');
    }
    if (op === 'title') {
      return attrOf(node, 'title');
    }
    if (op === 'alt') {
      return attrOf(node, 'alt');
    }
    if (op.indexOf('attr.') === 0) {
      return attrOf(node, op.substring(5));
    }
    if (op.indexOf('attr(') === 0 && op.charAt(op.length - 1) === ')') {
      return attrOf(node, op.substring(5, op.length - 1));
    }
    return MiniDom.textOf(node);
  }

  /* ---------------- 发现页 / URL 模板 ---------------- */

  /**
   * 解析 exploreUrl 的多行格式。
   *
   * 对齐 legado `BookSourceExtensions.kt:92-95` 的精确算法：
   *   1. text.split(Regex("(&&|\\n)+"))   ← 行分隔符是 && 或 \n，连续会合并
   *   2. 每行 split("::")，取 [0] 作 name、[1] 作 url，第 3 段起丢弃
   *   3. url 为空 / 没有 :: 的行被过滤
   *
   * 与 legado 的两处有意差异（更健壮，不损兼容）：
   *   - 我们 trim 每行；legado 不 trim（title 带空格、\r 会污染 URL）
   *   - 我们兼容 CRLF；legado 只吃 \n，\r 会留在 URL 末尾
   */
  function parseExploreUrl(text) {
    var out = [];
    if (!text) { return out; }
    var t = String(text).trim();

    // 形态 2：JSON 数组（legado 的 ExploreKind 结构，字段是 title / url）
    if (t.charAt(0) === '[') {
      try {
        var arr = JSON.parse(t);
        if (Object.prototype.toString.call(arr) === '[object Array]') {
          for (var k = 0; k < arr.length; k++) {
            var it = arr[k] || {};
            var n2 = it.name !== undefined ? it.name : it.title;
            if (n2 && it.url) {
              out.push({ name: String(n2), url: String(it.url) });
            }
          }
          return out;
        }
      } catch (e) { /* 不是合法 JSON，继续按文本解析 */ }
    }

    // 形态 1：文本（`名称::URL` 多行 / && 分隔）
    var raw = t.replace(/\r/g, '');
    // 同时支持 && 与换行，连续分隔符合并（等价 legado 的 (&&|\n)+）
    var lines = raw.split(/(?:&&|\n)+/);
    for (var i = 0; i < lines.length; i++) {
      var line = lines[i].trim();
      if (!line) { continue; }
      // 必须用 split("::") 取前两段——用 indexOf 会把 "A::B::C" 的 url 取成 "B::C"，
      // legado 只取 [1]，第三段起丢弃
      var seg = line.split('::');
      if (seg.length < 2) { continue; }
      var name = seg[0].trim();
      var url = seg[1].trim();
      if (name && url) {
        out.push({ name: name, url: url });
      }
    }
    return out;
  }

  /**
   * 目录链式分页 —— 对齐 legado `TocRule.nextTocUrl` 的语义。
   *
   * 与 collectContent 同构，区别是每页解析出的是**章节列表**而不是一段正文。
   * 返回 { ok, chapters: [{name,url}], pages }
   */
  function collectToc(startUrl, tocRule, fetcher, vars) {
    var chapters = [];
    var visited = {};
    var nextUrl = startUrl;
    var guard = 0;
    var MAX_PAGES = 20;
    var rule = tocRule || {};

    while (nextUrl && !visited[nextUrl] && guard < MAX_PAGES) {
      visited[nextUrl] = 1;
      guard++;
      var currentUrl = nextUrl;
      var html = fetcher(currentUrl);
      if (typeof html !== 'string' || html.length === 0 || html.indexOf('__ERR__') === 0) {
        return { ok: false, error: 'fetch failed: ' + String(html).substring(0, 80),
                 chapters: chapters, pages: chapters.length ? guard : guard - 1,
                 lastUrl: currentUrl };
      }
      var doc = MiniDom.parse(html);
      var pageChapters = runList(doc, rule.chapterList || '', {
        name: rule.chapterName || 'text',
        url: rule.chapterUrl || 'href'
      }, vars);
      for (var i = 0; i < pageChapters.length; i++) {
        var ch = pageChapters[i];
        // 章节链接经常是 `/read/123.html` 这种相对地址。
        // 不补绝对地址，后面 fetchContent 会拿相对串去发请求 → code=0。
        if (ch.url) {
          ch.url = toAbsolute(ch.url, currentUrl);
        }
        chapters.push(ch);
      }

      if (!rule.nextTocUrl) { break; }
      var nxt = resolve(doc, rule.nextTocUrl, vars);
      if (!nxt) { break; }
      nextUrl = toAbsolute(nxt, currentUrl);
    }
    return { ok: true, chapters: chapters, pages: guard };
  }

  /** 替换 URL 模板里的 {{var}}。只做字符串替换，不求值。 */
  function buildUrl(tpl, vars) {
    return String(tpl).replace(/\{\{\s*([A-Za-z0-9_]+)\s*\}\}/g, function (m, k) {
      return (vars && vars[k] !== undefined) ? String(vars[k]) : m;
    });
  }

  /**
   * 把搜索结果里的 `bookUrl` / `coverUrl` 补成绝对地址。
   *
   * 基准必须是**搜索结果页的 URL**（不是 bookSourceUrl）：
   * 有的书源搜索页在 `/s?q=`，返回的详情链接却是 `/book/1`，两种基准结果相同；
   * 但站点若重定向到别的目录，当前页才是对的基准。
   */
  function absolutizeList(items, base) {
    if (!items) { return items; }
    for (var i = 0; i < items.length; i++) {
      if (items[i].bookUrl) {
        items[i].bookUrl = toAbsolute(items[i].bookUrl, base);
      }
      if (items[i].coverUrl) {
        items[i].coverUrl = toAbsolute(items[i].coverUrl, base);
      }
    }
    return items;
  }

  /**
   * 把书源 header 归一化成 JSON 文本。
   *
   * 真实书源写的**不是 JSON**：常见单引号对象字面量、`@js:`、`<js>`：
   * ```
   * { 'User-Agent': 'okhttp/4.9.2', 'Authorization': 'bearer...' }
   * ```
   * 直接 `JSON.parse` 必失败（单引号非法），header 会被静默丢掉，
   * 表现是「源明明有 header，请求却 403」（实测猫眼看书就是这样）。
   *
   * 解析失败返回 ''，调用方退回「只带 UA」。
   */
  function normalizeHeader(raw) {
    if (raw === undefined || raw === null) { return ''; }
    var text = String(raw).trim();
    if (!text) { return ''; }
    var obj = null;
    try {
      if (text.indexOf('@js:') === 0) {
        obj = runJs(text.substring(4), {});
      } else if (text.indexOf('<js>') === 0) {
        var end = text.indexOf('</js>');
        var code = end > 4 ? text.substring(4, end) : text.substring(4);
        obj = runJs(code, {});
      } else {
        obj = (new Function('return (' + text + ')'))();
      }
    } catch (e) {
      obj = null;
    }
    if (typeof obj === 'string') {
      try { obj = JSON.parse(obj); } catch (e2) { obj = null; }
    }
    if (obj === null || typeof obj !== 'object') { return ''; }
    try { return JSON.stringify(obj); } catch (e3) { return ''; }
  }

  /** 相对 URL 补全（等价 legado 的 NetworkUtils.getAbsoluteURL）。 */
  function toAbsolute(url, base) {
    if (!url) { return ''; }
    var u = String(url).trim();
    if (/^https?:\/\//i.test(u) || /^[a-z]+:\/\//i.test(u)) { return u; }
    if (u.indexOf('//') === 0) { return 'http:' + u; }
    try {
      if (typeof URL === 'function' && base) {
        return new URL(u, base).href;
      }
    } catch (e) { /* 退回手工拼接 */ }
    // URL 构造器不可用时的兜底
    if (u.charAt(0) === '/') {
      var m = /^(https?:\/\/[^\/]+)/i.exec(base || '');
      return m ? m[1] + u : u;
    }
    var idx = (base || '').lastIndexOf('/');
    return idx > 0 ? base.substring(0, idx + 1) + u : u;
  }

  /**
   * 「本章未完 / 请点击下一页」这类**分页提示语**。
   *
   * 它出现在正文里，就说明这一页不是本章的全部内容。
   *
   * 实测（某真实站点的一章）：站点把一章拆成 2 页，
   * 第 1 页 741 字、第 2 页 1381 字。只抓到第 1 页时，读者看到的就是
   * 「正文提前结束，最后一段/几段没了」——缺的其实是整页。
   *
   * 所以它用来给 `nextContentUrl` 兜底：书源没声明分页规则、或规则因站点
   * 改版而失效时，只要正文自己带着这个提示，就顺着「下一页」链接把后续页抓回来。
   */
  var PAGE_HINT = /本章未完|点击下一页|下一页继续|翻页继续|请点击下页|章节未完/;

  /**
   * 找页面上的「下一页」链接（给 `nextContentUrl` 兜底用）。
   *
   * 只认链接文字是「下一页」的 `<a>`，不认「下一章」——站点在章节最后一页上
   * 通常把同一个位置的链接换成「下一章」，按文字判断才不会把下一章拼进本章正文。
   */
  function findNextPageHref(doc) {
    var as = MiniDom.selectAll(doc, 'a');
    for (var i = 0; i < as.length; i++) {
      var txt = MiniDom.textOf(as[i]);
      if (txt !== '下页' && txt !== '下一頁' && !/^下一页[»>›\s]*$/.test(txt)) {
        continue;
      }
      var href = attrOf(as[i], 'href');
      if (!href || href.indexOf('javascript:') === 0 || href.charAt(0) === '#') {
        continue;
      }
      return href;
    }
    return '';
  }

  /**
   * 正文链式分页 —— 对齐 legado `BookContent.kt:76-104`。
   *
   * 关键语义：`nextContentUrl` 是**规则**，在**当前页**上求值得到下一页的 URL，
   * 不是一次返回多页。循环直到：
   *   1. 规则求值为空（此时按正文里的分页提示 + 「下一页」链接兜底一次）
   *   2. 成环（同一 URL 出现两次）
   *   3. 超过页数上限（防站点无限翻页）
   *   4. 抓不到 / 抓到没有正文的页（目录页、广告页）
   *
   * @param startUrl   第一章的 URL
   * @param contentRule 书源的 ruleContent（content / replaceRegex / nextContentUrl）
   * @param fetcher    (url) => string，通常传 java.ajax
   */
  function collectContent(startUrl, contentRule, fetcher, vars) {
    var parts = [];
    var visited = {};
    var nextUrl = startUrl;
    var guard = 0;
    var MAX_PAGES = 20;
    var rule = contentRule || {};
    // `replaceRegex` 是独立字段，格式 `##正则##替换##`，必须按 ## 拆开解析。
    // 旧实现直接 `new RegExp(rr.substring(2))`，把尾部的 ## 一起塞进了正则，
    // 于是规则永远不匹配 —— 书源写好的广告/分页提示清洗静默失效。
    var rep = splitReplace(rule.replaceRegex || '');
    var lastErr = '';
    // 上一页的解析结果：nextContentUrl 失效时，用上一页的「下一页」链接兜底
    var lastDoc = null;
    var lastUrl = '';
    var lastRaw = '';

    while (nextUrl && !visited[nextUrl] && guard < MAX_PAGES) {
      visited[nextUrl] = 1;
      guard++;
      var currentUrl = nextUrl;              // 相对链接的基准是「当前页」，不是起始页
      var html = fetcher(currentUrl);
      if (typeof html !== 'string' || html.length === 0 || html.indexOf('__ERR__') === 0) {
        lastErr = 'fetch failed: ' + String(html).substring(0, 80);
        // 书源声明了 nextContentUrl，但规则把我们带到了一个抓不到/空的 URL：
        // 如果上一页正文自己带着「本章未完」提示、页面上又有「下一页」链接，
        // 说明本章还没完，用页面链接兜底再试一次（不跟已访问过的 URL，防环）。
        var altHref = lastDoc ? findNextPageHref(lastDoc) : '';
        var altAbs = altHref ? toAbsolute(altHref, lastUrl) : '';
        if (altAbs && altAbs !== currentUrl && !visited[altAbs]) {
          nextUrl = altAbs;
          continue;
        }
        // 已经抓到正文就停下并**保留**它，不因为「翻到目录页/广告页时抓失败」把整章作废。
        // 对齐 legado：取不到下一页就当本章结束。
        break;
      }
      var doc = MiniDom.parse(html);
      var raw = resolve(doc, rule.content || '', vars);
      var piece = rep.pattern ? applyReplace(raw, rep.pattern, rep.repl) : raw;
      if (piece.length === 0) {
        if (parts.length === 0) {
          lastErr = 'content rule matched nothing: ' + currentUrl;
        }
        break;                               // 已拿到正文后翻到目录/无正文页 → 本章结束
      }
      parts.push(piece);
      lastDoc = doc;
      lastUrl = currentUrl;
      lastRaw = raw;

      // 书源声明的 nextContentUrl 优先，行为与之前完全一致
      var nxt = rule.nextContentUrl ? resolve(doc, rule.nextContentUrl, vars) : '';
      var abs = nxt ? toAbsolute(nxt, currentUrl) : ''; // ← 基准是当前页
      // 兜底：正文自己带「本章未完 / 请点击下一页」+ 页面上有「下一页」链接。
      // 触发条件：① 书源根本没写 nextContentUrl；② 写了但求值空/自环/已访问过。
      // 注意要拿**清洗前**的 raw 判断：书源的清洗规则往往正好会删掉这句提示。
      if (!abs || abs === currentUrl || visited[abs]) {
        var plain = raw.indexOf('<') >= 0 ? raw.replace(/<[^>]+>/g, ' ') : raw;
        if (PAGE_HINT.test(plain)) {
          var href = findNextPageHref(doc);
          var hAbs = href ? toAbsolute(href, currentUrl) : '';
          if (hAbs && hAbs !== currentUrl && !visited[hAbs]) {
            abs = hAbs;
          }
        }
      }
      if (!abs || abs === currentUrl || visited[abs]) { break; }
      nextUrl = abs;
    }

    if (parts.length === 0) {
      return { ok: false, error: lastErr || 'content is empty',
               parts: [], pages: 0, lastUrl: nextUrl };
    }
    return { ok: true, parts: parts, pages: parts.length, lastUrl: nextUrl };
  }

  /* ---------------- 索引选择器（legado 特有语法） ---------------- */

  /**
   * 把 "span.3:7:-1" 拆成 { base: "span", indexes: [3,7,-1] }
   * "a.1"        → { base: "a", indexes: [1] }
   * "span.-1:-3" → { base: "span", indexes: [-1,-3] }
   * "div.c_row"  → { base: "div.c_row", indexes: null }   ← .c_row 是 class，不是索引
   *
   * 判据：点号后面**全是数字/冒号/负号**才算索引。CSS 的 class 名不能以数字开头，所以不会误判。
   */
  function parseIndexSuffix(sel) {
    var m = /\.(-?\d+(?::-?\d+)*)$/.exec(sel);
    if (!m) {
      return { base: sel, indexes: null };
    }
    var parts = m[1].split(':');
    var idx = [];
    for (var i = 0; i < parts.length; i++) {
      idx.push(parseInt(parts[i], 10));
    }
    return { base: sel.substring(0, m.index), indexes: idx };
  }

  /**
   * legado 的 JSoup 风格选择器 → CSS。
   *
   * 真实书源大量写 `class.bookbox` / `tag.a` / `id.content`——这是 legado
   * 自己的简写（AnalyzeByJSoup 里按前缀分派），不是 CSS。
   * 不做转换时 CSS 引擎会把 `class.bookbox` 当成**标签名**去查，永远查不到，
   * 表现就是「书源导入成功、搜索 0 条」。实测 458 个真实书源里绝大多数用这个方言。
   *
   * `class.a.b` → `.a.b`（CSS 里就是同时含两个 class，语义一致）。
   */
  function legadoSelectorToCss(sel) {
    var s = String(sel).trim();
    if (s.indexOf('class.') === 0) {
      return '.' + s.substring(6);
    }
    if (s.indexOf('id.') === 0) {
      return '#' + s.substring(3);
    }
    if (s.indexOf('tag.') === 0) {
      return s.substring(4);
    }
    return s;
  }

  // 选出节点数组（带索引裁剪）。负索引从尾部算。
  function selectWithIndex(root, sel) {
    var p = parseIndexSuffix(sel);
    var all = MiniDom.selectAll(root, legadoSelectorToCss(p.base));
    if (!p.indexes) {
      return all;
    }
    var out = [];
    for (var i = 0; i < p.indexes.length; i++) {
      var idx = p.indexes[i];
      var real = idx < 0 ? all.length + idx : idx;
      if (real >= 0 && real < all.length) {
        out.push(all[real]);
      }
    }
    return out;
  }

  // 多节点时取第一个非空值（legado 的 kind = "span.3:7:-1" 依赖这个行为）
  function takeFirstNonEmpty(nodes, op) {
    var first = '';
    for (var i = 0; i < nodes.length; i++) {
      var v = takeValue(nodes[i], op);
      if (i === 0) { first = v; }
      if (v && v.length > 0) { return v; }
    }
    return first;
  }

  // 单条规则求值（不含 || 与 ##）
  function evalSingle(doc, rawRule, vars) {
    // 书源里很多字段是可选的，没写就是 undefined。
    // 不在这里拦住的话，String(undefined).trim() 会变成 "undefined"，
    // 然后当成 CSS 选择器去查，结果为空但不会报错——极难排查。
    if (rawRule === undefined || rawRule === null) { return ''; }
    var rule = String(rawRule).trim();
    if (!rule) { return ''; }

    // @get:key —— 直接从上下文变量表取值（legado AnalyzeRule.kt:718,814）
    if (rule.indexOf('@get:') === 0) {
      var gk = rule.substring(5).trim();
      return (vars && vars[gk] !== undefined) ? String(vars[gk]) : '';
    }

    // {{...}} 求值：纯标识符查变量表，其余当 JS 表达式跑
    rule = evalBraces(rule, vars).trim();
    if (!rule) { return ''; }

    // @@ 前缀 = 显式声明默认模式，去掉后当普通规则（AnalyzeRule.kt:670）
    if (rule.indexOf('@@') === 0) {
      rule = rule.substring(2);
    }

    if (rule.indexOf('@css:') === 0) {
      rule = rule.substring(5);
    } else if (rule.indexOf('@json:') === 0 || rule.indexOf('@js:') === 0 ||
      rule.indexOf('@xpath:') === 0) {
      // L2/L3 的能力，L1 明确拒绝而不是静默返回空，避免"假通过"
      return '__UNSUPPORTED__:' + rule.substring(0, 12);
    }

    // 简写取值：整条规则就是 href / text / html（ruleToc 里常见）
    if (VALUE_OPS[rule] || rule.indexOf('attr') === 0) {
      return takeValue(doc, rule);
    }

    var steps = splitTop(rule, '@');
    var cur = [doc];
    var i = 0;

    for (; i < steps.length; i++) {
      var seg = steps[i].trim();
      if (!seg) { continue; }

      if (VALUE_OPS[seg] || seg.indexOf('attr') === 0) {
        return takeFirstNonEmpty(cur, seg);
      }

      var next = [];
      for (var j = 0; j < cur.length; j++) {
        var ns = selectWithIndex(cur[j], seg);
        for (var k = 0; k < ns.length; k++) {
          next.push(ns[k]);
        }
      }
      if (next.length === 0) { return ''; }
      cur = next;
    }
    return takeFirstNonEmpty(cur, 'text');
  }

  /* ---------------- L3：@js: 脚本执行 ---------------- */

  // ⚠️ 命名说明：这里的 `java` 是 legado 书源脚本里写死的宿主对象名，
  //    不是 Java 运行时。legado 当年底层是 Java 所以叫这个名，
  //    几千个现成书源都写死了 java.xxx，兼容层必须同名才能复用。
  //    实际执行路径：java.ajax → hostSyncHttp(C++) → ArkTS requestSync → 网络。

  // java.get/put 的会话变量（对齐 legado 的 Java 对象语义）
  var __vars = {};

  var hostJava = {
    get: function (k) {
      return __vars[k] === undefined ? '' : __vars[k];
    },
    put: function (k, v) {
      __vars[k] = v;
      return v;
    },
    ajax: function (url) {
      // 底层走 C++ 注入的同步 HTTP，进而调回 ArkTS 的 requestSync
      if (typeof hostSyncHttp === 'function') {
        return hostSyncHttp(String(url));
      }
      return '';
    },
    connect: function (url, opts) {
      // 带 body 的 POST 属于 L4，这里返回一个只读桩，避免静默产生错误数据
      return {
        body: function () { return '__UNSUPPORTED__:java.connect'; },
        header: function () { return ''; }
      };
    },
    md5Encode: function (s) {
      return '__UNSUPPORTED__:md5Encode';
    }
  };

  var hostSource = {
    getLoginHeader: function () { return __vars['__loginHeader'] || ''; },
    putLoginHeader: function (h) { __vars['__loginHeader'] = h; },
    getLoginInfo: function () { return __vars['__loginInfo'] || ''; },
    putLoginInfo: function (i) { __vars['__loginInfo'] = i; }
  };

  /**
   * 在受控作用域里跑书源脚本。
   *
   * 关键点：legado 的 @js: 语义是「最后一行表达式的值就是结果」。
   * 如果只是 new Function(code) 然后调用，函数体没有 return，结果永远是 undefined。
   * 所以要用 with(scope) + eval(code) —— eval 会返回最后表达式的值。
   *
   * new Function 默认是 sloppy mode，with 在这里可用。
   */
  function runJs(code, ctx) {
    var scope = {
      result: (ctx && ctx.result !== undefined) ? ctx.result : '',
      java: hostJava,
      source: hostSource,
      baseUrl: (ctx && ctx.baseUrl) || '',
      cookie: (ctx && ctx.cookie) || {}
    };
    // 把调用方传入的变量（page / key / bookName …）展开进作用域，
    // 这样 {{page+1}} 里的 page 才看得见
    if (ctx && ctx.vars) {
      for (var vk in ctx.vars) {
        if (Object.prototype.hasOwnProperty.call(ctx.vars, vk) && scope[vk] === undefined) {
          scope[vk] = ctx.vars[vk];
        }
      }
    }
    try {
      var runner = new Function('__scope__', '__code__',
        'with(__scope__){ return eval(__code__); }');
      var out = runner(scope, code);
      if (out === undefined || out === null) { return ''; }
      if (typeof out === 'string') { return out; }
      return String(out);
    } catch (e) {
      return '__JSERR__:' + (e && e.message ? e.message : String(e));
    }
  }

  /**
   * 求值规则里的 {{...}}。
   *
   * legado 里 {{}} 是 jsRuleType——**跑 JS 表达式**，不是简单占位符。
   * 但我们保留一条快捷路径：纯标识符（如 {{page}}）先查变量表，
   * 避免为了取个变量就去开一次 eval。
   */
  function evalBraces(rule, vars) {
    if (!rule || String(rule).indexOf('{{') < 0) { return String(rule || ''); }
    return String(rule).replace(/\{\{([\s\S]*?)\}\}/g, function (m, expr) {
      var code = String(expr).trim();
      if (!code) { return ''; }
      // 快捷路径：纯标识符查变量表
      if (/^[A-Za-z0-9_]+$/.test(code) && vars && vars[code] !== undefined) {
        return String(vars[code]);
      }
      var v = runJs(code, { result: '', vars: vars });
      if (typeof v === 'string' && v.indexOf('__JSERR__') === 0) {
        // 求值失败就保留原样，绝不静默变空串——那样会伪装成"规则没匹配到"
        return m;
      }
      return v;
    });
  }

  // 把 "a@js:code" 拆成 {expr, code}
  function splitJs(rule) {
    var idx = rule.indexOf('@js:');
    if (idx < 0) {
      if (rule.indexOf('@js:') === 0) { return { expr: '', code: rule.substring(4) }; }
      return { expr: rule, code: '' };
    }
    return { expr: rule.substring(0, idx), code: rule.substring(idx + 4) };
  }

  /* ---------------- L2：JSONPath ---------------- */

  // 支持 $.a.b、$.items[0].name、.a.b、a.b
  function getPath(obj, path) {
    var p = String(path).trim();
    if (p.charAt(0) === '$') { p = p.substring(1); }
    if (p.charAt(0) === '.') { p = p.substring(1); }
    if (p === '') { return obj; }
    var segs = p.split('.');
    var cur = obj;
    for (var i = 0; i < segs.length; i++) {
      if (cur === null || cur === undefined) { return undefined; }
      var seg = segs[i];
      if (seg === '') { continue; }
      var re = /([^\[\]]+)|\[(\d+)\]/g;
      var mm;
      var moved = false;
      while ((mm = re.exec(seg)) !== null) {
        if (mm[2] !== undefined) {
          cur = cur[parseInt(mm[2], 10)];
        } else {
          cur = cur[mm[1]];
        }
        moved = true;
        if (cur === null || cur === undefined) { return undefined; }
      }
      if (!moved) { cur = cur[seg]; }
    }
    return cur;
  }

  function toStr(v) {
    if (v === null || v === undefined) { return ''; }
    if (typeof v === 'string') { return v; }
    if (typeof v === 'number' || typeof v === 'boolean') { return String(v); }
    try { return JSON.stringify(v); } catch (e) { return ''; }
  }

  // 对外：JSON 模式下求单个字符串
  function resolveJson(obj, rule, vars) {
    var alts = splitTop(rule, '||');
    for (var i = 0; i < alts.length; i++) {
      var rp = splitReplace(alts[i]);
      var r = rp.rule.trim();
      // {{...}} 求值（JSON 模式同样支持 JS 表达式）
      r = evalBraces(r, vars).trim();

      var sj = splitJs(r);
      var expr = sj.expr.trim();
      var val = '';

      if (expr) {
        if (expr.indexOf('@json:') === 0) {
          val = toStr(getPath(obj, expr.substring(6)));
        } else if (expr.indexOf('@css:') === 0 || expr.indexOf('@xpath:') === 0) {
          return '__UNSUPPORTED__:' + expr.substring(0, 12);
        } else {
          val = toStr(getPath(obj, expr));
        }
      }

      if (sj.code) {
        val = runJs(sj.code, { result: val });
        if (typeof val === 'string' &&
          (val.indexOf('__JSERR__') === 0 || val.indexOf('__UNSUPPORTED__') === 0)) {
          return val;
        }
      }

      val = applyReplace(val || '', rp.pattern, rp.repl);
      if (val && val.length > 0) { return val; }
    }
    return '';
  }

  // 对外：JSON 模式下取列表
  function resolveJsonList(obj, rule, itemRule, vars) {
    var rp = splitReplace(rule);
    var r = rp.rule.trim();
    if (r.indexOf('@json:') === 0) { r = r.substring(6); }
    var arr = getPath(obj, r);
    if (!arr || typeof arr.length !== 'number') { return []; }
    var out = [];
    for (var i = 0; i < arr.length; i++) {
      if (!itemRule) {
        out.push(toStr(arr[i]));
        continue;
      }
      var sub = splitReplace(itemRule);
      var v = resolveJson(arr[i], sub.rule, vars);
      v = applyReplace(v || '', sub.pattern, sub.repl);
      out.push(v);
    }
    return out;
  }

  // 对外：求单个字符串
  function resolve(doc, rule, vars) {
    if (rule === undefined || rule === null) { return ''; }
    var alts = splitTop(rule, '||');
    for (var i = 0; i < alts.length; i++) {
      var rp = splitReplace(alts[i]);
      // && = 顺序拼接（legado AnalyzeByJSoup.kt:106-109 的 addAll 行为）
      var ands = splitTop(rp.rule, '&&');
      var parts = [];
      var unsupported = '';
      for (var j = 0; j < ands.length; j++) {
        var v = evalSingle(doc, ands[j], vars);
        if (typeof v === 'string' && v.indexOf('__UNSUPPORTED__') === 0) {
          unsupported = v;
          break;
        }
        if (v && v.length > 0) {
          parts.push(v);
        }
      }
      if (unsupported) { return unsupported; }
      // ## 替换作用在拼接后的整体上，而不是每个分支各替换一次
      var joined = applyReplace(parts.join(''), rp.pattern, rp.repl);
      if (joined && joined.length > 0) {
        return joined;
      }
    }
    return '';
  }

  /**
   * 求「列表规则」的节点集合。
   *
   * `bookList` 也会带 `@` 链：真实书源常见 `class.bookbox@class.p10`
   * （先找所有 bookbox，再在每个里面找 p10）。
   * 之前 `runList` 把整串直接丢给 CSS 引擎，`@` 让它变成非法选择器，
   * 结果永远是 0 条——表现就是「书源正确、搜索 0 条」。
   */
  function resolveNodes(doc, rule, vars) {
    var r = String(rule === undefined || rule === null ? '' : rule).trim();
    if (!r) { return []; }
    r = evalBraces(r, vars).trim();
    if (r.indexOf('@@') === 0) { r = r.substring(2); }
    if (r.indexOf('@css:') === 0) { r = r.substring(5); }
    if (r.indexOf('@json:') === 0 || r.indexOf('@js:') === 0 ||
      r.indexOf('@xpath:') === 0) {
      return [];
    }
    var steps = splitTop(r, '@');
    var cur = [doc];
    var applied = 0;
    for (var i = 0; i < steps.length; i++) {
      var seg = steps[i].trim();
      if (!seg) { continue; }
      if (VALUE_OPS[seg] || seg.indexOf('attr') === 0) {
        continue;   // 列表规则上的取值算子没有意义
      }
      var next = [];
      for (var j = 0; j < cur.length; j++) {
        var ns = selectWithIndex(cur[j], seg);
        for (var k = 0; k < ns.length; k++) {
          next.push(ns[k]);
        }
      }
      if (next.length === 0) { return []; }
      cur = next;
      applied++;
    }
    return applied === 0 ? [] : cur;
  }

  // 对外：求列表（每个元素是节点的取值）
  function resolveList(doc, rule, itemRule, vars) {
    var rp = splitReplace(rule);
    var listRule = rp.rule.trim();
    var nodes = resolveNodes(doc, listRule, vars);
    var out = [];
    for (var i = 0; i < nodes.length; i++) {
      if (!itemRule) {
        out.push(MiniDom.textOf(nodes[i]));
        continue;
      }
      // 子规则作用在单个节点上
      var sub = itemRule.trim();
      var subParts = splitReplace(sub);
      var v = evalSingle(nodes[i], subParts.rule, vars);
      v = applyReplace(v || '', subParts.pattern, subParts.repl);
      out.push(v);
    }
    return out;
  }

  /**
   * 对外：按 legado 的「列表 + 多字段子规则」结构跑一次。
   *
   * 对应书源里的 ruleSearch / ruleExplore / ruleToc：
   *   bookList: ".c_row"          → listRule
   *   name:     "a.1@text"        → itemRules.name
   *   author:   ".c_tag span.1@text"
   *   ...
   *
   * 返回 [{name, author, bookUrl, ...}, ...]
   */
  function runList(doc, listRule, itemRules, vars) {
    var nodes = resolveNodes(doc, listRule, vars);
    var out = [];
    for (var i = 0; i < nodes.length; i++) {
      var item = {};
      for (var k in itemRules) {
        if (!Object.prototype.hasOwnProperty.call(itemRules, k)) { continue; }
        // 书源里没写的字段是 undefined，跳过而不是当规则求值
        if (itemRules[k] === undefined || itemRules[k] === null) { continue; }
        var rp = splitReplace(itemRules[k]);
        var v = evalSingle(nodes[i], rp.rule, vars);
        v = applyReplace(v || '', rp.pattern, rp.repl);
        item[k] = v;
      }
      out.push(item);
    }
    return out;
  }

  // 对外：按书源的规则跑一次。mode = 'html'（默认）| 'json'
  function runPlan(content, plan, vars, mode) {
    var isJson = mode === 'json';
    var doc;

    if (isJson) {
      try {
        doc = JSON.parse(content);
      } catch (e) {
        return { ok: false, fields: {}, errors: ['JSON 解析失败: ' + e.message] };
      }
    } else {
      doc = MiniDom.parse(content);
    }

    var result = { ok: true, fields: {}, errors: [] };

    function put(key, rule) {
      if (!rule) { return; }
      var v = isJson ? resolveJson(doc, rule, vars) : resolve(doc, rule, vars);
      if (typeof v === 'string' && v.indexOf('__UNSUPPORTED__') === 0) {
        result.ok = false;
        result.errors.push(key + ' 使用了当前级别不支持的能力: ' + v);
        return;
      }
      result.fields[key] = v;
    }

    function putList(key, listRule, itemRule) {
      if (!listRule) { return; }
      result.fields[key] = isJson
        ? resolveJsonList(doc, listRule, itemRule, vars)
        : resolveList(doc, listRule, itemRule, vars);
    }

    var p = plan || {};
    put('searchName', p.searchName);
    put('searchAuthor', p.searchAuthor);
    put('searchBookUrl', p.searchBookUrl);
    put('bookName', p.bookName);
    put('bookAuthor', p.bookAuthor);
    put('bookIntro', p.bookIntro);
    put('lastChapter', p.lastChapter);
    put('tocUrl', p.tocUrl);
    put('content', p.content);

    putList('searchList', p.searchList, p.searchListRule);
    putList('tocList', p.tocList, p.tocListRule);
    if (p.tocLinksRule) {
      putList('tocLinks', p.tocList || 'a', p.tocLinksRule);
    }
    // JSON 模式下额外给一个"列表长度"，方便断言
    if (isJson && p.searchList) {
      var arrRule = p.searchList;
      if (arrRule.indexOf('@json:') === 0) { arrRule = arrRule.substring(6); }
      var arr = getPath(doc, arrRule);
      result.fields.searchCount = (arr && typeof arr.length === 'number') ? arr.length : 0;
    }

    return result;
  }

  return {
    resolve: resolve,
    resolveList: resolveList,
    resolveJson: resolveJson,
    resolveJsonList: resolveJsonList,
    runPlan: runPlan,
    runList: runList,
    parseExploreUrl: parseExploreUrl,
    buildUrl: buildUrl,
    toAbsolute: toAbsolute,
    absolutizeList: absolutizeList,
    normalizeHeader: normalizeHeader,
    collectContent: collectContent,
    collectToc: collectToc,
    evalBraces: evalBraces,
    getPath: getPath,
    runJs: runJs,
    parse: function (html) { return MiniDom.parse(html); },
    java: hostJava,
    source: hostSource,
    _splitTop: splitTop,
    _parseIndexSuffix: parseIndexSuffix
  };
})();

if (typeof globalThis !== 'undefined') {
  // 书源脚本里是直接用 java.xxx / source.xxx 的（和 legado 一致），
  // 所以必须挂到全局，不能只作为 runJs 的形参
  globalThis.RuleEngine = RuleEngine;
  globalThis.java = RuleEngine.java;
  globalThis.source = RuleEngine.source;
  globalThis.MiniDom = MiniDom;
}
