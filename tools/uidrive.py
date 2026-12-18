import json, subprocess, sys, re, os

def hdc(*args):
    r = subprocess.run(['hdc'] + list(args), capture_output=True, text=True, shell=False,
                       encoding='utf-8', errors='replace')
    return r.stdout + r.stderr

def dump():
    o = hdc('shell', 'uitest', 'dumpLayout', '-p', '/data/local/tmp/uitmp.json')
    if 'saved' not in o.lower():
        print('dumpLayout 失败:', o.strip()[:200])
    o = hdc('file', 'recv', '/data/local/tmp/uitmp.json', 'uitmp.json')
    if 'finish' not in o.lower():
        print('recv 失败:', o.strip()[:200])
    with open('uitmp.json', encoding='utf-8') as f:
        return json.load(f)

def find(root, pred, out):
    a = root.get('attributes', {})
    if pred(a):
        out.append(root)
    for c in root.get('children', []):
        find(c, pred, out)
    return out

def bounds(a):
    m = re.match(r'\[(\d+),(\d+)\]\[(\d+),(\d+)\]', a.get('bounds', ''))
    if not m:
        return None
    x1, y1, x2, y2 = map(int, m.groups())
    return (x1 + x2) // 2, (y1 + y2) // 2

def click_text(text, exact=False):
    root = dump()
    out = find(root, lambda a: (a.get('text', '') == text if exact else text in a.get('text', '')), [])
    if not out:
        print('找不到:', text)
        return False
    b = bounds(out[0].get('attributes', {}))
    if not b:
        print('节点无 bounds:', text)
        return False
    hdc('shell', 'uitest', 'uiInput', 'click', str(b[0]), str(b[1]))
    print('点击', text, 'at', b)
    return True

def texts():
    root = dump()
    out = find(root, lambda a: a.get('text', '').strip() != '', [])
    for n in out[:50]:
        a = n.get('attributes', {})
        print(a.get('type', '')[:12], '|', a.get('text', '')[:26], '|', a.get('bounds', ''))

if __name__ == '__main__':
    cmd = sys.argv[1] if len(sys.argv) > 1 else 'texts'
    if cmd == 'tap':
        click_text(sys.argv[2])
    elif cmd == 'texts':
        texts()
