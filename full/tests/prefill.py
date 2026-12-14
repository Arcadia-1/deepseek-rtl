"""Differential test of two RV32 images on the same burst SoC, using only pins."""
import json
import os
import re
import subprocess

import numpy as np
from fixture import Fixture
from image import ROOT, emit_image
from physical import RAM_END, records
from reference import expected

BINARY = ROOT/'build/prefill/Vds_soc_burst'
OUT = ROOT/'build/prefill-cases'


def run(ids, tiled):
    tag = 'tile' if tiled else 'serial'
    work = OUT/('-'.join(map(str, ids)) + '-' + tag)
    work.mkdir(parents=True, exist_ok=True)
    weights = Fixture(work)
    emit_image(work, weights, ids, list(range(64)), 2, small=True, prefill=tiled)
    weights.data.extend(bytes(-len(weights.data) % 8))
    weights.mapping[1].write_bytes(weights.data)
    (work/'spec.json').write_text(json.dumps(weights.spec))
    lines = (work/'memory.txt').read_text().splitlines()
    if lines[-1] != f'W 1 {weights.mapping[1]}':
        raise ValueError('expected one fixture shard')
    lines[-1] = f'W {RAM_END} {weights.mapping[1]}'
    (work/'axi.txt').write_text('\n'.join(lines)+'\n')
    (work/'map.cfg').write_bytes(records([(1, RAM_END, len(weights.data))]))
    for name in ('logits.f32', 'prefix.bin'):
        (work/name).unlink(missing_ok=True)
    env = dict(os.environ, DS_LOGITS='64', DS_PROFILE='1',
               DS_LIMIT=os.getenv('DS_LIMIT', '5000000000'))
    result = subprocess.run([BINARY, work], cwd=ROOT.parent, env=env,
                            text=True, capture_output=True)
    (work/'tokens.log').write_text(result.stdout)
    (work/'axi.log').write_text(result.stderr)
    if result.returncode:
        raise RuntimeError(f'{work} failed\n{result.stderr[-1000:]}')
    tokens = [int(v) for v in re.findall(r'^TOKEN (\d+)$', result.stdout, re.M)]
    if not tokens or len(tokens)>2 or (len(tokens)<2 and tokens[-1]!=1) or 1 in tokens[:-1]:
        raise ValueError(f'bad token count or EOS {tokens}')
    raw = (work/'logits.f32').read_bytes()
    logits = np.frombuffer(raw, '<f4').reshape(len(tokens), 64)
    if not np.isfinite(logits).all() or logits.argmax(1).tolist()!=tokens:
        raise ValueError(f'{work} invalid logits or argmax')
    if not tiled and ids==[3,5]:
        ref = expected(work)
        np.testing.assert_allclose(logits, ref, rtol=1e-6, atol=1e-7)
        if tokens!=ref.argmax(1).tolist() or len(tokens)!=2:
            raise ValueError('independent reference mismatch')
    kv = (work/'prefix.bin').read_bytes()
    if len(kv)!=512*(3*(len(ids)//2)+len(ids)):
        raise ValueError('wrong compressed prefix size')
    times = [dict((k,int(v)) for k,v in re.findall(r'(\w+)=(\d+)', row))
             for row in result.stderr.splitlines() if row.startswith('TOKEN_TIMING ')]
    if [m['index'] for m in times]!=list(range(len(tokens))):
        raise ValueError('missing timing sample')
    seen = [(int(p),int(l)) for p,l in re.findall(r'^pos=(\d+) layer=(\d+)', result.stderr, re.M)]
    starts = [*range(0,len(ids),4 if tiled else 1), *range(len(ids),len(ids)+len(tokens)-1)]
    if seen!=[(p,l) for p in starts for l in range(40)]:
        raise ValueError(f'{work} unexpected layer schedule {seen}')
    print(work.name, 'tokens', tokens, 'cumulative bus counters', times, flush=True)
    # Each FP8 span is independently aligned to a 32-byte burst boundary.
    # All 200 matrices are internal to the fixture, far from a shard tail.
    beats = 0
    for layer in range(40):
        for proj in ('wq_a','wq_b','wkv','wo_a','wo_b'):
            offset, (n,k), _ = weights.spec[f'layers.{layer}.attn.{proj}.weight']
            beats += ((offset % 32) + n*k + 31)//32
    return tokens, raw, kv, times, beats


def compare(ids):
    s = run(ids, False)
    t = run(ids, True)
    if s[:3]!=t[:3] or s[4]!=t[4]:
        raise ValueError(f'{ids} token, bitwise logit, KV or fixture mismatch')
    saved = (len(ids)-(len(ids)+3)//4)*s[4]
    for i, (a,b) in enumerate(zip(s[3],t[3])):
        if a['beats']-b['beats']!=saved or a['bytes']-b['bytes']!=32*saved:
            raise ValueError(f'{ids} expected exactly {saved} fewer beats at output {i}')
        serial = a['cycles']-(s[3][i-1]['cycles'] if i else 0)
        tile = b['cycles']-(t[3][i-1]['cycles'] if i else 0)
        print('decode' if i else 'TTFT', 'serial', serial, 'tile', tile,
              'REGRESSION' if tile>serial else 'no cycle regression', flush=True)
    print('PASS causal schedule', ids, 'exact logits and KV, saved beats', saved, flush=True)
    return t[2]


if __name__ == '__main__':
    short = compare([3,5])
    long = compare([3,5,7,11,13,17,19])
    # Changing the suffix in the *same tile* cannot affect its first two
    # compressed positions. Packed KV includes the index key and scales.
    for src in range(4):
        count = 2 if src==3 else 1
        if short[src*512:(src+count)*512]!=long[src*3*512:(src*3+count)*512]:
            raise ValueError(f'future input affected source {src}')
    print('PASS common-prefix invariance, two-position ring wrap and 4+3 tail')
