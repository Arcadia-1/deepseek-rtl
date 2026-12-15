"""Matched BOS comparisons for the shared vector controller on one RTL build."""
import argparse
import csv
import os
from pathlib import Path
import re
import subprocess
import sys

ROOT=Path(__file__).resolve().parents[1]
WORK=ROOT/'build/layer0'

def run(mode,profile):
    env=dict(os.environ,DS_BURST='1',DS_MIX_MODE=mode,DS_PROFILE=str(int(profile)),
             DS_IM_CONTROL='0',DS_CACHE_MODE='')
    env.pop('DS_LOGITS',None)
    env.pop('DS_TRACE_LAYOUT',None)
    tag=mode+('-profile' if profile else '')
    WORK.mkdir(exist_ok=True)
    result=WORK/f'{tag}-state.u32'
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
        if row.startswith(('AXI cycles=', 'Burst latency=', 'LITE ')):
            counts.update((k,int(v)) for k,v in re.findall(r'(\w+)=(\d+)',row))
    data=result.read_bytes()
    if len(data)!=4*(4+6*5120) or any(counts[k]<=0 for k in ('cycles','reads','writes','beats','bursts')):
        raise ValueError('missing counters or wrong snapshot size')
    return data,counts

def match(reference,candidate):
    a,first=reference
    b,second=candidate
    if a!=b:
        i=next(i for i,(x,y) in enumerate(zip(a,b)) if x!=y)//4
        raise ValueError(f'first divergent FP32 word {i} in pre, x, y, residual')
    for key in ('beats','bursts'):
        if first[key]!=second[key]:raise ValueError(f'unexpected change in {key}')

def compare_vectors(profile,control):
    # The older dot-only image scales RMS in software. Keep that fixed
    # when isolating attention. Normalize both attention arms for RMS.
    target='stack-cpu-rms' if control=='stack-dot' else 'stack'
    baseline=run(control,profile)
    candidate=run(target,profile)
    match(baseline,candidate)
    a,b=baseline[1],candidate[1]
    for key in ('cycles','reads','writes','rd_stack','wr_stack','rd_work','wr_work','rd_weight','beats','bursts'):
        print(key,control,a[key],target,b[key])
    if any(row[k] for row in (a,b) for k in ('rd_stack','wr_stack')):
        raise ValueError('unexpected external stack traffic with private stack')
    rms=control=='stack-cpu-rms'
    if rms:
        # Each group of four gains replaces four scalar loads with one
        # aligned read or two split reads. Other weight clients are unchanged.
        if not 6016 <= a['rd_weight']-b['rd_weight'] <= 9024 or b['writes']!=a['writes']:
            raise ValueError('unexpected RMS weight or write traffic')
        if profile:
            for mode in (control,target):
                with (WORK/f'{mode}-profile-phases.csv').open() as f:
                    row=next(r for r in csv.DictReader(f) if r['phase']=='norm')
                print(mode,'norm',row)
                if int(row['wr_work'])!=12032:
                    raise ValueError('RMS scale must write each column exactly once')
    if not profile:
        print('Block-0 cycle goal met',b['cycles']<=30000000)
        print('Block-0 write goal met',b['writes']<=313641)
        metric='reads' if rms else 'writes'
        if b['cycles']>=a['cycles'] or b[metric]>=a[metric]:
            raise ValueError(f'vector offload failed to reduce cycles and {metric}')
    print('PASS equal BOS state and matrix traffic with private stack, profile',profile)

def compare_stack(profile):
    external=run('values',profile)
    private=run('stack',profile)
    match(external,private)
    a,b=external[1],private[1]
    for key in ('cycles','reads','writes','rd_stack','wr_stack','rd_work','wr_work','beats','bursts'):
        print(key,'external',a[key],'private',b[key])
    if a['writes']-a['wr_stack']!=b['writes']-b['wr_stack']:
        raise ValueError('stack placement changed writes outside the stack')
    if not profile:
        print('Block-0 cycle goal met',b['cycles']<=30000000)
        print('Block-0 write goal met',b['writes']<=313641)
        if b['wr_stack']>=a['wr_stack'] or b['cycles']>=a['cycles']:
            raise ValueError('private stack failed to reduce both stack writes and cycles')
    print('PASS identical tiled firmware, BOS state and matrix traffic, profile',profile)

def integrated(profile):
    # All three run the same one-position prompt on the same Prefill=1 top.
    serial=run('serial',profile)
    control=run('control',profile)
    match(serial,control)
    dot=run('dot',profile)
    match(control,dot)
    for key in ('cycles','reads','writes','beats','bursts'):
        print(key,'serial DMA',serial[1][key],'tiled CPU dot',control[1][key],
              'tiled hardware dot',dot[1][key])
    if not profile:
        counts=dot[1]
        print('Block-0 cycle goal met',counts['cycles']<=30000000)
        print('Block-0 write goal met',counts['writes']<=313641)
        if any(counts[k]>=control[1][k] for k in ('cycles','writes')):
            raise ValueError('dot did not reduce both cycles and writes on tiled firmware')
    print('PASS identical 30724 FP32 words and weight counts across three BOS images, profile',profile)

if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--profile',action='store_true')
    mode=parser.add_mutually_exclusive_group()
    mode.add_argument('--integrated',action='store_true')
    mode.add_argument('--stack',action='store_true')
    mode.add_argument('--values',action='store_true')
    mode.add_argument('--normalize',action='store_true')
    mode.add_argument('--rms',action='store_true')
    args=parser.parse_args()
    profile=args.profile
    if args.values or args.normalize or args.rms:
        compare_vectors(profile,'stack-cpu-rms' if args.rms else 'stack-raw' if args.normalize else 'stack-dot')
        sys.exit(0)
    if args.stack:
        compare_stack(profile)
        sys.exit(0)
    if args.integrated:
        integrated(profile)
        sys.exit(0)
    a,cpu=run('cpu',profile)
    b,dma=run('dma',profile)
    match((a,cpu),(b,dma))
    for key in ('cycles','reads','writes'):
        print(key,'CPU',cpu[key],'DMA',dma[key],'reduction',1-dma[key]/cpu[key])
    print('Block-0 goals met',dma['cycles']<=30000000 and dma['writes']<=313641)
    if not profile and any(dma[k]>=cpu[k] for k in ('cycles','writes')):
        raise ValueError('residual offload did not improve both cycles and writes')
    print('PASS identical full-width BOS block 0 state and burst counts, profile',profile)
