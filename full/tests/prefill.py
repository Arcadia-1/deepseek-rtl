"""Differential test of two RV32 images on the same burst SoC, using only pins."""
import argparse
import hashlib
import json
import os
import re
import subprocess

import numpy as np
from fixture import Fixture
from image import ROOT, emit_image
from physical import RAM_END, records
from reference import expected
from run import sha
from capture import layout
from traces import finish, read

BINARY = ROOT/'build/prefill/Vds_soc_burst'
OUT = ROOT/'build/prefill-cases'


def build_id(ids, tiled):
    variant = 'window' if len(ids)>64 else 'small'
    if tiled:
        variant += '-prefill'
    revision = subprocess.check_output(['git','rev-parse','HEAD'],cwd=ROOT,text=True).strip()
    return dict(commit=revision, ids=ids, firmware=variant,
                executable=sha(BINARY), elf=sha(ROOT/'build'/(variant+'.elf')),
                symbols=sha(ROOT/'build'/(variant+'-symbols.elf')))


def outputs(work):
    files = ['tokens.log','axi.log','logits.f32','spec.json','map.cfg','axi.txt','trace.json']
    files.extend(sorted(p.name for p in work.glob('*.bin')))
    return {name:sha(work/name) for name in files}


def run(ids, tiled, collect):
    tag = 'tile' if tiled else 'serial'
    long_window = len(ids)>64
    key = hashlib.sha256(bytes(ids)).hexdigest()[:12] if long_window else '-'.join(map(str,ids))
    work = OUT/(f'window-{key}-{tag}' if long_window else f'{key}-{tag}')
    work.mkdir(parents=True, exist_ok=True)
    marker = work/'complete.json'
    build = build_id(ids,tiled)
    if collect:
        if not marker.exists():
            raise ValueError(f'{work} missing successful capture')
        artifact = outputs(work)
        if json.loads(marker.read_text())!=dict(build=build,outputs=artifact):
            raise ValueError(f'{work} incomplete or changed inputs or results')
    else:
        marker.unlink(missing_ok=True)
        weights = Fixture(work)
        emit_image(work, weights, ids, list(range(64)), 2, small=True, prefill=tiled, long_window=long_window)
        weights.data.extend(bytes(-len(weights.data) % 8))
        weights.mapping[1].write_bytes(weights.data)
        (work/'spec.json').write_text(json.dumps(weights.spec))
        lines = (work/'memory.txt').read_text().splitlines()
        if lines[-1] != f'W 1 {weights.mapping[1]}':
            raise ValueError('expected one fixture shard')
        lines[-1] = f'W {RAM_END} {weights.mapping[1]}'
        (work/'axi.txt').write_text('\n'.join(lines)+'\n')
        (work/'map.cfg').write_bytes(records([(1, RAM_END, len(weights.data))]))
        for name in ('logits.f32', 'prefix.bin', 'residuals.f32', 'trace.json'):
            (work/name).unlink(missing_ok=True)
        if ids==[3,5]:
            try:
                layout(work,not tiled)
            except ValueError:
                pass
            else:
                raise ValueError('wrong firmware schedule accepted by trace loader')
        env = dict(os.environ, **layout(work,tiled),
                   DS_LIMIT=os.getenv('DS_LIMIT', '60000000000' if long_window else '5000000000'))
        # Stream progress to disk even when an external timeout kills a job.
        with (work/'tokens.log').open('w') as stdout, (work/'axi.log').open('w') as stderr:
            subprocess.run([BINARY, work],cwd=ROOT.parent,env=env,check=True,
                           stdout=stdout,stderr=stderr)
    log = (work/'axi.log').read_text()
    spec = json.loads((work/'spec.json').read_text())
    source = 'rtl-tiled' if tiled else 'rtl-serial'
    trace = read(work) if collect else finish(work, source)
    if trace.source!=source or trace.commit!=build['commit']:
        raise ValueError('trace schedule or revision mismatch')
    tokens = trace.tokens
    raw = trace.logits.tobytes()
    logits = trace.logits
    if not tiled and ids==[3,5]:
        states = []
        ref = expected(work,states=states)
        states = np.asarray(states)
        layer_errors = (np.linalg.norm(trace.states-states,axis=(2,3)) /
                        np.linalg.norm(states,axis=(2,3)))
        if not np.isfinite(layer_errors).all() or not np.all(np.any(trace.states,axis=(2,3))):
            raise ValueError('invalid reduced residual capture')
        print('Independent reduced residual relative L2 by layer',layer_errors.tolist())
        np.testing.assert_allclose(logits, ref, rtol=1e-6, atol=1e-7)
        if tokens!=ref.argmax(1).tolist() or len(tokens)!=2:
            raise ValueError('independent reference mismatch')
    if long_window and 'KV_CHECK window_crossed=1 sparse_replay=1' not in log:
        raise ValueError('no observable sparse index traffic after window wrap')
    kv = (work/'prefix.bin').read_bytes()
    if len(kv)!=512*(3*(len(ids)//2)+len(ids)):
        raise ValueError('wrong compressed prefix size')
    times = [dict((k,int(v)) for k,v in re.findall(r'(\w+)=(\d+)', row))
             for row in log.splitlines() if row.startswith('TOKEN_TIMING ')]
    if [m['index'] for m in times]!=list(range(len(tokens))):
        raise ValueError('missing timing sample')
    seen = [(int(p),int(l)) for p,l in re.findall(r'^pos=(\d+) layer=(\d+)', log, re.M)]
    starts = [*range(0,len(ids),4 if tiled else 1), *range(len(ids),len(ids)+len(tokens)-1)]
    if seen!=[(p,l) for p in starts for l in range(40)]:
        raise ValueError(f'{work} unexpected layer schedule {seen}')
    if long_window:
        traces = [tuple(map(int, m)) for m in re.findall(
            r'^KV_QUERY tag=(\d+) pos=(\d+) layer=(\d+)$',log,re.M)]
        expected_queries = []
        for first in starts:
            width = min(4,len(ids)-first) if tiled and first<len(ids) else 1
            for layer in (2,8,14,20,24,28,32,36):
                for pos in range(first,first+width):
                    expected_queries.extend([(2,pos,layer),(1,pos,layer)])
        if traces!=expected_queries:
            raise ValueError(f'{work} missing or misordered query intervals')
    print(work.name, 'tokens', tokens, 'cumulative bus counters', times, flush=True)
    # Each FP8 span is independently aligned to a 32-byte burst boundary.
    # All 200 matrices are internal to the fixture, far from a shard tail.
    beats = 0
    for layer in range(40):
        for proj in ('wq_a','wq_b','wkv','wo_a','wo_b'):
            offset, (n,k), _ = spec[f'layers.{layer}.attn.{proj}.weight']
            beats += ((offset % 32) + n*k + 31)//32
    if not collect:
        # Refuse a checkout or executable change during a long simulation.
        if build!=build_id(ids,tiled):
            raise ValueError('build changed during capture')
        artifact = outputs(work)
        with marker.open('x') as out:
            json.dump(dict(build=build,outputs=artifact),out)
    common = tuple(artifact[name] for name in ('fixture.bin','spec.json','map.cfg','prompt.bin',
                                              'map.bin','hash.bin','rope.bin','tensors.bin'))
    return tokens, raw, kv, times, beats, trace.states, common


def compare(ids, collect):
    s = run(ids, False, collect)
    t = run(ids, True, collect)
    if s[:3]!=t[:3] or s[4]!=t[4] or s[-1]!=t[-1]:
        raise ValueError(f'{ids} token, bitwise logit, KV or fixture mismatch')
    np.testing.assert_array_equal(s[5].view('<u4'), t[5].view('<u4'))
    saved = (len(ids)-(len(ids)+3)//4)*s[4]
    for i, (a,b) in enumerate(zip(s[3],t[3])):
        if a['beats']-b['beats']!=saved or a['bytes']-b['bytes']!=32*saved:
            raise ValueError(f'{ids} expected exactly {saved} fewer beats at output {i}')
        serial = a['cycles']-(s[3][i-1]['cycles'] if i else 0)
        tile = b['cycles']-(t[3][i-1]['cycles'] if i else 0)
        print('decode' if i else 'TTFT', 'serial', serial, 'tile', tile,
              'REGRESSION' if tile>serial else 'no cycle regression', flush=True)
    print('PASS causal schedule length', len(ids), 'exact 40-layer residuals, logits and KV, saved beats', saved, flush=True)
    return t[2]


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    cases = {'short':[3,5], 'tail':[3,5,7,11,13,17,19],
             'window':[3,5]+[2+(j*j+13*j+7*(j//5))%62 for j in range(128)]}
    parser.add_argument('--case',choices=cases)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--schedule',choices=('serial','tile'),help='capture one job for later comparison')
    mode.add_argument('--collect',action='store_true',help='compare completed jobs without rerunning the simulator')
    args = parser.parse_args()
    if args.schedule:
        if not args.case:
            parser.error('--schedule requires --case')
        run(cases[args.case],args.schedule=='tile',False)
        print('CAPTURED',args.case,args.schedule,'pending paired comparison')
        raise SystemExit(0)
    if args.case:
        compare(cases[args.case],args.collect)
        raise SystemExit(0)
    short = compare(cases['short'],args.collect)
    long = compare(cases['tail'],args.collect)
    # Changing the suffix in the *same tile* cannot affect its first two
    # compressed positions. Packed KV includes the index key and scales.
    for src in range(4):
        count = 2 if src==3 else 1
        if short[src*512:(src+count)*512]!=long[src*3*512:(src*3+count)*512]:
            raise ValueError(f'future input affected source {src}')
    print('PASS common-prefix invariance, two-position ring wrap and 4+3 tail')
