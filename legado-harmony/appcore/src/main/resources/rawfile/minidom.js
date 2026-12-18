/*
 * MiniDom —— 极简 HTML 解析 + CSS 选择器
 *
 * 为什么手写而不是用 cheerio：
 *   1. cheerio 的依赖树（parse5 / htmlparser2 / domhandler / dom-serializer / entities）
 *      无法在 JSVM 里靠单文件加载，npm 打包在本机环境也走不通；
 *   2. 更重要的：legado 书源 JS 调用的是 **jsoup** 的语义（java.getString / getElement），
 *      不是 cheerio 的 API。最终要写的就是 jsoup 兼容层，cheerio 只是候选实现之一。
 *   3. P0 要回答的问题是「JS 里能不能解析 HTML 并跑 CSS 选择器」，不是「cheerio 能不能装」。
 *
 * 能力边界（刻意保守）：
 *   支持  tag / #id / .class / [attr] / [attr=v] / [attr^=v] / [attr$=v] / [attr*=v]
 *        后代(空格) / 子代(>) / 逗号分组
 *   不支持 伪类（:nth-child 等）、兄弟选择器、`*` 通配
 *   这些缺口在 P1 用真正的 jsoup 兼容层补齐。
 */
var MiniDom = (function () {
  'use strict';

  var VOID_TAGS = {
    area: 1, base: 1, br: 1, col: 1, embed: 1, hr: 1, img: 1, input: 1,
    link: 1, meta: 1, param: 1, source: 1, track: 1, wbr: 1
  };

  function makeNode(type, name) {
    return { type: type, name: name || '', attrs: {}, children: [], parent: null };
  }

  function appendChild(parent, child) {
    child.parent = parent;
    parent.children.push(child);
  }

  // ---------- HTML 解析 ----------

  function decodeEntities(s) {
    // 只处理最常见的几个；完整实体表属于 jsoup 兼容层的活
    return s
      .replace(/&lt;/g, '<')
      .replace(/&gt;/g, '>')
      .replace(/&quot;/g, '"')
      .replace(/&#39;/g, "'")
      .replace(/&nbsp;/g, ' ')
      .replace(/&amp;/g, '&');
  }

  function parseAttrs(src) {
    var attrs = {};
    var re = /([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*(?:=\s*("([^"]*)"|'([^']*)'|([^\s"'>]+)))?/g;
    var m;
    while ((m = re.exec(src)) !== null) {
      var v = m[3] !== undefined ? m[3] : (m[4] !== undefined ? m[4] : (m[5] !== undefined ? m[5] : ''));
      attrs[m[1].toLowerCase()] = decodeEntities(v);
    }
    return attrs;
  }

  function parse(html) {
    var root = makeNode('root', '#root');
    var stack = [root];
    var i = 0;
    var n = html.length;
    var lowerCache = null;   // 懒加载的小写副本，供 script/style 查找结束标签

    function cur() { return stack[stack.length - 1]; }

    while (i < n) {
      var lt = html.indexOf('<', i);
      if (lt < 0) {
        var tail = html.substring(i);
        if (tail) { appendChild(cur(), { type: 'text', name: '', attrs: {}, children: [], parent: null, data: decodeEntities(tail) }); }
        break;
      }
      if (lt > i) {
        var text = html.substring(i, lt);
        appendChild(cur(), { type: 'text', name: '', attrs: {}, children: [], parent: null, data: decodeEntities(text) });
      }

      // 注释
      if (html.substr(lt, 4) === '<!--') {
        var ce = html.indexOf('-->', lt + 4);
        if (ce < 0) { ce = n - 3; }
        appendChild(cur(), { type: 'comment', name: '', attrs: {}, children: [], parent: null, data: html.substring(lt + 4, ce) });
        i = ce + 3;
        continue;
      }
      // DOCTYPE / 处理指令
      if (html.charAt(lt + 1) === '!' || html.charAt(lt + 1) === '?') {
        var de = html.indexOf('>', lt);
        i = de < 0 ? n : de + 1;
        continue;
      }
      // 闭标签
      if (html.charAt(lt + 1) === '/') {
        var ge = html.indexOf('>', lt);
        if (ge < 0) {
          // 截断的 HTML：跳过这个 '<' 继续，不要终止整个解析
          i = lt + 1;
          continue;
        }
        var closeName = html.substring(lt + 2, ge).trim().toLowerCase();
        for (var k = stack.length - 1; k > 0; k--) {
          if (stack[k].name === closeName) {
            stack.length = k;
            break;
          }
        }
        i = ge + 1;
        continue;
      }

      // 开标签
      var gt = lt + 1;
      var inQuote = 0;
      while (gt < n) {
        var ch = html.charAt(gt);
        if (inQuote) {
          if (ch === inQuote) { inQuote = 0; }
        } else if (ch === '"' || ch === "'") {
          inQuote = ch;
        } else if (ch === '>') {
          break;
        }
        gt++;
      }
      if (gt >= n) {
        // 标签没闭合：跳过这个 '<'，不要终止整个解析
        i = lt + 1;
        continue;
      }

      var raw = html.substring(lt + 1, gt);
      var selfClose = raw.charAt(raw.length - 1) === '/';
      if (selfClose) { raw = raw.substring(0, raw.length - 1); }

      var sp = raw.search(/[\s]/);
      var tagName = (sp < 0 ? raw : raw.substring(0, sp)).toLowerCase();
      var attrSrc = sp < 0 ? '' : raw.substring(sp);
      if (!tagName) { i = gt + 1; continue; }

      var node = makeNode('tag', tagName);
      node.attrs = parseAttrs(attrSrc);
      appendChild(cur(), node);

      // script/style 内容按原文吞掉，避免把 JS 里的 '<' 当标签
      if (tagName === 'script' || tagName === 'style') {
        var endTag = '</' + tagName;
        if (lowerCache === null) { lowerCache = html.toLowerCase(); }
        var ee = lowerCache.indexOf(endTag, gt + 1);
        if (ee < 0) {
          // 找不到结束标签：当作普通标签处理，绝不吞掉剩余整篇文档
          if (!selfClose && !VOID_TAGS[tagName]) { stack.push(node); }
          i = gt + 1;
          continue;
        }
        var inner = html.substring(gt + 1, ee);
        if (inner) {
          appendChild(node, { type: 'text', name: '', attrs: {}, children: [], parent: null, data: inner, raw: true });
        }
        var gt2 = html.indexOf('>', ee);
        i = gt2 < 0 ? n : gt2 + 1;
        continue;
      }

      if (!selfClose && !VOID_TAGS[tagName]) {
        stack.push(node);
      }
      i = gt + 1;
    }
    return root;
  }

  // ---------- 遍历 ----------

  function walk(node, fn) {
    for (var i = 0; i < node.children.length; i++) {
      var c = node.children[i];
      if (c.type === 'tag') { fn(c); }
      walk(c, fn);
    }
  }

  function textOf(node) {
    var out = '';
    (function rec(nd) {
      for (var i = 0; i < nd.children.length; i++) {
        var c = nd.children[i];
        if (c.type === 'text') { out += c.data; } else if (c.type === 'tag') { rec(c); }
      }
    })(node);
    return out.replace(/[ \t\r\n]+/g, ' ').trim();
  }

  function htmlOf(node) {
    var out = '';
    (function rec(nd) {
      for (var i = 0; i < nd.children.length; i++) {
        var c = nd.children[i];
        if (c.type === 'text') { out += c.raw ? c.data : c.data; }
        else if (c.type === 'tag') {
          out += '<' + c.name;
          for (var a in c.attrs) { if (Object.prototype.hasOwnProperty.call(c.attrs, a)) { out += ' ' + a + '="' + c.attrs[a] + '"'; } }
          out += '>';
          rec(c);
          out += '</' + c.name + '>';
        }
      }
    })(node);
    return out;
  }

  // ---------- CSS 选择器 ----------

  // 把 "div#id.cls[attr=v] > a" 拆成 [{tag,id,classes,attrs}, ...] 与组合符
  function parseSelector(sel) {
    var parts = [];
    var combinators = [];
    var buf = '';
    var depth = 0;
    for (var i = 0; i < sel.length; i++) {
      var ch = sel.charAt(i);
      if (ch === '[') { depth++; }
      if (ch === ']') { depth--; }
      if (depth === 0 && (ch === ' ' || ch === '>')) {
        if (buf.trim()) { parts.push(parseCompound(buf.trim())); buf = ''; }
        if (ch === '>') { combinators.push('>'); }
        continue;
      }
      buf += ch;
    }
    if (buf.trim()) { parts.push(parseCompound(buf.trim())); }
    // 组合符对齐：默认后代
    var combos = [];
    for (var j = 0; j < parts.length - 1; j++) {
      combos.push(combinators[j] === '>' ? '>' : ' ');
    }
    return { parts: parts, combos: combos };
  }

  function parseCompound(s) {
    var out = { tag: '', id: '', classes: [], attrs: [] };
    var i = 0;
    var m;
    var tagRe = /^[a-zA-Z][-a-zA-Z0-9]*/;
    if ((m = tagRe.exec(s)) !== null) { out.tag = m[0].toLowerCase(); i = m[0].length; }
    while (i < s.length) {
      var ch = s.charAt(i);
      if (ch === '#') {
        m = /^#([-a-zA-Z0-9_]+)/.exec(s.substring(i));
        if (m) { out.id = m[1]; i += m[0].length; continue; }
        i++; continue;
      }
      if (ch === '.') {
        m = /^\.([-a-zA-Z0-9_]+)/.exec(s.substring(i));
        if (m) { out.classes.push(m[1]); i += m[0].length; continue; }
        i++; continue;
      }
      if (ch === '[') {
        var close = s.indexOf(']', i);
        if (close < 0) { break; }
        var body = s.substring(i + 1, close);
        // 支持 = / ^= / $= / *= / ~=（legado 把 ~= 用作正则匹配）
        var am = /^([-a-zA-Z0-9_:]+)\s*(?:([\^$*~]?=)\s*"?([^"\]]*)"?)?$/.exec(body);
        if (am) { out.attrs.push({ name: am[1].toLowerCase(), op: am[2] || '', val: am[3] || '' }); }
        i = close + 1;
        continue;
      }
      i++;
    }
    return out;
  }

  function matchCompound(node, c) {
    if (c.tag && node.name !== c.tag) { return false; }
    if (c.id && node.attrs.id !== c.id) { return false; }
    for (var i = 0; i < c.classes.length; i++) {
      var cls = node.attrs['class'];
      if (!cls) { return false; }
      var list = cls.split(/\s+/);
      if (list.indexOf(c.classes[i]) < 0) { return false; }
    }
    for (var j = 0; j < c.attrs.length; j++) {
      var a = c.attrs[j];
      var v = node.attrs[a.name];
      if (v === undefined) { return false; }
      if (a.op === '=' && v !== a.val) { return false; }
      if (a.op === '^=' && v.indexOf(a.val) !== 0) { return false; }
      if (a.op === '$=' && v.substring(v.length - a.val.length) !== a.val) { return false; }
      if (a.op === '*=' && v.indexOf(a.val) < 0) { return false; }
      if (a.op === '~=') {
        // legado 里 ~= 是正则匹配，不是 CSS 的"包含单词"
        try {
          if (!new RegExp(a.val).test(v)) { return false; }
        } catch (e) {
          return false;
        }
      }
    }
    return true;
  }

  function parentElement(node) {
    var p = node.parent;
    while (p && p.type !== 'tag' && p.type !== 'root') { p = p.parent; }
    return p;
  }

  function matchesChain(node, parts, combos, idx) {
    if (!matchCompound(node, parts[idx])) { return false; }
    if (idx === 0) { return true; }
    var combinator = combos[idx - 1];
    var p = node.parent;
    if (combinator === '>') {
      p = parentElement(node);
      return !!p && p.type === 'tag' && matchesChain(p, parts, combos, idx - 1);
    }
    // 后代：任意祖先满足即可
    while (p) {
      if (p.type === 'tag' && matchesChain(p, parts, combos, idx - 1)) { return true; }
      p = p.parent;
    }
    return false;
  }

  function selectAll(root, selector) {
    var groups = selector.split(',');
    var out = [];
    var seen = [];
    for (var g = 0; g < groups.length; g++) {
      var sel = groups[g].trim();
      if (!sel) { continue; }
      var parsed = parseSelector(sel);
      if (parsed.parts.length === 0) { continue; }
      walk(root, function (node) {
        if (matchesChain(node, parsed.parts, parsed.combos, parsed.parts.length - 1)) {
          if (seen.indexOf(node) < 0) { seen.push(node); out.push(node); }
        }
      });
    }
    return out;
  }

  function selectOne(root, selector) {
    var all = selectAll(root, selector);
    return all.length > 0 ? all[0] : null;
  }

  function attr(node, name) {
    if (!node || !node.attrs) { return ''; }
    var v = node.attrs[name.toLowerCase()];
    return v === undefined ? '' : v;
  }

  return {
    parse: parse,
    selectAll: selectAll,
    selectOne: selectOne,
    textOf: textOf,
    htmlOf: htmlOf,
    attr: attr
  };
})();

// 暴露给探针脚本（JSVM 里没有 module 系统，直接挂全局）
if (typeof globalThis !== 'undefined') { globalThis.MiniDom = MiniDom; }
