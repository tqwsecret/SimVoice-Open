#!/usr/bin/python3
"""公共留言模板：自动接听时放的提示音，所有账号都能选，每台 SIM 各选各的。

文件在 <语音目录>/greetings/<编号>.wav，编号是内容 sha256 的前 12 位；名字和顺序在 index.json（只有主控有）。
节点由 node_sync 自动同步，新加的节点也一样。录音自己带结尾的「嘀」，放完直接开始录留言。

在主控上管理（root）：
  python3 greetings.py add 文件.wav 名字     加一段（8kHz 单声道 16bit）；同一段再加一次 = 改名
  python3 greetings.py list
  python3 greetings.py remove 编号           选了它的 SIM 自动改放系统默认
"""
import hashlib, json, os, re, sys, tempfile, wave
from pathlib import Path

ROOT = '/var/lib/simvoice-voice'
FOLDER = 'greetings'
ID = r'[0-9a-f]{12}'
MAX_SECONDS = 60


def path(root, ident):
    if not isinstance(ident, str) or not re.fullmatch(ID, ident):
        raise ValueError('留言编号无效')
    return Path(root) / FOLDER / (ident + '.wav')


def identify(data):
    return hashlib.sha256(data).hexdigest()[:12]


def write(target, data):
    """原子替换；Asterisk 要能读。"""
    target.parent.mkdir(exist_ok=True)
    os.chmod(target.parent, 0o755)
    with tempfile.NamedTemporaryFile(dir=target.parent, delete=False) as temp:
        temp.write(data)
    os.chmod(temp.name, 0o644)
    os.replace(temp.name, target)


def listing(root):
    """[{id, name}]；没有模板或清单读不出来都是空列表。"""
    try:
        items = json.loads((Path(root) / FOLDER / 'index.json').read_text())
        return [dict(id=item['id'], name=item['name']) for item in items if path(root, item['id']).is_file()]
    except (OSError, ValueError, KeyError, TypeError):
        return []


def save_index(root, items):
    write(Path(root) / FOLDER / 'index.json', json.dumps(items, ensure_ascii=False).encode())


def add(root, source, name):
    name = name.strip()
    if not 0 < len(name) <= 30:
        raise ValueError('名字要 1～30 个字')
    with wave.open(str(source)) as audio:
        if (audio.getframerate(), audio.getnchannels(), audio.getsampwidth()) != (8000, 1, 2):
            raise ValueError('必须是 8kHz 单声道 16bit 的 WAV')
        if not 0 < audio.getnframes() <= MAX_SECONDS * 8000:
            raise ValueError('长度要在 %d 秒以内' % MAX_SECONDS)
    data = Path(source).read_bytes()
    ident = identify(data)
    write(path(root, ident), data)
    items = listing(root)
    for item in items:
        if item['id'] == ident:
            item['name'] = name
            break
    else:
        items.append(dict(id=ident, name=name))
    save_index(root, items)
    return ident


def remove(root, ident):
    target = path(root, ident)
    save_index(root, [item for item in listing(root) if item['id'] != ident])
    target.unlink(missing_ok=True)


def sync(root, wanted, fetch):
    """节点：缺的用 fetch(编号) 取回来，主控已删的删掉。内容对不上编号就不要。"""
    wanted = {ident for ident in wanted if path(root, ident)}
    for ident in sorted(wanted):
        if path(root, ident).is_file():
            continue
        data = fetch(ident)
        if identify(data) != ident:
            raise ValueError('留言模板 %s 内容不对' % ident)
        write(path(root, ident), data)
    for file in (Path(root) / FOLDER).glob('*.wav'):
        if file.stem not in wanted:
            file.unlink()


def main(args):
    if len(args) == 3 and args[0] == 'add':
        print(add(ROOT, args[1], args[2]))
    elif args == ['list']:
        for item in listing(ROOT):
            print(item['id'], item['name'])
    elif len(args) == 2 and args[0] == 'remove':
        remove(ROOT, args[1])
    else:
        raise SystemExit(__doc__)


if __name__ == '__main__':
    main(sys.argv[1:])
