#!/usr/bin/env python3
"""Prepare extra exact-taxon artwork from Wikimedia Commons for offline review."""
import argparse
import csv
import html
import importlib.util
import json
import re
import time
import os
import gzip
import io
import threading
from concurrent.futures import ThreadPoolExecutor, wait, FIRST_COMPLETED
from collections import Counter
from pathlib import Path
from urllib.parse import urlencode, urlsplit
from urllib.request import Request, urlopen
from urllib.error import HTTPError, URLError
from html.parser import HTMLParser

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('nature_art', HERE / 'nature-art.py')
artmod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(artmod)
COMMONS = 'https://commons.wikimedia.org/w/api.php'
WD = 'https://www.wikidata.org/w/api.php'
DEFAULT = artmod.DEFAULT / 'commons'
UA = 'ShanghaiTemperature-Nature/1.1 (offline species catalogue; https://github.com/zhangsong2468/ShanghaiTemperature)'
CC0 = 'https://creativecommons.org/publicdomain/zero/1.0/'
BY = re.compile(r'https://creativecommons\.org/licenses/by/(?:1\.0|2\.0|2\.5|3\.0|4\.0)/(?:[a-zA-Z-]+/)?')
BAD_NAME = re.compile(r'\b(?:range map|distribution map|distribution|map|logo|diagram|chart|cladogram|stamp|skeleton|skull|fossil|herbarium|illustration|drawing|plate)\b', re.I)

class StopNetwork(Exception):
    pass

