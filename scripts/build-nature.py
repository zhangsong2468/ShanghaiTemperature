#!/usr/bin/env python3
"""Build offline biodiversity dictionaries. No fabricated names, no implicit image approval."""
import argparse
import csv
import datetime as dt
import hashlib
import json
import math
import re
import time
import urllib.error
import urllib.parse
import urllib.request
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / 'App/Resources/Nature'
CACHE = Path.home() / 'Library/Caches/ShanghaiTemperature-Nature-v1'
API = 'https://api.inaturalist.org/v1/'
CATEGORIES = {'bird': 'Aves', 'fish': 'Actinopterygii', 'plant': 'Plantae'}
LAT, LNG = 31.27116, 121.55588
# These are circles/rectangular sampling areas, not exact administrative boundaries.
REGIONS = [
    ('site', {'lat': LAT, 'lng': LNG, 'radius': 1.5}, 1, '电厂遗址周边1.5公里记录'),
    ('near', {'lat': LAT, 'lng': LNG, 'radius': 5}, 2, '杨浦滨江周边5公里记录'),
    ('river', {'lat': LAT, 'lng': LNG, 'radius': 15}, 3, '黄浦江城区周边15公里记录'),
    ('city', {'lat': LAT, 'lng': LNG, 'radius': 50}, 4, '上海周边50公里记录'),
    ('east', {'swlat': 27, 'swlng': 116, 'nelat': 35, 'nelng': 123.5}, 6, '华东区域记录'),
    ('yangtze', {'swlat': 25, 'swlng': 99, 'nelat': 35, 'nelng': 123.5}, 7, '长江及周边区域记录'),
    ('china', {'swlat': 18, 'swlng': 73, 'nelat': 54, 'nelng': 135}, 8, '中国及邻近区域记录'),
    ('global', {}, 10, '全球拓展物种'),
]
# Fallback icons are morphology classes, not species illustrations.
CLADES = {'Ardeidae':'heron','Laridae':'gull','Anatidae':'duck','Accipitridae':'raptor','Falconidae':'raptor',
          'Passeriformes':'songbird','Cyprinidae':'cyprinid','Anguilliformes':'eel','Pleuronectiformes':'flatfish',
          'Pinaceae':'conifer','Cupressaceae':'conifer','Poaceae':'grass','Polypodiopsida':'fern',
          'Bryophyta':'moss','Marchantiophyta':'moss','Nymphaeaceae':'aquatic','Nelumbonaceae':'aquatic'}


