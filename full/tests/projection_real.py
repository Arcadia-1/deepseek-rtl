"""Compare four full-width Q-A projections using the pinned sparse BOS fixture."""
import os
import re
import subprocess
import numpy as np
from image import ROOT, segments
from physical import program


def measure(source, weights, mode):
    work = ROOT/'build'/('projection-'+mode)
    work.mkdir(exist_ok=True)
    program(work)
    mem = [f'R 92274688 ../{source.name}/prompt.bin', f'R 67108864 ../{source.name}/tensors.bin']
    for name, addr, blob in segments(ROOT/'build'/('projection-'+mode+'.elf')):
        (work/name).write_bytes(blob)
        mem.append(f'R {addr} {name}')
    (work/'axi.txt').write_text('\n'.join(mem+weights)+'\n')
    env = dict(os.environ, DS_PROFILE='1', DS_LIMIT='600000000')
    env.pop('DS_LOGITS',None)
    sim = ROOT/'build/prefill/Vds_soc_burst'
    run = subprocess.run([sim,work], cwd=ROOT.parent, env=env, capture_output=True, text=True)
    (work/'axi.log').write_text(run.stderr)
    (work/'results.log').write_text(run.stdout)
    run.check_returncode()
    words = np.array([int(v) for v in re.findall(r'^TOKEN (\d+)$',run.stdout,re.M)],dtype='<u4')
    values = words.view('<f4').reshape(4,1280)
    if not np.isfinite(values).all() or (words & 65535).any() or len(np.unique(values,axis=0))!=4:
        raise ValueError('expected four distinct finite BF16 output vectors')
    markers = [dict((k,int(v)) for k,v in re.findall(r'(\w+)=(\d+)',line))
               for line in run.stderr.splitlines() if line.startswith('pos=')]
    if [(r['pos'],r['layer']) for r in markers]!=[(0,0),(0,1),(0,2)]:
        raise ValueError('missing projection markers')
    costs = {k:markers[2][k]-markers[1][k]
             for k in ('cycles','reads','writes','beats','bursts','bytes','lite_weights')}
    if min(costs.values())<=0:
        raise ValueError(f'invalid projection counters {costs}')
    print(mode,costs,flush=True)
    return values,costs


def compare(source,weights,bos,address):
    a,serial = measure(source,weights,'serial')
    b,tiled = measure(source,weights,'tiled')
    np.testing.assert_array_equal(a[0].view('<u4'),bos.view('<u4'))
    np.testing.assert_array_equal(a.view('<u4'),b.view('<u4'))
    # Count the aligned 32-byte beats and 512-byte burst regions touched
    # by the actual tensor. This fixture is far from the end of the shard.
    size = 5120*1280
    beats = (address%32+size+31)//32
    expected = dict(beats=beats, bytes=32*beats, bursts=(address%512+size+511)//512,
                    lite_weights=(1280//32)*(5120//32)//8)
    for transfers,observed in [(4,serial),(1,tiled)]:
        for key,count in expected.items():
            if observed[key]!=transfers*count:
                raise ValueError(f'{key} expected {transfers*count}, got {observed[key]}')
    for key in ('cycles','writes'):
        if tiled[key]>=serial[key]:
            raise ValueError(f'full-width Q-A {key} did not improve')
    print('PASS four 5120-to-1280 Q-A projections, BOS plus three rotations, speedup',
          serial['cycles']/tiled['cycles'],flush=True)