class Plain(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.parts = []
    def handle_data(self, data):
        self.parts.append(data)

def plain(value):
    p = Plain(); p.feed(str(value or ''))
    return ' '.join(' '.join(p.parts).split())

def exact_license(url):
    url = str(url or '').strip()
    if url.startswith('//'): url = 'https:' + url
    if url.startswith('http://'): url = 'https://' + url[7:]
    url = url.rstrip('/') + '/'
    if url == CC0: return 'cc0', url
    if BY.fullmatch(url): return 'cc-by', url
    return None

class Network:
    def __init__(self, contact, downloads=2):
        self.ua = UA + ('; contact: ' + contact if contact else '')
        self.stop = threading.Event()
        self.api_lock = threading.Lock()
        self.media_slots = threading.BoundedSemaphore(downloads)
        self.error_lock = threading.Lock()
        self.next_api = 0.0
        self.failures = 0
        self.reason = ''
    def halt(self, reason):
        with self.error_lock:
            if not self.stop.is_set(): self.reason = str(reason)
            self.stop.set()
    def check(self):
        if self.stop.is_set(): raise StopNetwork(self.reason or 'stopped')
    def pause(self, seconds):
        if self.stop.wait(max(0, seconds)): self.check()
    def get(self, url, limit, is_json=False):
        self.check()
        # One Action API request at a time; at most two media requests.
        with (self.api_lock if is_json else self.media_slots):
            self.check()
            if is_json: self.pause(self.next_api - time.monotonic())
            self.pause(getattr(self, "interval", 0.5))
            started = time.monotonic()
            print(f'  REQUEST START: {url}', flush=True)
            req = Request(url, headers={'User-Agent': self.ua,
                'Accept': 'application/json' if is_json else 'image/*',
                'Accept-Encoding': 'gzip' if is_json else 'identity'})
            try:
                with urlopen(req, timeout=20) as r:
                    print(f'  HTTP {r.status}: headers received', flush=True)
                    if is_json:
                        stream = gzip.GzipFile(fileobj=r) if r.headers.get('Content-Encoding') == 'gzip' else r
                        raw = stream.read(limit+1)
                    else:
                        buf = io.BytesIO()
                        # Pace each media stream to 1 MiB/s (two streams <25 Mbps).
                        while True:
                            self.check()
                            chunk = r.read(min(65536, limit+1-buf.tell()))
                            if not chunk: break
                            buf.write(chunk)
                            if buf.tell()>limit: raise ValueError('response too large')
                            self.pause(buf.tell()/1048576 - (time.monotonic()-started))
                        raw = buf.getvalue()
                if len(raw)>limit: raise ValueError('response too large')
                print(f'  RECEIVED: {len(raw)} bytes', flush=True)
                with self.error_lock: self.failures = 0
                return json.loads(raw) if is_json else raw
            except HTTPError as e:
                if e.code in (403,429,503):
                    self.halt(f'HTTP {e.code}; Retry-After={e.headers.get("Retry-After", "not supplied")}; stop all requests')
                    self.check()
                if e.code>=500:
                    self.transient()
                raise
            except (URLError, TimeoutError):
                self.transient(); raise
            finally:
                print(f'  REQUEST END: {time.monotonic()-started:.2f}s', flush=True)
                if is_json:
                    elapsed = time.monotonic()-started
                    self.next_api = time.monotonic() + (5 if elapsed>1 else max(0, 0.5-elapsed))
    def transient(self):
        with self.error_lock:
            self.failures += 1
            if self.failures>=3:
                self.reason='repeated network/server errors'; self.stop.set()
        self.check()
    def api(self, endpoint, **params):
        data = self.get(endpoint + '?' + urlencode({'format':'json', 'formatversion':2, 'maxlag':5, **params}), 8*1024*1024, True)
        if 'error' in data:
            e = data['error']
            if e.get('code') in ('maxlag','ratelimited','readonly'):
                self.halt(str(e)); self.check()
            raise ValueError(str(e))
        return data


def values(entity, prop):
    for c in entity.get('claims', {}).get(prop, []):
        if c.get('rank') == 'deprecated': continue
        v = c.get('mainsnak', {}).get('datavalue', {}).get('value')
        if isinstance(v, str): yield v

def pages(net, **params):
    return net.api(COMMONS, action='query', prop='imageinfo', iiprop='url|mime|size|extmetadata', iiurlwidth=500, **params).get('query', {}).get('pages', [])

def category_pages(net, name):
    return pages(net, generator='categorymembers', gcmtitle='Category:'+name, gcmtype='file', gcmlimit=25)

def wikidata_pages(net, scientific):
    hits = net.api(WD, action='wbsearchentities', search=scientific, language='en', type='item', limit=5).get('search', [])
    ids = [x['id'] for x in hits if re.fullmatch(r'Q\d+', x.get('id',''))]
    if not ids: return []
    entities = net.api(WD, action='wbgetentities', ids='|'.join(ids), props='claims').get('entities', {})
    for entity in entities.values():
        if scientific.casefold() not in {v.casefold() for v in values(entity, 'P225')}: continue
        titles = ['File:'+v for v in list(values(entity,'P18'))[:5]]
        result = pages(net, titles='|'.join(titles), redirects=1) if titles else []
        for name in list(values(entity,'P373'))[:1]:
            if name.casefold()!=scientific.casefold(): result.extend(category_pages(net,name))
        return result
    return []

def candidate(page, download_only=False):
    title = page.get('title','')
    if not title.startswith('File:') or BAD_NAME.search(title): return None
    ii = (page.get('imageinfo') or [{}])[0]
    if ii.get('mime') not in ('image/jpeg','image/png'): return None
    if min(ii.get('width',0),ii.get('height',0)) < 240: return None
    meta = ii.get('extmetadata',{})
    def m(k): return meta.get(k,{}).get('value','')
    raw_license = m('LicenseUrl')
    license_name = plain(m('LicenseShortName'))
    restrictions = plain(m('Restrictions'))
    lic = exact_license(raw_license)

    if not download_only:
        if not lic or restrictions.lower() not in ('','none'):
            return None

    if not lic:
        lic = (license_name or 'unknown', raw_license)
    author = plain(m('Attribution')) or plain(m('Artist'))
    if not author or author.lower() in ('unknown','unknown author','anonymous','not provided'):
        if not download_only:
            return None
        author = ''
    credit = plain(m('Credit'))
    source = ii.get('descriptionurl','')
    url = ii.get('thumburl') or ii.get('url','')
    if urlsplit(source).scheme!='https' or urlsplit(source).hostname!='commons.wikimedia.org': return None
    if urlsplit(url).scheme!='https' or urlsplit(url).hostname!='upload.wikimedia.org': return None
    return {'url':url,'source':source,'license':lic[0],'licenseURL':lic[1],
            'attribution':(f'{author} | {title}' + (f' | {credit}' if credit else '')) if author else '',
            'provider':'Wikimedia Commons',
            'fileTitle':title,
            'licenseName':license_name,
            'licenseURLRaw':raw_license,
            'restrictions':restrictions}

def complete_ids(species, manifest):
    out = artmod.OUT
    return {sid for sid,p in manifest.items() if sid in species and p.get('kind')=='species'
            and p.get('file')=='Silhouettes/'+sid+'.png' and p.get('colorFile')=='ColorPhotos/'+sid+'.jpg'
            and (out/p['file']).is_file() and (out/p['colorFile']).is_file()}

def ready_ids(species, metadata, review, manifest):
    return [sid for sid,p in metadata.items() if sid in species and sid not in manifest
            and artmod.valid_source(p) and exact_license(p.get('licenseURL'))==(p['license'],p['licenseURL'])
            and (review/(sid+'.png')).is_file() and (review/(sid+'.jpg')).is_file()]

def write_review(cache, species, metadata, ids):
    from PIL import Image, ImageDraw
    review=cache/'review'
    ids=sorted(ids,key=lambda x:(species[x]['tier'],species[x]['category'],species[x]['scientific']))
    rows=[]
    for sid in ids:
        p=metadata[sid]; s=species[sid]
        rows.append([sid,s['category'],s['zh'],s['en'],s['scientific'],s['tier'],p['source'],p['licenseURL'],p['attribution']])
    with (cache/'review-list.csv').open('w',encoding='utf-8-sig',newline='') as f:
        w=csv.writer(f); w.writerow(['id','category','Chinese','English','scientific','tier','source','license','attribution']); w.writerows(rows)
    (cache/'approval-proposed.txt').write_text(''.join(f'{sid} {metadata[sid]["licenseURL"]}\n' for sid in ids),encoding='utf-8')
    for old in review.glob('contact-commons-*.jpg'): old.unlink()
    for page in range(0,len(ids),30):
        group=ids[page:page+30]
        sheet=Image.new('RGB',(1000,((len(group)+2)//3)*182),'#F0F1F3'); draw=ImageDraw.Draw(sheet)
        for i,sid in enumerate(group):
            x=i%3*333; y=i//3*182
            with Image.open(review/(sid+'.jpg')) as im:
                photo=im.convert('RGB'); photo.thumbnail((186,135)); sheet.paste(photo,(x+5,y+5))
            with Image.open(review/(sid+'.png')) as im:
                icon=im.convert('RGBA'); icon.thumbnail((120,120)); sheet.paste(icon,(x+200,y+5),icon)
            draw.text((x+5,y+145),sid,fill='#333333'); draw.text((x+5,y+158),species[sid]['scientific'][:48],fill='#333333')
        sheet.save(review/f'contact-commons-{page//30+1:03}.jpg',quality=88)

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--target',type=int,default=500,help='total approved plus newly prepared distinct species')
    p.add_argument('--max-species',type=int,default=1000,help='max missing taxa attempted in this run; 0 means no limit')
    p.add_argument('--cache',type=Path,default=DEFAULT)
    p.add_argument('--contact',default='',help='optional email for Wikimedia request identification')
    p.add_argument('--retry-misses',action='store_true',help='retry previous unsuccessful taxon searches')
    p.add_argument('--workers',type=int,default=8,help='bounded concurrent species jobs (not network connections)')
    p.add_argument('--download-workers',type=int,choices=(1,2),default=2)
    p.add_argument('--process-workers',type=int,choices=(1,2,3,4),default=2)
    a=p.parse_args()
    if not 1<=a.workers<=32: p.error('workers must be 1..32')
    os.environ.setdefault('OMP_NUM_THREADS','2')
    if a.target<1 or a.max_species<0: p.error('invalid target/max-species')
    from PIL import Image
    from rembg import new_session
    species=artmod.catalog(); manifest=json.loads((artmod.OUT/'ART.json').read_text())
    if a.target>len(species): p.error('target exceeds dictionary size')
    existing=complete_ids(species,manifest)
    review=a.cache/'review'; review.mkdir(parents=True,exist_ok=True)
    mf=review/'candidates.json'; metadata=json.loads(mf.read_text()) if mf.exists() else {}
    missedfile=a.cache/'missed.json'; missed=json.loads(missedfile.read_text()) if missedfile.exists() else {}
    if a.retry_misses: missed={}
    ready=set(ready_ids(species,metadata,review,manifest))
    sources={x.get('source') for x in manifest.values()} | {metadata[sid]['source'] for sid in ready}
    targets=sorted((s for s in species.values() if s['id'] not in manifest and s['id'] not in ready and s['id'] not in missed),key=lambda s:(s['tier'],-s.get('localCount',0),-s.get('frequency',1),s['category'],s['scientific']))
    print(f'Existing complete pairs={len(existing)}, cached pending pairs={len(ready)}, target={a.target}, missing to prepare={max(0,a.target-len(existing)-len(ready))}',flush=True)
    net=Network(a.contact,a.download_workers)
    source_lock=threading.Lock()
    local=threading.local()
    attempted=0; blocked=False
    def process(raw):
        if not hasattr(local,'session'): local.session=new_session('u2net')
        return artmod.make_icon(raw,local.session)
    def collect(s):
        sid=s['id']; scientific=s['scientific']; seen=set(); tried=0; transient=False
        try:
            for finder in (category_pages,wikidata_pages):
                if tried>=8: break
                for page in finder(net,scientific):
                    net.check()
                    c=candidate(page)
                    if not c or c['source'] in seen: continue
                    seen.add(c['source'])
                    with source_lock:
                        if c['source'] in sources: continue
                        sources.add(c['source'])
                    keep=False; tried+=1
                    try:
                        raw=net.get(c['url'],12*1024*1024)
                        original,icon=cpu.submit(process,raw).result()
                        original.thumbnail((240,180))
                        # Return encoded images; only main thread writes cache/manifest.
                        jpg=io.BytesIO(); png=io.BytesIO()
                        original.save(jpg,format='JPEG',quality=85)
                        icon.save(png,format='PNG',optimize=True)
                        keep=True
                        return ('ok',sid,{**c,'scientific':scientific,'zh':s['zh']},jpg.getvalue(),png.getvalue())
                    except StopNetwork: raise
                    except (HTTPError,URLError,TimeoutError) as e:
                        transient=True; print(f'  {sid} transient: {e}',flush=True)
                    except Exception as e: print(f'  {sid} image skipped: {e}',flush=True)
                    finally:
                        if not keep:
                            with source_lock: sources.discard(c['source'])
                    if tried>=8: break
            return ('retry' if transient else 'miss',sid)
        except StopNetwork: raise
        except Exception as e:
            print(f'  {sid} query skip: {e}',flush=True)
            return ('retry',sid)
    def finish(result):
        status,sid,*payload=result
        if status=='ok':
            c,jpg,png=payload
            for ext,raw in (('.jpg',jpg),('.png',png)):
                dest=review/(sid+ext); tmp=dest.with_suffix(ext+'.tmp')
                tmp.write_bytes(raw); tmp.replace(dest)
            metadata[sid]=c; artmod.atomic_json(mf,metadata); ready.add(sid)
            print(f'  PREPARED {sid}: total={len(existing)+len(ready)}/{a.target} {c["source"]}',flush=True)
        elif status=='miss':
            missed[sid]='no eligible usable candidate'; artmod.atomic_json(missedfile,missed)
            print(f'  MISS {sid}',flush=True)
    pending={}; targets=iter(targets); exhausted=False
    cpu=ThreadPoolExecutor(max_workers=a.process_workers,thread_name_prefix='rembg')
    jobs=ThreadPoolExecutor(max_workers=a.workers,thread_name_prefix='species')
    print(f'Pipeline: species={a.workers}, API=1, media={a.download_workers}, AI={a.process_workers}',flush=True)
    try:
        while True:
            while (not exhausted and not net.stop.is_set() and len(pending)<a.workers
                   and len(existing)+len(ready)+len(pending)<a.target
                   and (not a.max_species or attempted<a.max_species)):
                s=next(targets,None)
                if s is None: exhausted=True; break
                attempted+=1
                print(f'[{attempted}] L{s["tier"]} {s["zh"]} {s["scientific"]} {s["id"]}',flush=True)
                pending[jobs.submit(collect,s)]=s['id']
            if not pending: break
            done,_=wait(pending,return_when=FIRST_COMPLETED)
            for f in done:
                try: finish(f.result())
                except StopNetwork as e: net.halt(e); blocked=True
                pending.pop(f)
        if net.stop.is_set(): blocked=True; print('STOP:',net.reason,flush=True)
    except KeyboardInterrupt:
        blocked=True; net.halt('interrupted'); print('STOP: interrupted; saving completed jobs',flush=True)
    finally:
        # Drain running tasks before closing the processing pool and writing review.
        net.halt('finished')
        jobs.shutdown(wait=True,cancel_futures=True)
        cpu.shutdown(wait=True)
        for f in pending:
            if f.cancelled(): continue
            try: finish(f.result())
            except StopNetwork: pass
        write_review(a.cache,species,metadata,ready)
        total=len(existing)+len(ready)
        print(f'Existing={len(existing)}, pending visual review={len(ready)}, potential total={total}/{a.target}')
        print('Potential pairs by category:',dict(Counter(species[s]['category'] for s in existing|ready)))
        print('Review:',review,'\nProposed approvals:',a.cache/'approval-proposed.txt')
        print('No application assets changed; review and approve selected rows separately.')
    if blocked or total<a.target: raise SystemExit(2)

if __name__=='__main__': main()
