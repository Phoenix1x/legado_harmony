#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_docs.py — 项目文档体检：相对链接 + 标题锚点 + 行数预算。

零第三方依赖（Python 3.8+），复制到任意仓库的 scripts/ 即可用。

用法：
    python scripts/check_docs.py                    # 有 docs-check.json 就用它，否则用内置默认
    python scripts/check_docs.py README.md docs     # 临时指定检查范围
    python scripts/check_docs.py --strict-budget    # 超预算也返回非 0（建议 CI 用）
    python scripts/check_docs.py --config ci/docs-check.json

检查内容：
    - 相对链接指向的文件/目录是否存在（http(s)、mailto、tel、data、纯 # 锚点跳过）；
    - 链接带 #anchor 时，目标 Markdown 中是否有对应标题（GitHub 风格 slug，支持中文；
      重复标题按 GitHub 规则追加 -1、-2）；
    - 配置里的行数预算（超了默认只告警，--strict-budget 时失败）。

不检查（常见约定）：外链可用性、图片尺寸、参考式链接 [text][ref]、HTML <a href>。
fenced code block（``` / ~~~）与行内代码中的内容不参与检查。
"""

import argparse
import json
import re
import sys
from pathlib import Path

# Windows 的管道默认用系统编码（如 GBK）输出，交给 UTF-8 终端/CI 会乱码，统一按 UTF-8 写。
for _stream in (sys.stdout, sys.stderr):
    try:
        _stream.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

DEFAULT_IGNORE_DIRS = {
    "node_modules",
    ".git",
    "build",
    "dist",
    "out",
    "target",
    ".venv",
    "venv",
    "__pycache__",
    "coverage",
    ".next",
    ".nuxt",
    ".dart_tool",
    ".agents",
    ".idea",
    ".vscode",
}

FENCE_RE = re.compile(r"^\s*(```|~~~)")
HEADING_RE = re.compile(r"^(#{1,6})\s+(.+?)\s*$")
INLINE_CODE_RE = re.compile(r"(`+)(?:(?!\1).)*\1")
HTML_COMMENT_RE = re.compile(r"<!--.*?-->", re.S)
LINK_RE = re.compile(
    r"\[[^\]]*\]\(\s*(<[^>\s]*>|[^)\s]+)"  # [text](target) / [text](<target with space>)
    r"(?:\s+(?:\"[^\"]*\"|'[^']*'))?\s*\)"  # 可选 title
)
REF_DEF_RE = re.compile(r"^\s{0,3}\[[^\]]+\]:\s*(\S+)\s*$")  # 链接定义

EXTERNAL_PREFIXES = (
    "http://",
    "https://",
    "mailto:",
    "tel:",
    "ftp://",
    "data:",
    "//",
)


class ConfigError(Exception):
    pass


def load_config(explicit_path):
    """读取 docs-check.json；没有配置文件时返回空配置（走内置默认）。"""
    path = Path(explicit_path) if explicit_path else Path("docs-check.json")
    if not path.is_file():
        if explicit_path:
            raise ConfigError(f"配置文件不存在：{path}")
        return {}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise ConfigError(f"配置文件解析失败：{path}（{exc}）") from exc
    if not isinstance(data, dict):
        raise ConfigError(f"配置文件顶层必须是对象：{path}")
    return data


def default_targets():
    """未配置 targets 时：仓库根目录的 *.md + docs/ 目录。"""
    targets = sorted(p.name for p in Path(".").glob("*.md") if p.is_file())
    if Path("docs").is_dir():
        targets.append("docs")
    return targets or ["README.md"]


def collect_markdown(targets, ignore_dirs, errors):
    """把目标展开为去重后的绝对 Path 列表；不存在的目标记为错误。"""
    found = []

    def walk(directory):
        for entry in sorted(directory.iterdir()):
            if entry.is_dir():
                if entry.name in ignore_dirs:
                    continue
                walk(entry)
            elif entry.is_file() and entry.suffix.lower() == ".md":
                found.append(entry.resolve())

    for raw in targets:
        path = Path(raw)
        if not path.exists():
            errors.append(f"目标不存在：{raw}")
            continue
        if path.is_dir():
            walk(path)
        elif path.suffix.lower() == ".md":
            found.append(path.resolve())
        else:
            errors.append(f"不是 Markdown 文件：{raw}")

    seen, unique = set(), []
    for item in found:
        if item not in seen:
            seen.add(item)
            unique.append(item)
    return unique


def strip_noise(text):
    """去掉 HTML 注释、fenced code block、行内代码，避免把示例里的链接当成真实链接。"""
    text = HTML_COMMENT_RE.sub("", text)
    kept, in_fence = [], False
    for line in text.splitlines():
        if FENCE_RE.match(line):
            in_fence = not in_fence
            kept.append("")
            continue
        kept.append("" if in_fence else line)
    text = "\n".join(kept)
    return INLINE_CODE_RE.sub("", text)


def extract_links(text, check_ref_defs=True):
    links = [m.group(1) for m in LINK_RE.finditer(text)]
    if check_ref_defs:
        for line in text.splitlines():
            match = REF_DEF_RE.match(line)
            if match:
                links.append(match.group(1))
    return links


def is_external(target):
    if target.startswith("#"):
        return True
    lowered = target.lower()
    return lowered.startswith(EXTERNAL_PREFIXES)


def decode(target):
    from urllib.parse import unquote

    return unquote(target)


