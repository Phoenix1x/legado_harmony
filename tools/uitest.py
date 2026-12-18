#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""uitest —— 按**控件文字**驱动的 UI 自动化（走 devecocli）。

## 为什么不用像素坐标

坐标点击有三个老毛病：

1. **点错**。同一个 App 里按钮会因状态变化而移位（朗读激活后阅读菜单会变高），
   坐标一错就点到隔壁的按钮。本项目就踩过：想点「朗读本页」，
   实际点中了「缓存章节」，白等半天。
2. **界面一改版全废**。改个布局，所有坐标都得重数一遍。
3. **无法断言**。点了不知道点对没有，只能截图肉眼看。

按文字定位三个问题一起解决：找到就是找对了，还能顺手**断言文字存在**。

## 用法

```bash
python tools/uitest.py dump                       # 看当前界面有什么可点的
python tools/uitest.py click --text "朗读本页"      # 按文字点击
python tools/uitest.py shot --name chapter-02      # 截图到 legado-harmony/test/shots/
python tools/uitest.py run legado-harmony/test/cases/switch-chapter.json
```

## 用例格式

```json
{
  "name": "switch-chapter",
  "device": "127.0.0.1:5555",
  "steps": [
    {"do": "tap", "text": "调试"},
    {"do": "wait", "text": "验证台", "timeout": 10},
    {"do": "type", "text": "38", "into_kind": "TextInput", "clear": true},
    {"do": "tap", "text": "跑"},
    {"do": "assert", "text": "夹具书已就绪"},
    {"do": "swipe", "from": [950, 1200], "to": [130, 1200]},
    {"do": "shot", "name": "after-swipe"}
  ]
}
```

动作一览：

| do | 作用 | 参数 |
|---|---|---|
| `tap` | 按文字点击 | `text`、`exact`、`re`（当正则）、`index`（多个命中选第几个） |
| `wait` | 等某文字出现 | `text`、`timeout`（秒，默认 10）、`re` |
| `assert` | 断言文字存在/不存在 | `text`、`not`、`re` |
| `type` | 往输入框打字 | `text`、`into_kind`（如 TextInput）、`into_text`、`clear` |
| `swipe` | 滑动 | `from`、`to`、`speed` |
| `shot` | 截图 | `name`（存 `legado-harmony/test/shots/`） |
| `sleep` | 等待 | `sec` |

## 与单元测试的分工

- **纯逻辑** → hypium 单元测试（`tools/run-tests.sh`），不占设备交互
- **要看屏幕的交互** → 本工具（截图 + 文字断言）
- **平台能力** → 探针

