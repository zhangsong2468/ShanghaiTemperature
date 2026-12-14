#!/usr/bin/env python3
"""Collect Commons photos first, then build matching icons offline."""
import argparse
import importlib.util
import inspect
import io
import json
import os
import re
import threading
from concurrent.futures import ThreadPoolExecutor, wait, FIRST_COMPLETED
from pathlib import Path

spec = importlib.util.spec_from_file_location('commons', Path(__file__).with_name('nature-commons.py'))
cm = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cm)
art = cm.artmod


def load(path):
    return json.loads(path.read_text()) if path.exists() else {}


def save(path, raw):
    tmp = path.with_suffix(path.suffix + '.part')
    tmp.write_bytes(raw)
    tmp.replace(path)



def raw_candidate(page):
    from urllib.parse import urlsplit, quote

    title = page.get('title', '')
    ii = (page.get('imageinfo') or [{}])[0]
    meta = ii.get('extmetadata') or {}

    def m(key):
        return meta.get(key, {}).get('value', '')

    def normalize(url):
        url = str(url or '').strip()
        if url.startswith('//'):
            url = 'https:' + url
        if url.startswith('http://'):
            url = 'https://' + url[7:]
        return url

    url = ''
    for key in ('thumburl', 'url'):
        value = normalize(ii.get(key))
        parts = urlsplit(value)
        if (
            parts.scheme == 'https'
            and parts.hostname == 'upload.wikimedia.org'
        ):
            url = value
            break

    if not url:
        print(
            f'  NO IMAGE URL: {title}',
            f'thumb={ii.get("thumburl")}',
            f'original={ii.get("url")}',
            flush=True
        )
        return None

    source = normalize(ii.get('descriptionurl'))

    if urlsplit(source).hostname != 'commons.wikimedia.org':
        source = (
            'https://commons.wikimedia.org/wiki/'
            + quote(title.replace(' ', '_'))
        )

    raw_license = m('LicenseUrl')
    lic = cm.exact_license(raw_license)
    author = cm.plain(m('Attribution')) or cm.plain(m('Artist'))
    credit = cm.plain(m('Credit'))

    return {
        'url': url,
        'source': source,
        'originalURL': ii.get('url', ''),
        'license': lic[0] if lic else 'unknown',
        'licenseURL': lic[1] if lic else raw_license,
        'licenseURLRaw': raw_license,
        'licenseName': m('LicenseShortName'),
        'restrictions': cm.plain(m('Restrictions')),
        'attribution': author,
        'credit': credit,
        'provider': 'Wikimedia Commons',
        'fileTitle': title,
        'mime': ii.get('mime', ''),
        'width': ii.get('width', 0),
        'height': ii.get('height', 0),
        'originalMetadata': meta
    }


def cached(rawdir, sid, for_processing=False):
    folder = rawdir / sid
    result = []

    for path in sorted(folder.glob('*.json')):
        item = load(path)
        name = item.get('rawFile', '')

        if not re.fullmatch(r'\d+\.[a-zA-Z0-9]+', name):
            continue

        if not (folder / name).is_file():
            continue

        if for_processing:
            if not art.valid_source(item):
                continue

            if cm.exact_license(item.get('licenseURL')) != (
                item.get('license'), item.get('licenseURL')
            ):
                continue

            if str(item.get('restrictions', '')).lower() not in ('', 'none'):
                continue

        result.append(item)

    return result


