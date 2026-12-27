#!/usr/bin/env python3
"""List and stage grayscale icons for color photos changed in v1.6.0."""
import argparse
import csv
import importlib.util
import json
import shutil
import subprocess
from pathlib import Path

from PIL import Image, ImageDraw

ROOT = Path(__file__).resolve().parents[1]
NATURE = ROOT / 'App/Resources/Nature'
DEFAULT_OUT = ROOT / 'nature-gray-v1.6.0-review'


def changed():
    rows = []
    names = {s['id']: s for category in ('bird', 'fish', 'plant')
             for s in json.loads((NATURE / (category + '.json')).read_text())}
    raw = subprocess.check_output(['git', 'diff', '--name-status', 'v1.5.8..v1.6.0',
                                   '--', 'App/Resources/Nature/ColorPhotos'],
                                  cwd=ROOT, text=True)
    for line in raw.splitlines():
        status, path = line.split('\t')
        if status not in ('A', 'M'):
            continue
        sid = Path(path).stem
        species = names[sid]
        rows.append({'id': sid, 'type': '新增' if status == 'A' else '替换',
                     'zh': species['zh'], 'en': species['en'],
                     'gray': '缺失' if not (NATURE / 'Silhouettes' / (sid + '.png')).is_file() else '旧版待更新'})
    return rows


def write_list(rows, out):
    out.mkdir(parents=True, exist_ok=True)
    with (out / '清单.csv').open('w', encoding='utf-8-sig', newline='') as f:
        writer = csv.DictWriter(f, fieldnames=('id', 'type', 'zh', 'en', 'gray'))
        writer.writeheader()
        writer.writerows(rows)
    print(f'清单：{out / "清单.csv"}；共 {len(rows)} 张')


def prepare(rows, out, limit):
    from rembg import new_session
    spec = importlib.util.spec_from_file_location('nature_art', ROOT / 'scripts/nature-art.py')
    art = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(art)
    icons = out / '候选灰图'
    icons.mkdir(parents=True, exist_ok=True)
    session = new_session('u2net')
    count = 0
    for row in rows:
        sid = row['id']
        dest = icons / (sid + '.png')
        if dest.exists():
            continue
        try:
            _, icon = art.make_icon((NATURE / 'ColorPhotos' / (sid + '.jpg')).read_bytes(), session)
            icon.save(dest, optimize=True)
            count += 1
            print(f'{count}: {sid} {row["zh"]}', flush=True)
        except Exception as e:
            print(f'失败 {sid}: {e}', flush=True)
        if limit and count >= limit:
            break
    print(f'本次生成 {count} 张；输出：{icons}')


def pairs(rows, out, limit):
    """Place each current color photo beside its generated gray icon in one folder."""
    from rembg import new_session
    spec = importlib.util.spec_from_file_location('nature_art', ROOT / 'scripts/nature-art.py')
    art = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(art)
    session = new_session('u2net')
    count = 0
    for row in rows:
        sid = row['id']
        color = out / f'{sid}-0-color.jpg'
        gray = out / f'{sid}-1-gray.png'
        if not color.exists():
            shutil.copyfile(NATURE / 'ColorPhotos' / (sid + '.jpg'), color)
        if gray.exists():
            continue
        try:
            _, icon = art.make_icon(color.read_bytes(), session)
            icon.save(gray, optimize=True)
            count += 1
            print(f'{count}: {sid} {row["zh"]}', flush=True)
        except Exception as e:
            print(f'失败 {sid}: {e}', flush=True)
        if limit and count >= limit:
            break
    print(f'本次生成 {count} 张；平铺目录：{out}')


def sheets(rows, out):
    icons = out / '候选灰图'
    pages = out / '对照图'
    pages.mkdir(parents=True, exist_ok=True)
    ready = [row for row in rows if (icons / (row['id'] + '.png')).exists()]
    for start in range(0, len(ready), 24):
        sheet = Image.new('RGB', (1050, 8 * 160), '#f0f1f3')
        draw = ImageDraw.Draw(sheet)
        for i, row in enumerate(ready[start:start + 24]):
            sid = row['id']
            x, y = (i % 3) * 350, (i // 3) * 160
            with Image.open(NATURE / 'ColorPhotos' / (sid + '.jpg')) as photo:
                photo = photo.convert('RGB')
                photo.thumbnail((170, 120))
                sheet.paste(photo, (x + 5, y + 5))
            with Image.open(icons / (sid + '.png')) as icon:
                sheet.paste(icon, (x + 190, y + 2), icon)
            draw.text((x + 5, y + 130), sid, fill='#222222')
        sheet.save(pages / f'{start // 24 + 1:03}.jpg', quality=90)
    print(f'对照图：{pages}；包含 {len(ready)} 张候选灰图')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=('list', 'prepare', 'sheets', 'pairs'))
    parser.add_argument('--out', type=Path, default=DEFAULT_OUT)
    parser.add_argument('--limit', type=int, default=0, help='本次最多生成多少张；0 表示全部')
    args = parser.parse_args()
    rows = changed()
    write_list(rows, args.out)
    if args.command == 'prepare':
        prepare(rows, args.out, args.limit)
        sheets(rows, args.out)
    elif args.command == 'pairs':
        pairs(rows, args.out, args.limit)
    elif args.command == 'sheets':
        sheets(rows, args.out)


if __name__ == '__main__':
    main()