def strip_angle(target):
    if target.startswith("<") and target.endswith(">"):
        return target[1:-1]
    return target


def slugify(heading):
    """近似 GitHub 的标题锚点：去行内格式 → 小写 → 只留字母数字中文空格连字符下划线。"""
    text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", heading)  # 标题里的链接保留文字
    text = re.sub(r"\s+#+\s*$", "", text)  # 去掉 ATX 结尾的 #
    text = re.sub(r"[`*_~]", "", text).strip().lower()
    text = re.sub(r"[^\w\s-]", "", text)
    text = re.sub(r"\s+", "-", text)
    text = re.sub(r"-+", "-", text)
    return text.strip("-")


def collect_anchors(path):
    """标题 → 锚点集合；重复标题按 GitHub 规则加 -1、-2 后缀。"""
    text = strip_noise(path.read_text(encoding="utf-8", errors="replace"))
    anchors, counts = set(), {}
    for line in text.splitlines():
        match = HEADING_RE.match(line)
        if not match:
            continue
        slug = slugify(match.group(2))
        if not slug:
            continue
        occurrence = counts.get(slug, 0)
        anchors.add(slug if occurrence == 0 else f"{slug}-{occurrence}")
        counts[slug] = occurrence + 1
    return anchors


def check_links(files, cwd, anchor_cache):
    """返回 (checked, broken)。broken 元素：file, target, reason。"""
    checked, broken = 0, []
    for path in files:
        text = strip_noise(path.read_text(encoding="utf-8", errors="replace"))
        base = path.parent
        for raw in extract_links(text):
            target = decode(strip_angle(raw.strip()))
            if not target or is_external(target):
                continue
            checked += 1

            file_part, _, anchor = target.partition("#")
            file_part = file_part.split("?")[0]
            if not file_part:  # 纯锚点（防御，正常已在 is_external 跳过）
                continue
            resolved = (base / decode(file_part)).resolve()
            relative_file = _rel(path, cwd)
            if not resolved.exists():
                broken.append((relative_file, target, "文件不存在"))
                continue
            if not anchor or resolved.suffix.lower() != ".md" or not resolved.is_file():
                continue
            if resolved not in anchor_cache:
                anchor_cache[resolved] = collect_anchors(resolved)
            if anchor.lower() not in anchor_cache[resolved]:
                broken.append((relative_file, target, "锚点不存在"))
    return checked, broken


def _rel(path, cwd):
    try:
        return path.relative_to(cwd).as_posix()
    except ValueError:
        return str(path)


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="文档体检：相对链接、锚点、行数预算。",
        add_help=True,
    )
    parser.add_argument("paths", nargs="*", help="要检查的文件或目录（覆盖配置里的 targets）")
    parser.add_argument("--config", help="配置文件路径，默认 ./docs-check.json")
    parser.add_argument("--strict-budget", action="store_true", help="行数超过预算也算失败")
    args = parser.parse_args(argv)

    errors = []
    try:
        config = load_config(args.config)
    except ConfigError as exc:
        print(f"✖ {exc}", file=sys.stderr)
        return 2

    cwd = Path(".").resolve()
    ignore_dirs = set(config.get("ignoreDirs") or config.get("ignore_dirs") or DEFAULT_IGNORE_DIRS)
    ignore_dirs = set(DEFAULT_IGNORE_DIRS) | set(ignore_dirs)
    budgets = config.get("budgets") or {}
    strict_budget = args.strict_budget or bool(config.get("strictBudget"))

    if not isinstance(budgets, dict):
        print("✖ 配置里的 budgets 必须是 {文件路径: 行数} 对象", file=sys.stderr)
        return 2

    targets = args.paths or config.get("targets") or default_targets()
    files = collect_markdown(targets, ignore_dirs, errors)
    if errors:
        for message in errors:
            print(f"✖ {message}", file=sys.stderr)
        return 2
    if not files:
        print("✖ 没有找到任何 Markdown 文件，检查 targets 配置", file=sys.stderr)
        return 2

    anchor_cache = {}
    checked, broken = check_links(files, cwd, anchor_cache)

    print(f"文档检查：{len(files)} 个 Markdown 文件 / {checked} 条相对链接")
    for file, target, reason in broken:
        print(f"  [X] {file} → {target}（{reason}）")

    over_budget = []
    budget_rows = []
    for path in files:
        relative = _rel(path, cwd)
        budget = budgets.get(relative)
        if not isinstance(budget, int):
            continue
        lines = len(path.read_text(encoding="utf-8", errors="replace").splitlines())
        budget_rows.append((relative, lines, budget))
        if lines > budget:
            over_budget.append((relative, lines, budget))

    if budget_rows:
        print("行数预算：")
        width = max(len(row[0]) for row in budget_rows)
        for relative, lines, budget in budget_rows:
            if lines > budget:
                print(f"  [OVER] {relative.ljust(width)}  {lines:>4} / {budget}  超出 {lines - budget} 行，把细节下沉或精简")
            else:
                print(f"  [OK]   {relative.ljust(width)}  {lines:>4} / {budget}")

    if broken:
        print(f"\n结论：失败，{len(broken)} 条链接失效。")
        return 1
    if over_budget and strict_budget:
        print(f"\n结论：失败，{len(over_budget)} 份文档超出预算（--strict-budget）。")
        return 1
    if over_budget:
        print(f"\n结论：通过，但 {len(over_budget)} 份文档超出预算（告警模式）。")
        return 0
    print("\n结论：通过。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