def run_jobs(items, workers, work, finish, halt=lambda: None):
    """Bound queued work; persist results on main thread, including on interruption."""
    pool = ThreadPoolExecutor(max_workers=workers)
    pending = set()
    items = iter(items)
    stopped = False
    try:
        while True:
            while len(pending) < workers and not stopped:
                item = next(items, None)
                if item is None:
                    break
                pending.add(pool.submit(work, item))
            if not pending:
                break
            done, _ = wait(pending, return_when=FIRST_COMPLETED)
            for f in done:
                pending.remove(f)
                try:
                    finish(f.result())
                except cm.StopNetwork as e:
                    print('STOP:', e, flush=True)
                    stopped = True
                    halt()
    except KeyboardInterrupt:
        stopped = True
        halt()
        print('STOP: interrupted; saving completed work', flush=True)
    finally:
        pool.shutdown(wait=True, cancel_futures=True)
        for f in pending:
            if not f.cancelled():
                try:
                    finish(f.result())
                except cm.StopNetwork:
                    stopped = True
    return stopped


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('stage', choices=('download', 'process'))
    parser.add_argument('--cache', type=Path, default=cm.DEFAULT)
    parser.add_argument('--max-species', type=int, default=0, help='0 = all eligible missing taxa')
    parser.add_argument('--candidates', type=int, default=2, choices=range(1,9))
    parser.add_argument('--workers', type=int, default=8, choices=range(1,33))
    parser.add_argument('--process-workers', type=int, default=4, choices=range(1,17))
    parser.add_argument('--retry-misses', action='store_true')
    parser.add_argument('--contact', default='')
    parser.add_argument(
        '--interval', type=float, default=0.5,
        help='Extra network request interval in seconds (default: 0.5)'
    )
    a = parser.parse_args()
    if not 0 <= a.interval < float('inf'):
        parser.error('--interval must be finite and non-negative')

    if a.max_species < 0: parser.error('negative max-species')
    os.environ.setdefault('OMP_NUM_THREADS', '1')
    from PIL import Image
    species = art.catalog()
    manifest = load(art.OUT/'ART.json')
    review = a.cache/'review'; review.mkdir(parents=True, exist_ok=True)
    rawdir = a.cache/'raw'; rawdir.mkdir(exist_ok=True)
    mf = review/'candidates.json'; metadata = load(mf)
    existing = cm.complete_ids(species, manifest)
    ready = {
        sid for sid in metadata
        if sid in species
        and sid not in manifest
        and (review / (sid + '.png')).is_file()
        and (review / (sid + '.jpg')).is_file()
    }
    missing = sorted((s for s in species.values() if s['id'] not in manifest and s['id'] not in ready),
                     key=lambda s:(s['tier'], -s.get('localCount',0), -s.get('frequency',1), s['category'],s['scientific']))
    print(f'Imported={len(existing)}, prepared={len(ready)}, missing={len(missing)}', flush=True)
    if a.stage == 'download':
        statefile = a.cache/'download-state.json'; state = load(statefile)
        # Legacy serial script is supported, but only the parallel Network is thread safe.
        parallel = 'downloads' in inspect.signature(cm.Network).parameters
        net = cm.Network(a.contact, 2) if parallel else cm.Network(a.contact)
        net.interval = a.interval
        print(f'Network extra interval: {a.interval:.3f}s', flush=True)
        workers = a.workers if parallel else 1
        lock = threading.Lock(); stopped_event = threading.Event()
        def halt():
            stopped_event.set()
            if parallel: net.halt('staged collection stopped')
        sources = {p.get('source') for p in manifest.values()} | {metadata[s]['source'] for s in ready}
        for s in missing:
            sources.update(p['source'] for p in cached(rawdir,s['id']))
        targets = [s for s in missing if len(cached(rawdir,s['id'])) < a.candidates and
                   (a.retry_misses or state.get(s['id'],{}).get('limit',0) < a.candidates)]
        if a.max_species: targets = targets[:a.max_species]
        print(f'DOWNLOAD ONLY: {len(targets)} taxa, jobs={workers}, up to {a.candidates} photos/taxon',flush=True)
        def collect(s):
            sid=s['id']; folder=rawdir/sid
            count=len(cached(rawdir,sid)); seen=set(); tried=0; transient=False
            print(f'  SEARCH L{s["tier"]} {s["zh"]} {sid}',flush=True)
            try:
                for finder in (cm.category_pages,cm.wikidata_pages):
                    if stopped_event.is_set(): raise cm.StopNetwork('stopped')
                    if count>=a.candidates or tried>=8: break
                    pages=list(finder(net,s['scientific']))
                    print(f'  FOUND {sid}: {len(pages)} files via {finder.__name__}',flush=True)
                    for page in pages:
                        if stopped_event.is_set(): raise cm.StopNetwork('stopped')
                        c=raw_candidate(page)
                        if not c or c['source'] in seen: continue
                        seen.add(c['source'])
                        with lock:
                            if c['source'] in sources: continue
                            sources.add(c['source'])
                        keep=False; tried+=1
                        try:
                            raw=net.get(c['url'],12*1024*1024)

                            if not raw:
                                raise ValueError('empty response')

                            if raw.startswith(b'\xff\xd8\xff'):
                                ext='jpg'
                            elif raw.startswith(b'\x89PNG\r\n\x1a\n'):
                                ext='png'
                            elif raw.startswith((b'GIF87a', b'GIF89a')):
                                ext='gif'
                            elif raw[:4]==b'RIFF' and raw[8:12]==b'WEBP':
                                ext='webp'
                            else:
                                ext='bin'

                            index=1
                            while (folder/f'{index:02}.json').exists(): index+=1
                            name=f'{index:02}.{ext}'
                            folder.mkdir(parents=True, exist_ok=True)
                            folder.mkdir(parents=True, exist_ok=True)
                            save(folder/name,raw)
                            art.atomic_json(folder/f'{index:02}.json',{**c,'rawFile':name,'scientific':s['scientific'],'zh':s['zh']})
                            count+=1; keep=True
                            print(f'  DOWNLOADED {sid} {count}/{a.candidates}',flush=True)
                        except cm.StopNetwork: raise
                        except (cm.HTTPError,cm.URLError,TimeoutError) as e:
                            transient=True; print(f'  RETRY {sid}: {e}',flush=True)
                        except Exception as e:
                            print(f'  SKIP {sid}: {e}',flush=True)
                        finally:
                            if not keep:
                                with lock: sources.discard(c['source'])
                        if count>=a.candidates or tried>=8: break
                return sid,count,not transient
            except cm.StopNetwork: raise
            except Exception as e:
                print(f'  RETRY {sid}: {e}',flush=True)
                return sid,count,False
        done=0
        def finish(result):
            nonlocal done
            sid,count,final=result; done+=1
            if final:
                state[sid]={'limit':a.candidates,'downloaded':count}; art.atomic_json(statefile,state)
            print(f'[{done}/{len(targets)}] {sid}: cached={count}',flush=True)
        stopped=run_jobs(targets,workers,collect,finish,halt)
        counts=[len(cached(rawdir,s['id'])) for s in missing]
        print(f'Downloaded taxa={sum(x>0 for x in counts)}, photos={sum(counts)}; raw={rawdir}',flush=True)
    else:
        # The model was already used by nature-art.py; do not silently download it here.
        from rembg.sessions.u2net import U2netSession
        if hasattr(U2netSession, 'resolve_existing'):
            found = U2netSession.resolve_existing('u2net.onnx')
            model = Path(found) if found else None
        else:
            model = Path(U2netSession.u2net_home()) / 'u2net.onnx'
        if model is None or not model.is_file():
            raise SystemExit('Missing local U2Net model')
        print(f'Using local model: {model}', flush=True)
        from rembg import new_session
        local=threading.local()
        failsfile=a.cache/'process-failed.json'; fails=load(failsfile)

        targets=[]
        skipped_failed=0
        skipped_empty=0

        for s in missing:
            sid = s['id']
            photos = cached(rawdir, sid)

            if not photos:
                skipped_empty += 1
                continue

            # 历史最终FAILED的物种默认直接跳过
            if sid in fails and not a.retry_misses:
                skipped_failed += 1
                continue

            targets.append((s, photos))

        print(f'SKIPPED previous FAILED: {skipped_failed}', flush=True)
        print(f'SKIPPED empty directories: {skipped_empty}', flush=True)
        print(f'NEW processing targets: {len(targets)}', flush=True)

        if a.max_species: targets=targets[:a.max_species]
        print(f'PROCESS ONLY: {len(targets)} taxa, AI workers={a.process_workers}',flush=True)


        def process(item):
            s, photos = item
            sid = s['id']

            if not hasattr(local, 'sessions'):
                local.sessions = {}

            models = (
                'u2net',
                'isnet-general-use',
                'birefnet-general'
            )

            if not photos:
                return sid, None, [], None

            # 模型优先：同一个模型依次尝试所有候选图片
            photos = sorted(photos, key=lambda p: p['rawFile'])

            attempts = [
                (p, model)
                for model in models
                for p in photos
            ]

            for index, (p, model) in enumerate(attempts, 1):
                try:
                    print(
                        f'  TRY {sid} {p["rawFile"]} '
                        f'model={model} '
                        f'[{index}/{len(attempts)}]',
                        flush=True
                    )

                    raw = (
                        rawdir / sid / p['rawFile']
                    ).read_bytes()

                    if model not in local.sessions:
                        print(
                            f'  LOAD MODEL: {model}',
                            flush=True
                        )
                        local.sessions[model] = new_session(model)

                    original, icon = art.make_icon(
                        raw, local.sessions[model]
                    )

                    original.thumbnail((240, 180))

                    jpg = io.BytesIO()
                    png = io.BytesIO()

                    original.save(
                        jpg, format='JPEG', quality=85
                    )

                    icon.save(
                        png, format='PNG', optimize=True
                    )

                    print(
                        f'  SUCCESS {sid} '
                        f'{p["rawFile"]} model={model}',
                        flush=True
                    )

                    return (
                        sid, p,
                        jpg.getvalue(),
                        png.getvalue()
                    )

                except Exception as e:
                    print(
                        f'  MODEL FAILED {sid} '
                        f'{p["rawFile"]} '
                        f'model={model}: {e}',
                        flush=True
                    )

            return sid, None, [p['rawFile'] for p in photos], None

        done=0
        def finish(result):
            nonlocal done
            sid,p,jpg,png=result; done+=1
            if p:
                save(review/(sid+'.jpg'),jpg); save(review/(sid+'.png'),png)
                metadata[sid]={k:v for k,v in p.items() if k!='rawFile'}
                art.atomic_json(mf,metadata); ready.add(sid)
                fails.pop(sid,None)
            else: fails[sid]=jpg
            art.atomic_json(failsfile,fails)
            print(f'[{done}/{len(targets)}] {sid}: {"PREPARED" if p else "FAILED"}; total={len(existing)+len(ready)}',flush=True)
        try: stopped=run_jobs(targets,a.process_workers,process,finish)
        finally:
            publishable = [
                sid for sid in cm.ready_ids(
                    species, metadata, review, manifest
                )
                if str(metadata[sid].get(
                    'restrictions', ''
                )).lower() in ('', 'none')
            ]
            cm.write_review(
                a.cache, species, metadata, publishable
            )
            print(
                f'Local prepared={len(ready)}, '
                f'publish candidates={len(publishable)}',
                flush=True
            )
        print(f'Imported={len(existing)}, prepared={len(ready)}, potential total={len(existing)+len(ready)}',flush=True)
        print('Review:',review,'\nApprovals:',a.cache/'approval-proposed.txt')
    if stopped: raise SystemExit(2)


if __name__=='__main__': main()
