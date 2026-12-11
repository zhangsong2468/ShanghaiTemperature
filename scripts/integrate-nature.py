#!/usr/bin/env python3
"""Apply checked, minimal integration edits to the v1.0.6 working tree."""
import argparse
import re
from pathlib import Path

ROOT=Path(__file__).resolve().parents[1]
OLD='1.0.6'; NEW='1.0.8'

def exactly(text,old,new,path):
    n=text.count(old)
    if n!=1: raise SystemExit(f'ERROR: {path}: expected exactly one anchor, found {n}: {old[:120]}')
    return text.replace(old,new,1)

def main():
    p=argparse.ArgumentParser(); p.add_argument('--check',action='store_true'); args=p.parse_args()
    edits={}
    def load(name): return (ROOT/name).read_text()
    def put(name,s): edits[ROOT/name]=s
    name='App/ContentView.swift'; s=load(name)
    s=exactly(s,'    @State private var dailySky: CommuteRainRecord?\n','    @State private var dailySky: CommuteRainRecord?\n    @StateObject private var natureRotation = NatureRotation()\n',name)
    # Unique anchor from v1.0.4/v1.0.6 after sunlight's closing brace.
    anchor='                    HStack(alignment: .center, spacing: 6) {\n                        if let dailySky {'
    s=exactly(s,anchor,'                    NatureSpeciesLine(rotation: natureRotation, date: context.date)\n'+anchor,name)
    put(name,s)
    name='scripts/generate_project.py'; s=load(name)
    s=exactly(s,"'App/ContentView.swift',","'App/ContentView.swift', 'App/NatureSpeciesLine.swift',",name)
    anchor='framework_refs = []'
    s=exactly(s,anchor,"nature_ref = obj('nature-resources', 'PBXFileReference', lastKnownFileType='folder',\n                 path='App/Resources/Nature', sourceTree='<group>')\nextra.append(nature_ref)\n"+anchor,name)
    anchor="    obj(prefix+':resources','PBXResourcesBuildPhase'"
    s=exactly(s,anchor,"    if not extension:\n        resources.append(obj('app-nature-build','PBXBuildFile',fileRef=nature_ref))\n"+anchor,name)
    if OLD not in s: raise SystemExit(f'ERROR: {name} has no version {OLD}; verify base tag')
    s=s.replace(OLD,NEW); put(name,s)
    for name in ['scripts/publish-github.sh','scripts/validate_project.py']:
        s=load(name)
        if OLD not in s: raise SystemExit(f'ERROR: {name} has no version {OLD}; verify base tag')
        s=s.replace(OLD,NEW)
        if name.endswith('validate_project.py'):
            s += "\n# Nature v1: App only; prevent accidental preview publication.\nimport sys\nassert 'App/NatureSpeciesLine.swift' in source_paths(targets['ShanghaiTemperature'])\nassert 'App/NatureSpeciesLine.swift' not in source_paths(targets['ShanghaiTemperatureWidgets'])\ndef nature_resource_paths(target):\n    phase = next(objects[i] for i in target['buildPhases'] if objects[i]['isa'] == 'PBXResourcesBuildPhase')\n    return {objects[objects[i]['fileRef']].get('path') for i in phase['files']}\nassert 'App/Resources/Nature' in nature_resource_paths(targets['ShanghaiTemperature'])\nassert 'App/Resources/Nature' not in nature_resource_paths(targets['ShanghaiTemperatureWidgets'])\nsubprocess.check_call([sys.executable, str(root/'scripts/validate-nature.py')])\n"
        put(name,s)
    for path,s in edits.items():
        if not args.check: path.write_text(s)
        print(('CHECK ' if args.check else 'PATCH ')+str(path.relative_to(ROOT)))
    print('PASS: integration anchors and version checks' if args.check else 'PASS: v1.0.8 integration; regenerate Xcode project next')
if __name__=='__main__': main()
