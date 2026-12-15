"""Bundle the reviewed application resources, never external web pages at runtime."""
from pathlib import Path
import hashlib, json, re, os, subprocess, time, concurrent.futures
here=Path(__file__).resolve().parent
out=here/'ios/Site'
manifest=json.loads((here/'assets.json').read_text('utf8'))
assert manifest['source']=='e482bed65e122eca2c1f2f9c7d2f7b606fcc23a0'
def sha(b):return hashlib.sha256(b).hexdigest()
def load(item):
    name,h=item
    assert re.fullmatch('[A-Za-z0-9_./-]+',name) and '..' not in name and not name.startswith('/')
    path=out/name
    path.parent.mkdir(parents=True,exist_ok=True)
    for d in [out,here.parent/'community/public',here.parent.parent/'site']:
        p=d/name
        if p.is_file() and sha(p.read_bytes())==h:
            blob=p.read_bytes()
            break
    else:
        url='https://www.helious.xyz/pro3/'+name
        for attempt in range(3):
            try:
                blob=subprocess.check_output(['curl','--proto','=https','-fSs','--connect-timeout','12','--max-time','55','--max-filesize','16777216','-A','HeliousStudioBuild/1','--',url])
                if sha(blob)!=h:raise ValueError('Wrong checksum')
                break
            except Exception:
                if attempt==2:raise
                time.sleep(2)
    if name=='index.html':
        text=blob.decode('utf8')
        for src in ('./previous.js','./support-site.mjs'):
            text=re.sub(r'<script [^>]*src="'+re.escape(src)+r'"></script>', '',text)
        assert 'support-site.mjs' not in text and 'previous.js' not in text
        text=re.sub(r'<div id="flowChoice".+?</div>','',text,flags=re.S)
        blob=text.encode('utf-8')
    path.write_bytes(blob)
    return len(blob)
with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
    sizes=list(pool.map(load,manifest['checks'].items()))
assert {p.relative_to(out).as_posix()for p in out.rglob('*') if p.is_file()}==set(manifest['checks'])
pins=json.loads((here/'mobile-assets.json').read_text())
assert pins.keys()==manifest['checks'].keys() and all(sha((out/n).read_bytes())==h for n,h in pins.items())
print("Packaged",len(sizes),"files",sum(sizes),"bytes",manifest['source'])
