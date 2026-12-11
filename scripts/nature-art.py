#!/usr/bin/env python3
"""Prepare photo-derived icons, then explicitly approve visually checked candidates."""
import argparse
import io
import json
import shutil
import re
import time
import urllib.request
from pathlib import Path

ROOT=Path(__file__).resolve().parents[1]
OUT=ROOT/'App/Resources/Nature'
DEFAULT=Path.home()/'Library/Caches/ShanghaiTemperature-Nature-v1'


def atomic_json(path, data):
    p=path.with_suffix('.tmp'); p.write_text(json.dumps(data,ensure_ascii=False,indent=2)+'\n'); p.replace(path)


def catalog():
    return {s['id']:s for c in ('bird','fish','plant') for s in json.loads((OUT/(c+'.json')).read_text())}


def valid_source(p):
    return p.get('license') in ('cc0','cc-by') and bool(p.get('attribution')) and str(p.get('source','')).startswith('https://') and str(p.get('url','')).startswith('https://')


def make_icon(raw, session):
    from PIL import Image, ImageOps
    from rembg import remove
    original=ImageOps.exif_transpose(Image.open(io.BytesIO(raw))).convert('RGB')
    original.thumbnail((768,768),Image.Resampling.LANCZOS)
    cut=remove(original,session=session).convert('RGBA')
    alpha=cut.getchannel('A')
    mask=alpha.point(lambda x:255 if x>=128 else 0)
    box=mask.getbbox()
    if not box: raise ValueError('no confident foreground')
    # Reject very small masks or almost-full image masks (likely bad cutout).
    area=mask.histogram()[255]/(mask.width*mask.height)
    if area<0.015 or area>0.94: raise ValueError(f'foreground area suspicious: {area:.3f}')
    cut=cut.crop(box); alpha=cut.getchannel('A').point(lambda x:0 if x<24 else x)
    gray=ImageOps.grayscale(cut.convert('RGB'))
    # Four cool gray values; preserve internal contrast instead of a black blob.
    levels=[(85,91,98),(133,139,146),(173,179,186),(213,217,222)]
    vals=[0 if i<64 else 1 if i<128 else 2 if i<192 else 3 for i in range(256)]
    q=Image.new('RGB',gray.size); q.putdata([levels[vals[x]] for x in gray.getdata()]); q.putalpha(alpha)
    q.thumbnail((112,112),Image.Resampling.LANCZOS)
    result=Image.new('RGBA',(128,128),(0,0,0,0)); result.alpha_composite(q,((128-q.width)//2,(128-q.height)//2))
    return original,result


def prepare(args):
    from PIL import Image, ImageDraw
    from rembg import new_session
    species=catalog(); candidates=json.loads((args.cache/'photo-candidates.json').read_text())
    review=args.cache/'review'; review.mkdir(parents=True,exist_ok=True)
    metadata_file=review/'candidates.json'; metadata=json.loads(metadata_file.read_text()) if metadata_file.exists() else {}
    entries=sorted((s for s in species.values() if s['id'] in candidates),key=lambda s:(s['tier'],s['category'],s['scientific']))
    session=new_session('u2net')
    done=0; failed=0
    for s in entries:
        sid=s['id']; p=candidates[sid]
        if sid in metadata and (review/(sid+'.png')).exists() and (review/(sid+'.jpg')).exists(): continue
        if not valid_source(p): continue
        if args.limit and done+failed>=args.limit: break
        print(f'[{done+failed+1}] {s["zh"]} {s["scientific"]} {sid}',flush=True)
        try:
            time.sleep(1.15)
            request=urllib.request.Request(p['url'],headers={'User-Agent':'ShanghaiTemperature-Nature/1.0'})
            with urllib.request.urlopen(request,timeout=45) as response:
                raw=response.read(12*1024*1024+1)
            if len(raw)>12*1024*1024: raise ValueError('image too large')
            original,icon=make_icon(raw,session)
            original.thumbnail((240,180)); original.save(review/(sid+'.jpg'),quality=85)
            icon.save(review/(sid+'.png'),optimize=True)
            metadata[sid]={**p,'scientific':s['scientific'],'zh':s['zh']}
            atomic_json(metadata_file,metadata); done+=1
        except Exception as e:
            print('  SKIP:',e,flush=True); failed+=1
    # Side-by-side contact sheets in the local review directory, not the app.
    valid=[sid for sid in metadata if sid in species and (review/(sid+'.png')).exists() and (review/(sid+'.jpg')).exists()]
    for page in range(0,len(valid),30):
        ids=valid[page:page+30]
        sheet=Image.new('RGB',(1000,((len(ids)+2)//3)*182),'#F0F1F3'); draw=ImageDraw.Draw(sheet)
        for i,sid in enumerate(ids):
            x=(i%3)*333; y=(i//3)*182
            original=Image.open(review/(sid+'.jpg')).convert('RGB'); original.thumbnail((186,135)); sheet.paste(original,(x+5,y+5))
            icon=Image.open(review/(sid+'.png')).convert('RGBA'); icon.thumbnail((120,120)); sheet.paste(icon,(x+200,y+5),icon)
            draw.text((x+5,y+145),sid,fill='#333333'); draw.text((x+5,y+158),species[sid]['scientific'][:48],fill='#333333')
        sheet.save(review/f'contact-{page//30+1:03}.jpg',quality=88)
    print(f'Prepared={done}, skipped={failed}; inspect {review}/contact-*.jpg and source licenses before approval.')


def color_photo(review, sid):
    """Use the already reviewed color thumbnail; never download again."""
    from PIL import Image
    src=review/(sid+'.jpg')
    with Image.open(src) as img:
        if img.format!='JPEG' or img.mode!='RGB' or not (1<=img.width<=240 and 1<=img.height<=180):
            raise SystemExit(f'Invalid color photo: {src}')
        img.verify()
    if src.stat().st_size>1024*1024:
        raise SystemExit(f'Color photo too large: {src}')
    return src, 'ColorPhotos/'+sid+'.jpg'


def add_colors(args):
    """Backfill color files ONLY for previously approved gray artwork."""
    review=args.cache/'review'; manifest=OUT/'ART.json'
    art=json.loads(manifest.read_text()); metadata=json.loads((review/'candidates.json').read_text())
    copies=[]; skipped=[]
    for sid, entry in art.items():
        if entry.get('colorFile') and (OUT/entry['colorFile']).is_file(): continue
        p=metadata.get(sid,{}); gray=review/(sid+'.png'); installed=OUT/entry['file']
        if (not valid_source(p) or any(entry.get(k)!=p.get(k) for k in ('license','attribution','source'))
                or not gray.is_file() or not installed.is_file() or gray.read_bytes()!=installed.read_bytes()
                or not (review/(sid+'.jpg')).is_file()):
            skipped.append(sid); continue
        src, rel=color_photo(review,sid)
        copies.append((src,OUT/rel)); entry['colorFile']=rel
        entry['colorChanges']='original color retained; EXIF orientation, resizing and JPEG encoding'
    for src,dst in copies:
        dst.parent.mkdir(parents=True,exist_ok=True); shutil.copyfile(src,dst)
    atomic_json(manifest,art)
    print(f'Color photos added: {len(copies)}; skipped: {len(skipped)}')
    for sid in skipped: print('  SKIP (review missing or source mismatch):',sid)


def approve(args):
    from PIL import Image
    review=args.cache/'review'; species=catalog(); metadata=json.loads((review/'candidates.json').read_text())
    approved=[line.split('#',1)[0].strip().split() for line in args.ids.read_text().splitlines() if line.split('#',1)[0].strip()]
    if not approved: raise SystemExit('approval list is empty')
    manifest=OUT/'ART.json'; art=json.loads(manifest.read_text()) if manifest.exists() else {}
    copies=[]
    for parts in approved:
        sid=parts[0]
        if len(parts)>2: raise SystemExit(f'Invalid approval row: {parts}')
        if sid not in species or sid not in metadata or not valid_source(metadata[sid]): raise SystemExit(f'Invalid approval: {sid}')
        p=metadata[sid]; src=review/(sid+'.png')
        license_url=parts[1] if len(parts)==2 else 'https://creativecommons.org/publicdomain/zero/1.0/' if p['license']=='cc0' else ''
        if p['license']=='cc-by' and not re.fullmatch(r'https://creativecommons.org/licenses/by/(?:1\.0|2\.0|2\.5|3\.0|4\.0)/(?:[a-zA-Z-]+/)?',license_url):
            raise SystemExit(f'{sid}: add exact CC BY license URL checked on original photo page')
        if p['license']=='cc0' and license_url!='https://creativecommons.org/publicdomain/zero/1.0/': raise SystemExit(f'{sid}: wrong CC0 URL')
        with Image.open(src) as img:
            if img.mode!='RGBA' or img.size!=(128,128): raise SystemExit(f'Invalid PNG: {src}')
        rel='Silhouettes/'+sid+'.png'; copies.append((src,OUT/rel))
        color_src,color_rel=color_photo(review,sid); copies.append((color_src,OUT/color_rel))
        art[sid]={'file':rel,'colorFile':color_rel,'colorChanges':'original color retained; EXIF orientation, resizing and JPEG encoding','kind':'species','attribution':p['attribution'],'source':p['source'],'license':p['license'],
                  'changes':'background removal, four-tone recoloring, cropping and scaling','licenseURL':license_url}
    for src,dst in copies: dst.parent.mkdir(parents=True,exist_ok=True); shutil.copyfile(src,dst)
    atomic_json(manifest,art)
    print('Approved species icons:',len(art))
    print('Approved color photos:',sum(bool(p.get('colorFile')) for p in art.values()))


def main():
    p=argparse.ArgumentParser(description=__doc__); p.add_argument('--cache',type=Path,default=DEFAULT)
    sub=p.add_subparsers(dest='command',required=True)
    a=sub.add_parser('prepare'); a.add_argument('--limit',type=int,default=30,help='0 processes all eligible candidates'); a.set_defaults(func=prepare)
    b=sub.add_parser('approve'); b.add_argument('ids',type=Path,help='Manually checked species IDs, one per line; CC BY requires exact license URL as second field'); b.set_defaults(func=approve)
    c=sub.add_parser('add-colors',help='Reuse cached color photos for already approved artwork'); c.set_defaults(func=add_colors)
    args=p.parse_args(); args.func(args)
if __name__=='__main__': main()