测试数据一律用 `entry/src/main/ets/test/Fixture.ets` 造的夹具，
**不拿用户的真实书**：旧探针曾因复用真实书源/真实进度而污染用户数据。
"""

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SHOTS = ROOT / 'legado-harmony' / 'test' / 'shots'
LOGS = ROOT / 'legado-harmony' / 'test' / 'logs'

# 「类型 [x1,y1,x2,y2] "文字" 属性…」
NODE_RE = re.compile(
    r'^\s*(\w+)\s+\[(\d+),(\d+),(\d+),(\d+)\]\s*(?:"([^"]*)")?\s*(.*)$')
ANSI_RE = re.compile(r'\x1b\[[0-9;]*m')


class Node:
    """界面上的一个节点。"""

    def __init__(self, kind, x1, y1, x2, y2, text, attrs):
        self.kind = kind
        self.x1, self.y1, self.x2, self.y2 = x1, y1, x2, y2
        self.text = text
        self.attrs = attrs

    @property
    def clickable(self):
        return 'clickable' in self.attrs

    @property
    def center(self):
        return (self.x1 + self.x2) // 2, (self.y1 + self.y2) // 2

    def __repr__(self):
        return '<%s %r %s>' % (self.kind, self.text, self.attrs)


# ─────────────────────────── devecocli 包装 ───────────────────────────

def devecocli_argv():
    """返回跑 devecocli 的 argv 前缀。

    Windows 上 devecocli 是 npm 装的：nodejs 目录下有个无扩展名的 **sh 包装器**
    和一个 `devecocli.cmd`。CreateProcess 两个都跑不了（一个是 sh 脚本、
    一个是 cmd 批处理），所以直接找真正的入口 `cli.js` 用 node 跑。
    找不到再退回 `cmd /c devecocli`。
    """
    for base in [os.environ.get('ProgramFiles', r'C:\Program Files'),
                 os.environ.get('ProgramFiles(x86)', r'C:\Program Files (x86)')]:
        cli = os.path.join(base, 'nodejs', 'node_modules', '@deveco',
                           'deveco-cli', 'cli.js')
        if os.path.exists(cli):
            return ['node', cli]
    return ['cmd', '/c', 'devecocli']


def dcli(args, timeout=90):
    """跑一条 devecocli 命令，返回 (退出码, 标准输出)。"""
    p = subprocess.run(devecocli_argv() + list(args),
                       capture_output=True, timeout=timeout)
    return p.returncode, ANSI_RE.sub('', p.stdout.decode('utf-8', errors='replace'))


def find_hdc():
    """找 hdc.exe。devecocli 没有 keyEvent 能力，清空输入框只能靠 hdc 发删除键。"""
    env = os.environ.get('HDCPATH')
    if env and os.path.exists(env):
        return env
    found = shutil.which('hdc')
    if found:
        return found
    import glob
    env_roots = []
    for var in ('DEVECO_SDK_HOME', 'DEVECO_HOME'):
        root = os.environ.get(var)
        if root:
            env_roots += [root, os.path.join(root, 'sdk')]
    for root in env_roots:
        for rel in ('default/openharmony/toolchains/hdc.exe', 'toolchains/hdc.exe'):
            candidate = os.path.join(root, *rel.split('/'))
            if os.path.exists(candidate):
                return candidate
    patterns = [
        r'C:\Program Files\DevEco Studio*\sdk\default\openharmony\toolchains\hdc.exe',
        r'C:\Program Files\Huawei\DevEco Studio*\sdk\default\openharmony\toolchains\hdc.exe',
    ]
    for pat in patterns:
        hits = sorted(glob.glob(pat))
        if hits:
            return hits[0]
    return None


def device_list():
    """列出设备，返回 [(名字, 串)]。"""
    code, out = dcli(['device', 'list'])
    if code != 0:
        return []
    devs = []
    for line in out.splitlines():
        m = re.search(r'^\s*(\S.*?)\s{2,}([A-Za-z0-9_.:-]+)\s{2,}', line)
        if m and m.group(2) not in ('Kind', 'Name'):
            devs.append((m.group(1).strip(), m.group(2)))
    return devs


def pick_device(explicit=None):
    """挑一个设备：显式指定 > 第一个真机 > 第一个设备。"""
    if explicit:
        return explicit
    devs = device_list()
    if not devs:
        raise SystemExit('没有可用设备（devecocli device list 为空）')
    for _name, serial in devs:
        if 'emulator' not in serial and '127.0.0.1' not in serial:
            return serial
    return devs[0][1]


# ─────────────────────────── 界面操作 ───────────────────────────

def layout(device):
    """拉当前界面的节点树。"""
    code, out = dcli(['ui', 'layout', '--device', device])
    if code != 0:
        return []
    nodes = []
    for line in out.splitlines():
        m = NODE_RE.match(line)
        if not m:
            continue
        kind, x1, y1, x2, y2, text, attrs = m.groups()
        nodes.append(Node(kind, int(x1), int(y1), int(x2), int(y2),
                          text or '', attrs or ''))
    return nodes


def find_nodes(nodes, text, exact=False, clickable_only=False, use_re=False):
    """按文字找节点。

    `use_re=True` 时 `text` 当**正则**（用例里文案会变时更稳，
    比如「开始阅读 / 继续阅读」两种可能）。
    """
    hits = []
    rx = re.compile(text) if use_re else None
    for n in nodes:
        if not n.text:
            continue
        if clickable_only and not n.clickable:
            continue
        if rx is not None:
            if rx.search(n.text):
                hits.append(n)
        elif (n.text == text) if exact else (text in n.text):
            hits.append(n)
    return hits


def pick_hit(hits, index=None):
    """多个命中时**优先可点击的**——那才是用户会点的东西。

    「跑」这种字既出现在按钮上也出现在说明文字里，
    不做这个取舍就会点到说明文字上去。
    """
    if not hits:
        return None
    if index is None:
        clickable = [n for n in hits if n.clickable]
        if clickable:
            return clickable[0]
        return hits[0]
    return hits[index]


def clear_input(device):
    """把输入框清空。

    首选点输入框旁边的「×」按钮——探针台有，点一下就清空。
    它**只在有内容时才出现**，正好符合「要清空」的前提。

    没有「×」时退回 hdc 连发删除键（数字码 67；名字形式
    DEL / KEYCODE_DEL 设备端不认，会报「Invalid parameters」）。
    """
    nodes = layout(device)
    for n in nodes:
        if n.text in ('×', '✕', 'x', 'X') and n.clickable:
            x, y = n.center
            dcli(['ui', 'click', str(x), str(y), '--device', device])
            time.sleep(0.8)
            return True
    hdc = find_hdc()
    if hdc is None:
        return False
    cmd = ('i=0; while [ $i -lt 24 ]; do uitest uiInput keyEvent 67; '
           'i=$((i+1)); done')
    subprocess.run([hdc, '-t', device, 'shell', cmd], capture_output=True)
    return True


def focus_input(device, into_text=None, into_kind=None, into=None):
    """聚焦输入框。三种方式：坐标 / 按文字 / 按控件类型。

    按类型最稳：探针台的搜索框没有文字（只有 placeholder），
    但类型恒是 TextInput——不用记坐标。
    返回 (x, y, 当前内容)。
    """
    if into:
        dcli(['ui', 'click', str(into[0]), str(into[1]), '--device', device])
        time.sleep(0.6)
        return (into[0], into[1], '')
    if into_text or into_kind:
        for n in layout(device):
            if into_kind and n.kind != into_kind:
                continue
            if into_text and into_text not in n.text:
                continue
            x, y = n.center
            dcli(['ui', 'click', str(x), str(y), '--device', device])
            time.sleep(0.6)
            return (x, y, n.text)
    return None


def wait_for(device, text, timeout=10.0, absent=False, use_re=False):
    """等文字出现（或消失）。返回是否等到。"""
    deadline = time.time() + timeout
    while time.time() < deadline:
        hits = find_nodes(layout(device), text, False, False, use_re)
        if absent and not hits:
            return True
        if not absent and hits:
            return True
        time.sleep(0.4)
    return False


def take_shot(device, name):
    """截图到 legado-harmony/test/shots/。"""
    SHOTS.mkdir(parents=True, exist_ok=True)
    path = SHOTS / (name + '.png')
    dcli(['ui', 'screenshot', '--device', device, '--path', str(path)])
    return path


# ─────────────────────────── 命令行 ───────────────────────────

def cmd_dump(args):
    device = pick_device(args.device)
    nodes = layout(device)
    print('设备: %s   节点 %d' % (device, len(nodes)))
    for n in nodes:
        if n.text and (n.clickable or args.all):
            print('  %-10s [%4d,%4d,%4d,%4d] %r %s'
                  % (n.kind, n.x1, n.y1, n.x2, n.y2, n.text, n.attrs))
    return 0


def cmd_click(args):
    device = pick_device(args.device)
    hits = find_nodes(layout(device), args.text, args.exact, args.clickable, args.re)
    node = pick_hit(hits, args.index)
    if node is None:
        print('找不到文字 %r' % args.text, file=sys.stderr)
        print('当前界面可点的：', file=sys.stderr)
        for n in layout(device):
            if n.text and n.clickable:
                print('  %r' % n.text, file=sys.stderr)
        return 2
    x, y = node.center
    code, out = dcli(['ui', 'click', str(x), str(y), '--device', device])
    print('点 %r 于 (%d,%d)' % (node.text, x, y))
    if code != 0:
        print(out, file=sys.stderr)
        return code
    return 0


def cmd_shot(args):
    device = pick_device(args.device)
    path = take_shot(device, args.name)
    print('截图 → %s' % path.relative_to(ROOT))
    return 0


def cmd_swipe(args):
    device = pick_device(args.device)
    cmd = ['ui', 'swipe', str(args.frm[0]), str(args.frm[1]),
           str(args.to[0]), str(args.to[1]), '--device', device]
    if args.speed:
        cmd += ['--speed', str(args.speed)]
    code, out = dcli(cmd)
    if code != 0:
        print(out, file=sys.stderr)
    return code


def cmd_type(args):
    device = pick_device(args.device)
    at = focus_input(device, args.into_text, args.into_kind, args.into)
    if at is None:
        print('找不到输入框', file=sys.stderr)
        return 2
    # 只有**有内容**才清。清空会把输入框重建、焦点随之丢失，
    # 所以清完必须重新聚焦一次再输入。
    if args.clear and at[2]:
        clear_input(device)
        at = focus_input(device, args.into_text, args.into_kind, args.into)
        if at is None:
            print('清空后找不到输入框', file=sys.stderr)
            return 2
    # 带上坐标：某些设备上不传坐标时输入会落到别处
    code, out = dcli(['ui', 'text', args.text, str(at[0]), str(at[1]),
                      '--device', device])
    if code != 0:
        print(out, file=sys.stderr)
    return code


# ─────────────────────────── 用例执行 ───────────────────────────

def run_case(path, device_override=None):
    """跑一个用例文件。返回 0 = 全过。"""
    case = json.loads(Path(path).read_text(encoding='utf-8'))
    device = device_override or case.get('device') or pick_device()
    name = case.get('name', Path(path).stem)
    LOGS.mkdir(parents=True, exist_ok=True)
    stamp = time.strftime('%Y%m%d-%H%M%S')
    log_path = LOGS / ('%s-%s.log' % (name, stamp))
    lines = []

    def log(msg):
        line = '[%s] %s' % (time.strftime('%H:%M:%S'), msg)
        lines.append(line)
        print(line)

    log('用例 %s   设备 %s' % (name, device))
    failed = 0
    for i, step in enumerate(case.get('steps', []), 1):
        action = step.get('do')
        try:
            if action == 'tap':
                hits = find_nodes(layout(device), step['text'],
                                  step.get('exact', False), False,
                                  bool(step.get('re')))
                node = pick_hit(hits, step.get('index'))
                if node is None:
                    raise AssertionError('找不到可点的 %r' % step['text'])
                x, y = node.center
                dcli(['ui', 'click', str(x), str(y), '--device', device])
                log('  %d tap %r @(%d,%d)' % (i, node.text, x, y))
            elif action == 'wait':
                if not wait_for(device, step['text'],
                                float(step.get('timeout', 10)),
                                use_re=bool(step.get('re'))):
                    raise AssertionError('等不到 %r' % step['text'])
                log('  %d wait %r' % (i, step['text']))
            elif action == 'assert':
                hits = find_nodes(layout(device), step['text'],
                                  step.get('exact', False), False,
                                  bool(step.get('re')))
                want_absent = bool(step.get('not'))
                if want_absent and hits:
                    raise AssertionError('不该有 %r，却有 %r'
                                         % (step['text'], hits[0].text))
                if not want_absent and not hits:
                    raise AssertionError('断言失败：没有 %r' % step['text'])
                log('  %d assert %r' % (i, step['text']))
            elif action == 'type':
                at = focus_input(device, step.get('into_text'),
                                 step.get('into_kind'), step.get('into'))
                if at is None:
                    raise AssertionError('找不到输入框')
                if step.get('clear') and at[2]:
                    clear_input(device)
                    at = focus_input(device, step.get('into_text'),
                                     step.get('into_kind'), step.get('into'))
                    if at is None:
                        raise AssertionError('清空后找不到输入框')
                dcli(['ui', 'text', step['text'], str(at[0]), str(at[1]),
                      '--device', device])
                log('  %d type %r' % (i, step['text']))
            elif action == 'swipe':
                cmd = ['ui', 'swipe', str(step['from'][0]), str(step['from'][1]),
                       str(step['to'][0]), str(step['to'][1]), '--device', device]
                if step.get('speed'):
                    cmd += ['--speed', str(step['speed'])]
                dcli(cmd)
                log('  %d swipe (%d,%d)→(%d,%d)' % (i, step['from'][0],
                                                    step['from'][1],
                                                    step['to'][0], step['to'][1]))
            elif action == 'shot':
                path = take_shot(device, step['name'])
                log('  %d shot → %s' % (i, path.name))
            elif action == 'sleep':
                time.sleep(float(step.get('sec', 1)))
                log('  %d sleep %ss' % (i, step.get('sec', 1)))
            else:
                raise AssertionError('未知动作 %r' % action)
        except Exception as e:  # noqa: BLE001 - 用例失败要继续跑完并汇总
            failed += 1
            log('  %d **失败** %s: %s' % (i, action, e))
    log('结果：%s（失败 %d 步）' % ('PASS' if failed == 0 else 'FAIL', failed))
    log_path.write_text('\n'.join(lines) + '\n', encoding='utf-8')
    print('日志 → %s' % log_path.relative_to(ROOT))
    return 0 if failed == 0 else 1


def main():
    ap = argparse.ArgumentParser(description='按控件文字驱动的 UI 自动化')
    sub = ap.add_subparsers(dest='cmd', required=True)

    def dev(p):
        p.add_argument('--device', help='设备串（默认自动挑）')

    p = sub.add_parser('dump', help='打印当前界面的可点节点')
    p.add_argument('--all', action='store_true', help='连不可点的也打印')
    dev(p)
    p.set_defaults(func=cmd_dump)

    p = sub.add_parser('click', help='按文字点击')
    p.add_argument('--text', required=True)
    p.add_argument('--exact', action='store_true', help='精确匹配')
    p.add_argument('--re', action='store_true', help='把 --text 当正则')
    p.add_argument('--clickable', action='store_true', help='只找可点的')
    p.add_argument('--index', type=int, help='多个命中时选第几个')
    dev(p)
    p.set_defaults(func=cmd_click)

    p = sub.add_parser('shot', help='截图到 legado-harmony/test/shots/')
    p.add_argument('--name', required=True)
    dev(p)
    p.set_defaults(func=cmd_shot)

    p = sub.add_parser('swipe', help='滑动')
    p.add_argument('--from', dest='frm', nargs=2, type=int, required=True)
    p.add_argument('--to', nargs=2, type=int, required=True)
    p.add_argument('--speed', type=int)
    dev(p)
    p.set_defaults(func=cmd_swipe)

    p = sub.add_parser('type', help='输入文字')
    p.add_argument('--text', required=True)
    p.add_argument('--into', nargs=2, type=int, help='先点这个坐标聚焦')
    p.add_argument('--into-text', help='先点含这段文字的控件来聚焦')
    p.add_argument('--into-kind', help='先点这种类型的控件来聚焦（如 TextInput）')
    p.add_argument('--clear', action='store_true', help='先清空输入框')
    dev(p)
    p.set_defaults(func=cmd_type)

    p = sub.add_parser('run', help='跑测试用例')
    p.add_argument('case', help='用例 JSON 路径')
    dev(p)
    p.set_defaults(func=lambda a: run_case(a.case, a.device))

    args = ap.parse_args()
    sys.exit(args.func(args))


if __name__ == '__main__':
    main()
