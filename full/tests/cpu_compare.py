"""Matched block-0 controls for line width and firmware instruction encoding."""
import csv
import os
from pathlib import Path
import re
import struct
import subprocess
import sys


def text_bytes(name):
    data = Path('build', name+'.elf').read_bytes()
    if data[:6] != b'\x7fELF\x01\x01':
        raise ValueError('expected little-endian ELF32')
    offset = struct.unpack_from('<I', data, 32)[0]
    stride, count, strings = struct.unpack_from('<3H', data, 46)
    sections = [struct.unpack_from('<10I', data, offset+i*stride) for i in range(count)]
    base = sections[strings][4]
    size, = [s[5] for s in sections if data[base+s[0]:base+s[0]+6] == b'.text\0']
    return size


MODES = ('word','discard','merge')
KINDS = ('fetch','stack','work','kv','weight','other')
BUILD = Path('build')


def run(mode, isa):
    tag = f'cache-{mode}-{isa}'
    env = dict(os.environ, DS_PROFILE='0', DS_BURST='1', DS_MIX_MODE='',
               DS_CACHE_MODE=mode, DS_IM_CONTROL=str(int(isa=='rv32im')))
    env.pop('DS_LOGITS', None)
    state = BUILD/'layer0'/f'{mode}-state.u32'
    state.unlink(missing_ok=True)
    p = subprocess.run([sys.executable, 'tests/layer0.py'], env=env,
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    (BUILD/f'{tag}.log').write_text(p.stdout)
    print(p.stdout, flush=True)
    p.check_returncode()
    fields = {}
    for prefix in ('AXI cycles=', 'Burst latency=', 'LITE '):
        line, = [s for s in p.stdout.splitlines() if s.startswith(prefix)]
        fields.update((k,int(v)) for k,v in re.findall(r'(\w+)=(\d+)',line))
    counts = {k:fields[k] for k in ('cycles','reads','writes','bursts','beats')}
    for op,total in [('rd','reads'),('wr','writes')]:
        split = {f'{op}_{k}':fields[f'{op}_{k}'] for k in KINDS}
        if sum(split.values())!=counts[total]:
            raise ValueError(f'{tag} incomplete {total} breakdown')
        counts.update(split)
    if min(counts[k] for k in ('rd_fetch','rd_weight','rd_work','cycles','bursts','beats'))<=0:
        raise ValueError(f'{tag} missing activity')
    data = state.read_bytes()
    if len(data)!=4*(4+6*5120):
        raise ValueError(f'{tag} incomplete snapshot')
    state.replace(BUILD/f'{tag}-state.u32')
    return counts,data


if __name__ == '__main__':
    sizes = {'rv32im':text_bytes('im-control'), 'rv32imc':text_bytes('release')}
    results = {}
    reference = None
    summary = BUILD/'cpu-compare.csv'
    summary.unlink(missing_ok=True)
    for isa in sizes:
        for mode in MODES:
            counts,data = run(mode,isa)
            if reference is None:
                reference = data
            if data!=reference:
                word = next(i for i,(a,b) in enumerate(zip(data,reference)) if a!=b)//4
                raise ValueError(f'{isa} {mode} first divergent pre/x/y/residual word {word}')
            results[isa,mode] = counts
    with summary.open('w',newline='') as output:
        writer = csv.DictWriter(output,fieldnames=['isa','cache','text_bytes',*counts])
        writer.writeheader()
        for (isa,mode),counts in results.items():
            writer.writerow(dict(isa=isa,cache=mode,text_bytes=sizes[isa],**counts))
    print(summary.read_text(),flush=True)
    failures = []
    for isa in sizes:
        word,discard,merge = (results[isa,m] for m in MODES)
        for field in ('bursts','beats','rd_weight','writes',*('wr_'+k for k in KINDS)):
            if not word[field]==discard[field]==merge[field]:
                failures.append(f'{isa} changed {field} with identical firmware')
        for label,base in [('4-byte lines',word),('8-byte discard',discard)]:
            print(isa,label,'to merge',*(f'{k} reduction={1-merge[k]/base[k]:.3%}'
                  for k in ('cycles','reads')),flush=True)
        if merge['reads']>=discard['reads'] or merge['cycles']>=discard['cycles']:
            failures.append(f'{isa} no improvement in both cycles and reads over discard')
    if failures:
        raise ValueError(failures)
    print('PASS identical block state across six controls, lower reads and cycles than discard')
