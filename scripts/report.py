"""Create a self-contained, offline inspector for the latest model replay."""
import csv
import json
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]

def read(name):
    return (ROOT/'build'/name).read_text()

m=json.loads(read('metrics.json'))
a=m['bf16_vs_math']
rows=list(csv.DictReader(read('comparison.csv').splitlines()))
data=[[float(r[c]) for c in ('rtl_bf16','reference_bf16','difference')] for r in rows]
assert len(rows)==m['rows']==5120
assert sum(d==0 for _,_,d in data)==a['equal']
assert all(int(r['row'])==i for i,r in enumerate(rows))
assert 'mismatches=0' in read('full.log')
assert read('prove.log').count('SAT proof finished - no model found: SUCCESS!')==3
assert read('post.log').splitlines()[0]==read('smoke.log').splitlines()[0]
cycles=int(re.search(r'cycles=(\d+)',read('full.log')).group(1))
fields=dict(cycles=f'{cycles:,}', matched=f"{a['equal']:,}", rel=f"{100*a['rel_l2']:.4f}%",
            maximum=str(a['max_abs']), data=json.dumps(data,separators=(',',':')),
            ids=' → '.join(str(i) for i in m['ids'][:-1]))
html=(ROOT/'scripts/report.html').read_text()
for k,v in fields.items():
    html=html.replace('@'+k+'@',v)
(ROOT/'build/verification.html').write_text(html)
