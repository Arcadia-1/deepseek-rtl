"""Matched BOS block-0 runs with just the residual transform changed."""
import argparse
import os
from pathlib import Path
import re
import subprocess
import sys

ROOT=Path(__file__).resolve().parents[1]
WORK=ROOT/'build/layer0'

def run(mode,profile):
    env=dict(os.environ,DS_BURST='1',DS_MIX_MODE=mode,DS_PROFILE=str(int(profile)),
             DS_IM_CONTROL='0',DS_WORD_CONTROL='0')
    env.pop('DS_LOGITS',None)
    tag=mode+('-profile' if profile else '')
    WORK.mkdir(exist_ok=True)
    result=WORK/f'{mode}-state.u32'
    result.unlink(missing_ok=True)
    p=subprocess.run([sys.executable,'tests/layer0.py'],cwd=ROOT,env=env,
                     stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True)
    (WORK/f'{tag}-residual.log').write_text(p.stdout)
    print(p.stdout,flush=True)
    p.check_returncode()
    if profile:
        (WORK/f'{tag}-phases.csv').write_bytes((WORK/'phases.csv').read_bytes())
    counts={}
    for row in p.stdout.splitlines():
        if row.startswith(('AXI cycles=', 'Burst latency=')):
            counts.update((k,int(v)) for k,v in re.findall(r'(\w+)=(\d+)',row))
    data=result.read_bytes()
    if len(data)!=4*(4+6*5120) or any(counts[k]<=0 for k in ('cycles','reads','writes','beats','bursts')):
        raise ValueError('missing counters or wrong snapshot size')
    return data,counts

if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--profile',action='store_true')
    profile=parser.parse_args().profile
    a,cpu=run('cpu',profile)
    b,dma=run('dma',profile)
    if a!=b:
        i=next(i for i,(x,y) in enumerate(zip(a,b)) if x!=y)//4
        raise ValueError(f'first divergent FP32 word {i} in pre, x, y, residual')
    for key in ('beats','bursts'):
        if dma[key]!=cpu[key]:raise ValueError(f'unexpected change in {key}')
    for key in ('cycles','reads','writes'):
        print(key,'CPU',cpu[key],'DMA',dma[key],'reduction',1-dma[key]/cpu[key])
    print('Block-0 goals met',dma['cycles']<=30000000 and dma['writes']<=313641)
    if not profile and any(dma[k]>=cpu[k] for k in ('cycles','writes')):
        raise ValueError('residual offload did not improve both cycles and writes')
    print('PASS identical full-width BOS block 0 state and burst counts, profile',profile)
