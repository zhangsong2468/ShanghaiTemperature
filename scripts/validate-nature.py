#!/usr/bin/env python3
"""Release gate for the offline nature catalogue; stdlib only."""
import argparse
import json
import math
import re
import struct
from collections import Counter
from pathlib import Path

ROOT=Path(__file__).resolve().parents[1]
OUT=ROOT/'App/Resources/Nature'
PROFILES={'bird','heron','gull','raptor','duck','songbird','fish','cyprinid','eel','flatfish','plant','tree','conifer','flower','grass','fern','moss','aquatic'}

def check(ok,msg):
    if not ok: raise SystemExit('ERROR: '+msg)

def validate(preview=False):
    source=json.loads((OUT/'SOURCES.json').read_text()); ids=set(); taxa=set(); by_category={}; profiles=Counter()
    check(preview or source['mode']=='full','preview data may not be released; run build-nature.py without --preview')
    for category in ('bird','fish','plant'):
        rows=json.loads((OUT/(category+'.json')).read_text())
        if preview:
            check(len(rows) > 0, f'{category}: preview catalogue is empty')
        elif category == 'fish':
            check(len(rows) >= 1000, f'{category}: {len(rows)} records; expected at least 1000')
        else:
            check(len(rows) == 1000, f'{category}: {len(rows)} records; expected 1000')
        tiers=Counter()
        for r in rows:
            sid=r['id']; scientific=r['scientific']; check(re.fullmatch(r'(?:inat\.\d+|seed\.[a-z0-9_]+)',sid) is not None,sid+' invalid ID')
            check(preview or sid.startswith('inat.'),sid+' not resolved to active source ID')
            check(sid not in ids and scientific.casefold() not in taxa,sid+' duplicate taxon'); ids.add(sid); taxa.add(scientific.casefold())
            check(r['category']==category and type(r['tier'])==int and 1<=r['tier']<=10,sid+' invalid category/tier')
            check(re.search(r'[\u3400-\u9fff]',r['zh']) and re.search('[a-zA-Z]',r['en']) and not re.search(r'[\u3400-\u9fff]',r['en']) and r['en'].casefold()!=scientific.casefold(),sid+' invalid bilingual name')
            check(0<len(r['description'])<=80 and bool(r['region']) and bool(r['source']),sid+' invalid description/source')
            check(r['profile'] in PROFILES and r['activity'] in ('any','diurnal','nocturnal','crepuscular'),sid+' invalid morphology/activity')
            check(len(r['months'])==12 and all(isinstance(x,(int,float)) and math.isfinite(x) and 0<x<=5 for x in r['months']),sid+' invalid season profile')
            check(isinstance(r['frequency'],(int,float)) and math.isfinite(r['frequency']) and r['frequency']>0,sid+' invalid weight')
            tiers[r['tier']]+=1; profiles[(category,r['profile'])]+=1
        check(source['count'][category]==len(rows),category+' source count mismatch')
        print(category, len(rows),'tiers',dict(sorted(tiers.items())))
        by_category[category]=len(rows)
    art=json.loads((OUT/'ART.json').read_text())
    for sid,p in art.items():
        check(sid in ids and p['kind']=='species' and p['file']=='Silhouettes/'+sid+'.png',sid+' invalid artwork reference')
        check(isinstance(p.get('license'), str) and isinstance(p.get('attribution'), str) and p['source'].startswith('https://') and (bool(p.get('changes')) or bool(p.get('colorFile'))), sid+' missing artwork provenance')
        check(isinstance(p.get('licenseURL'), str), sid+' invalid license metadata')
        if (OUT/p['file']).exists() or p.get('changes') or not p.get('colorFile'):
            with (OUT/p['file']).open('rb') as f: header=f.read(29)
            check(header[:8]==b'\x89PNG\r\n\x1a\n' and header[12:16]==b'IHDR' and struct.unpack('>II',header[16:24])==(128,128) and header[25]==6,sid+' expected 128x128 RGBA PNG')
        if p.get('colorCredit') is not None:
            credit=p['colorCredit']
            check(bool(credit.get('attribution')) and credit.get('source','').startswith('https://')
                  and bool(credit.get('license')) and credit.get('licenseURL','').startswith('https://'),
                  sid+' invalid separate color photo attribution')
        if p.get('colorFile') is not None:
            check(p['colorFile']=='ColorPhotos/'+sid+'.jpg' and bool(p.get('colorChanges')),sid+' invalid color photo reference/provenance')
            photo=OUT/p['colorFile']
            check(photo.is_file() and 4<=photo.stat().st_size<=1024*1024,sid+' missing or oversized color photo')
            raw=photo.read_bytes()
            check(raw.startswith(b'\xff\xd8') and raw.endswith(b'\xff\xd9'),sid+' invalid JPEG markers')
    colors={p['colorFile'] for p in art.values() if p.get('colorFile') is not None}
    actual_colors={str(p.relative_to(OUT)) for p in (OUT/'ColorPhotos').glob('*.jpg')}
    check(colors==actual_colors,'unreferenced color photos; inspect resources before releasing')
    print(f'Approved color photos: {len(colors)}/{len(art)}')
    referenced={p['file'] for p in art.values() if (OUT/p['file']).is_file()}
    actual={str(p.relative_to(OUT)) for p in (OUT/'Silhouettes').glob('*.png')}
    check(actual==referenced,'unreferenced silhouette files; inspect resources before releasing')
    print('Plant morphology profiles:',{profile:n for (c,profile),n in profiles.items() if c=='plant'})
    if not preview:
        check(profiles[('plant','moss')]>0 and profiles[('plant','fern')]>0,'plants must include moss and fern profiles')
    print(f'Approved species icons: {len(art)}/{len(ids)}; generic silhouettes: {len(ids)-len(art)}')
    print('PASS: Nature '+('preview' if preview else 'release')+' validation')

if __name__=='__main__':
    p=argparse.ArgumentParser(); p.add_argument('--preview',action='store_true'); validate(p.parse_args().preview)