def atomic_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_suffix(path.suffix + '.tmp')
    temp.write_text(json.dumps(value, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
    temp.replace(path)


def ident(name):
    return re.sub(r'[^a-z0-9]+','_',name.casefold()).strip('_')


def seed_rows():
    with (ROOT/'scripts/nature-seed.tsv').open(encoding='utf-8') as f:
        out = {}
        for row in csv.DictReader(f, delimiter='\t'):
            row['tier'] = int(row['tier'])
            row['months'] = [1.0]*12 if row['peak']=='all' else [3.0 if str(i) in row['peak'].split(',') else 0.55 for i in range(1,13)]
            out[row['scientific'].casefold()] = row
        return out


def preview_rows():
    return [dict(id='seed.'+ident(s['scientific']), zh=s['zh'],en=s['en'], scientific=s['scientific'],
        category=s['category'],tier=s['tier'],region='滨江候选物种（编辑推荐）' if s['tier']<=5 else '自然知识拓展',
        description=s['description'],profile=s['profile'],activity=s['activity'],months=s['months'],frequency=1.0,
        source='editorial-seed', seasonSource='editorial', localCount=0) for s in seed_rows().values()]


class Client:
    def __init__(self, cache, refresh=False):
        self.cache=cache; self.refresh=refresh; self.last=0; self.calls=0
        self.cache.mkdir(parents=True,exist_ok=True)

    def get(self, endpoint, **params):
        url=API+endpoint+'?'+urllib.parse.urlencode(sorted(params.items()))
        file=self.cache/(hashlib.sha256(url.encode()).hexdigest()+'.json')
        if file.exists() and not self.refresh:
            try: return json.loads(file.read_text())
            except (ValueError,OSError): pass
        for attempt in range(5):
            time.sleep(max(0,1.15-(time.monotonic()-self.last)))
            self.last=time.monotonic(); self.calls+=1
            try:
                request=urllib.request.Request(url,headers={'User-Agent':'ShanghaiTemperature-Nature/1.0 (offline field guide builder)','Accept':'application/json'})
                with urllib.request.urlopen(request,timeout=45) as response:
                    data=json.load(response)
                if 'results' not in data: raise ValueError(f'Unexpected API result: {str(data)[:160]}')
                atomic_json(file,data); return data
            except (OSError,ValueError) as error:
                status=getattr(error,'code',None)
                if status is not None and status not in (429,500,502,503,504): raise
                if attempt==4: raise
                try: delay=float(error.headers.get('Retry-After','0'))
                except (AttributeError,TypeError,ValueError): delay=0
                delay=max(delay,3*2**attempt)
                print(f'  retry {attempt+1}: {error}; wait {delay:g}s',flush=True)
                time.sleep(delay)
        raise RuntimeError('unreachable')


def species_counts(client, category, filters, pages=1, locale='en'):
    params=dict(iconic_taxa=CATEGORIES[category],quality_grade='research',license='cc0,cc-by',locale=locale,per_page=500,**filters)
    result={}; complete=False
    for page in range(1,pages+1):
        payload=client.get('observations/species_counts',page=page,**params)
        rows=payload['results']
        for row in rows:
            t=row.get('taxon') or {}
            if t.get('rank')=='species' and t.get('id') and t.get('name') and t.get('is_active',True):
                result[int(t['id'])]=(int(row.get('count',0)),t)
        total=int(payload.get('total_results',len(rows)))
        per=int(payload.get('per_page',500))
        if not rows or page*per>=total:
            complete=True; break
    return result,complete


def han(s): return bool(re.search(r'[\u3400-\u9fff]',s or ''))
def names(en,zh,scientific):
    a=(zh or '').strip(); b=(en or '').strip()
    return a, b if b and b.casefold()!=scientific.casefold() else ''

def valid_names(a,b,scientific):
    return han(a) and bool(re.search('[A-Za-z]',b)) and not han(b) and b.casefold()!=scientific.casefold() and len(a)<=64 and len(b)<=120


def taxon_names(client, ids, locale):
    # Batch by IDs, independent of species-count ranking or ties.
    result={}
    ids=list(ids)
    for i in range(0,len(ids),30):
        group=ids[i:i+30]
        payload=client.get('taxa/'+','.join(str(x) for x in group),locale=locale)
        for t in payload['results']:
            if t.get('id'): result[int(t['id'])]=t
    return result


def lookup_exact(client, name, category=None):
    p=client.get('taxa',q=name,per_page=30,locale='en')
    for t in p['results']:
        if t.get('name','').casefold()==name.casefold() and t.get('is_active',True):
            if category is None or t.get('iconic_taxon_name')==CATEGORIES[category]: return t
    return None


def profile_for(t, category, clades):
    ancestors=set(t.get('ancestor_ids') or [])
    try: ancestors.update(int(x) for x in (t.get('ancestry') or '').split('/') if x)
    except ValueError: pass
    # Earlier entries are more specific (e.g. Ardeidae before Passeriformes).
    for i,profile in clades:
        if i in ancestors: return profile
    return category


def photo_candidate(t):
    p=t.get('default_photo') or {}; license=(p.get('license_code') or '').lower()
    url=p.get('medium_url') or p.get('url') or ''
    if license not in ('cc0','cc-by') or not url.startswith('https://') or not p.get('id'): return None
    if license=='cc-by' and not p.get('attribution'): return None
    return dict(url=url,source=f"https://www.inaturalist.org/photos/{p['id']}",license=license,
                attribution=p.get('attribution') or 'CC0',photoID=p['id'])


def season_weights(month_counts, month_totals, prior):
    # Smooth the observed monthly shares to reduce effort differences. Sparse
    # records do not imply absence. Missing/capped months retain neutral prior.
    pairs=[(n,t) for n,t in zip(month_counts,month_totals) if n is not None and t>0]
    if len(pairs)<8 or sum(n for n,t in pairs)<12: return prior,'editorial' if prior!=[1.0]*12 else 'neutral'
    rate=sum(n for n,t in pairs)/sum(t for n,t in pairs)
    if rate<=0: return prior,'neutral'
    weights=[]
    for n,total in zip(month_counts,month_totals):
        if n is None or total<=0: weights.append(1.0); continue
        # 3 pseudo-observations worth of shrinkage at the annual average.
        expected=rate*total
        weights.append(round(min(5.0,max(0.15,(n+3)/(expected+3))),3))
    return weights,'historical-monthly-shrunk'


def build_category(client, category, seeds, date_filters, target, global_pages, clades):
    chosen={}; photos={}; resolved=set(); local={}; geo={}
    # Pair locales for regional lists. Counts are used only for ranking.
    def add_region(key, filters, tier, label, pages):
        print(f'[{category}] {key}: collect page(s) {pages}',flush=True)
        data,complete=species_counts(client,category,{**date_filters,**filters},pages)
        translated,_=species_counts(client,category,{**date_filters,**filters},pages,locale='zh-CN')
        if key=='city': local.update({i:n for i,(n,t) in data.items()})
        for i,(count,t) in data.items():
            name=t['name']; seed=seeds.get(name.casefold())
            if seed and seed['category']!=category: seed=None
            geo.setdefault(i,(tier,label,count))
            if i in chosen: continue
            # The two lists may differ at tied page boundaries; resolve only
            # known pairs here, and keep the first valid geographic rank.
            if seed: a,b=seed['zh'],seed['en']
            else: a,b=names(t.get('preferred_common_name'),translated.get(i,(0,{}))[1].get('preferred_common_name'),name)
            if not valid_names(a,b,name): continue
            tr,region,n=geo[i]
            # L1-L4 require >=3 observations; sparse city observations L5.
            if tr<=4 and n<3: tr=5; region+='（少量记录）'
            if tr==8 and n<3: tr=9; region+='（少量记录）'
            if seed and seed['tier']<tr:
                tr=seed['tier']; region='滨江候选物种（编辑推荐）' if tr<=5 else region
            pr=seed['months'] if seed else [1.0]*12
            # The name is the current taxon name returned by the source.
            species=dict(id=f'inat.{i}',zh=a,en=b,scientific=name,category=category,tier=tr,region=region,
                description=seed['description'] if seed else f'{["鸟类","辐鳍鱼类","植物"][list(CATEGORIES).index(category)]}；{region}。',
                profile=seed['profile'] if seed else profile_for(t,category,clades),activity=seed['activity'] if seed else 'any',
                months=pr,frequency=round(min(4,1+math.log1p(n)/3),3),source=f'https://www.inaturalist.org/taxa/{i}',
                seasonSource='editorial' if seed else 'neutral',localCount=0)
            chosen[i]=species
            candidate=photo_candidate(t)
            if candidate: photos[species['id']]=candidate
            if seed: resolved.add(name.casefold())
        print(f'[{category}] {key}: returned {len(data)}, bilingual candidates {len(chosen)}, complete={complete}',flush=True)
        return data

    # Search all local ranges before filling from the world list.
    for key,filters,tier,label in REGIONS[:-1]:
        add_region(key,filters,tier,label,1 if tier<=3 else 3)
    # Ensure familiar editorial examples are considered even if the historical
    # observation subset misses them. Unmatched synonyms are not duplicated.
    for name,seed in seeds.items():
        if seed['category']!=category or name in resolved: continue
        t=lookup_exact(client,seed['scientific'],category)
        if not t or t.get('rank')!='species':
            print(f'  seed not matched to active species: {seed["scientific"]}',flush=True); continue
        i=int(t['id']); sid=f'inat.{i}'
        if i in chosen:
            s=chosen[i]; s.update(zh=seed['zh'],en=seed['en'],description=seed['description'],profile=seed['profile'],activity=seed['activity'],months=seed['months'],seasonSource='editorial'); continue
        tier,region,n=geo.get(i,(seed['tier'],'滨江候选物种（编辑推荐）' if seed['tier']<=5 else '自然知识拓展',0))
        if tier<=4 and n and n<3: tier=5; region+='（少量记录）'
        if seed['tier']<tier:
            tier=seed['tier']; region='滨江候选物种（编辑推荐）' if tier<=5 else region
        chosen[i]=dict(id=sid,zh=seed['zh'],en=seed['en'],scientific=t['name'],category=category,tier=tier,region=region,
                       description=seed['description'],profile=seed['profile'],activity=seed['activity'],months=seed['months'],frequency=round(min(4,1+math.log1p(n)/3),3),
                       source=f'https://www.inaturalist.org/taxa/{i}',seasonSource='editorial',localCount=0)
        p=photo_candidate(t)
        if p: photos[sid]=p

    # Supplement mosses/liverworts/ferns from global records if local lists
    # underrepresent them, without manufacturing English names.
    if category=='plant':
        for taxon_name,profile in [('Bryophyta','moss'),('Marchantiophyta','moss'),('Polypodiopsida','fern')]:
            taxon=lookup_exact(client,taxon_name)
            if taxon:
                before=set(chosen)
                add_region(taxon_name,{'taxon_id':taxon['id']},10,'全球拓展物种',1)
                for i in set(chosen)-before: chosen[i]['profile']=profile
    if len(chosen)<target:
        # Request pages only as necessary. Reuse earlier pages from cache.
        # The API may cap pagination; fail clearly instead of filling fake rows.
        for pages in range(1,global_pages+1):
            add_region('global',{},10,'全球拓展物种',pages)
            if len(chosen)>=target: break
    if len(chosen)<target: raise RuntimeError(f'{category}: only {len(chosen)}/{target} bilingual active species. Increase --global-pages or supplement reviewed names; no full output written.')
    # Prefer editorial examples and local ranks; preserve a small representation
    # of nonvascular plants and ferns when local names alone exhaust the quota.
    ordered=sorted(chosen.values(),key=lambda s:(s['tier'],0 if s['scientific'].casefold() in seeds else 1,-s['frequency'],s['scientific']))
    selected=ordered[:target]
    if category=='plant':
        for profile,minimum in [('moss',20),('fern',30)]:
            present=sum(s['profile']==profile for s in selected)
            selected_ids={s['id'] for s in selected}
            additions=[s for s in ordered if s['profile']==profile and s['id'] not in selected_ids][:max(0,minimum-present)]
            for s in additions:
                replace=next((j for j in range(len(selected)-1,-1,-1) if selected[j]['profile'] not in ('moss','fern') and selected[j]['scientific'].casefold() not in seeds),None)
                if replace is not None: selected[replace]=s
    if category=='plant':
        # Report actual diversity; not all categories have rich bilingual data.
        print('  plant profiles:',dict(Counter(s['profile'] for s in selected)),flush=True)
    # 12 monthly samples over five full years. Counts and denominator use the
    # same geographic circle and observation-license/quality filters.
    monthly=[]; totals=[]
    for month in range(1,13):
        data,complete=species_counts(client,category,{**date_filters,'lat':LAT,'lng':LNG,'radius':50,'month':month},pages=3)
        monthly.append((data,complete)); totals.append(sum(n for n,t in data.values()))
        print(f'[{category}] history month {month:02}: {len(data)} species; complete={complete}',flush=True)
    for s in selected:
        i=int(s['id'].split('.')[1]); s['localCount']=local.get(i,0)
        if s['tier']<=5:
            ns=[data[i][0] if i in data else (0 if complete else None) for data,complete in monthly]
            weights,source=season_weights(ns,totals,s['months']); s['months']=weights; s['seasonSource']=source
    # Recent 30-day local snapshot, captured only during data preparation.
    # App decays the modest boost to neutral in 30 days, never fetches it.
    today=dt.datetime.now(dt.timezone(dt.timedelta(hours=8))).date()
    recent,_=species_counts(client,category,{'lat':LAT,'lng':LNG,'radius':50,'d1':str(today-dt.timedelta(days=29)),'d2':str(today)},pages=3)
    stamp=dt.datetime.now(dt.timezone.utc).timestamp()
    for s in selected:
        i=int(s['id'].split('.')[1]); n=recent.get(i,(0,{}))[0]
        s['recentBoost']=round(1+min(0.5,math.log1p(n)/8),3) if s['tier']<=5 else 1.0
        s['recentSnapshotAt']=stamp
    selected.sort(key=lambda s:(s['tier'],s['scientific']))
    return selected,{s['id']:photos[s['id']] for s in selected if s['id'] in photos}


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--preview',action='store_true',help='Use editorial seed only; not release-ready')
    parser.add_argument('--cache',type=Path,default=CACHE)
    parser.add_argument('--global-pages',type=int,default=20,help='Max pages of 500 for global supplementation')
    parser.add_argument('--refresh',action='store_true',help='Ignore cached API results')
    args=parser.parse_args()
    if not 1<=args.global_pages<=100: parser.error('--global-pages must be 1..100')
    seeds=seed_rows(); all_photos={}
    if args.preview and (OUT/'SOURCES.json').exists() and json.loads((OUT/'SOURCES.json').read_text()).get('mode')=='full':
        raise SystemExit('Refusing to overwrite full catalogue with preview data')
    if args.preview:
        rows=preview_rows(); grouped={c:[s for s in rows if s['category']==c] for c in CATEGORIES}
        years=None
    else:
        client=Client(args.cache/'responses',args.refresh)
        year=dt.date.today().year; years=[year-5,year-1]
        dates={'d1':f'{years[0]}-01-01','d2':f'{years[1]}-12-31'}
        clades=[]
        for name,profile in CLADES.items():
            t=lookup_exact(client,name)
            if t: clades.append((int(t['id']),profile))
        grouped={}
        for c in CATEGORIES:
            grouped[c],photos=build_category(client,c,seeds,dates,1000,args.global_pages,clades)
            all_photos.update(photos)
        print(f'Network API calls this run: {client.calls}',flush=True)
    # Reject duplicate scientific names before any resource writes.
    taxanames=[s['scientific'].casefold() for rows in grouped.values() for s in rows]
    if len(set(taxanames))!=len(taxanames): raise RuntimeError('Duplicate scientific names; review source synonym matches')
    # Preserve approved images only when the matching taxon ID still exists.
    ids={s['id'] for rows in grouped.values() for s in rows}
    artfile=OUT/'ART.json'; art=json.loads(artfile.read_text()) if artfile.exists() else {}
    art={i:v for i,v in art.items() if i in ids}
    for c,rows in grouped.items(): atomic_json(OUT/(c+'.json'),rows)
    atomic_json(artfile,art)
    atomic_json(OUT/'SOURCES.json',dict(mode='preview' if args.preview else 'full',historyYears=years,
        generatedAt=dt.datetime.now(dt.timezone.utc).isoformat(),source='iNaturalist public API; taxon names and aggregated research-grade CC0/CC BY observation counts; see per-taxon URL',
        sourceURL='https://www.inaturalist.org/pages/developers',sourceLicense='Observation query limited to CC0 and CC BY; images separately licensed',
        regionMethod='Circles around park and broad rectangles; not site inventories or exact administrative ranges',
        seasonMethod='12 monthly historical count shares, shrinkage, interpolation; editorial or neutral fallback for sparse records',
        recentMethod='Local 50km last-30-day observation snapshot; boost <=1.5, decays to neutral within 30 days; not live sightings',
        seedMethod='Editorial candidate names and short original descriptions; local presence not asserted unless observation range recorded',
        count={c:len(rows) for c,rows in grouped.items()}))
    atomic_json(args.cache/'photo-candidates.json',all_photos)
    print('Dictionary:',{c:len(rows) for c,rows in grouped.items()})
    print('Eligible candidate photos (not approved):',len(all_photos))
    print('Photo manifest:',args.cache/'photo-candidates.json')
    print('Mode:', 'PREVIEW - NOT FOR RELEASE' if args.preview else 'FULL - validate before release')

if __name__=='__main__': main()
