"""Test full-width gate, expert DMA, MoE and the RV32 driver over AXI."""
import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path
import numpy as np
ROOT=Path(__file__).resolve().parents[1]
sys.path[:0]=[str(ROOT/'deploy'),str(ROOT.parent/'tests')]
from image import segments,header
from physical import layout,program
from checkpoint import REV,stimulus,fetch

work=ROOT/'build'/('burst-moe' if os.getenv('DS_BURST') else 'axi-moe')
oracle=ROOT.parent/'build/rtl-output.bf16'
metrics=ROOT.parent/'build/metrics.json'
if not oracle.is_file() or not metrics.is_file():
    raise RuntimeError('run make checkpoint at the repository root in this clean checkout first')
evidence=json.loads(metrics.read_text())
if (evidence['revision']!=REV or evidence['rows']!=5120 or evidence['mismatches_to_bit_model'] or
        hashlib.sha256(oracle.read_bytes()).hexdigest()!=evidence['bf16_sha256']):
    raise ValueError('standalone reference is inconsistent with its checkpoint metrics')
work.mkdir(exist_ok=True)
_,base,_,name,_=list(layout())[2]
h,t=header(ROOT/'build/headers'/name)
items=json.loads((ROOT.parent/'tests/fixtures/checkpoint-sha256.json').read_text())
lines=['R 67108864 ../audit/tensors.bin','R 88080384 x.bin','R 92274688 ../audit/prompt.bin']
# Fetch uses the same cache and fixed revision as make checkpoint.
payload_bytes=0
for key,sha in items.items():
    a,b=t[key]['data_offsets']
    if key.endswith('.weight'):
        payload_bytes+=b-a
    blob=fetch(h+a,b-a)
    if hashlib.sha256(blob).hexdigest()!=sha:raise ValueError(key)
    f=ROOT.parent/'build'/REV/f'{h+a}-{b-a}'
    lines.append(f'W {base+h+a} {f}')
for filename,addr,data in segments(ROOT/'build/moe-probe.elf'):
    (work/filename).write_bytes(data)
    lines.append(f'R {addr} {filename}')
stimulus().astype('<f4').tofile(work/'x.bin')
program(work)
(work/'axi.txt').write_text('\n'.join(lines)+'\n')
print('Verified',len(items),'official layer 0 tensors. Synthetic BF16 input.',flush=True)
p=subprocess.run([ROOT/('build/burst/Vds_soc_burst' if os.getenv('DS_BURST') else 'build/axi/Vds_soc_axi'),work],cwd=ROOT.parent,
                 env=dict(os.environ,DS_LIMIT='450000000'),capture_output=True,text=True)
print(p.stderr.strip())
p.check_returncode()
got=np.array([int(s.split()[1]) for s in p.stdout.splitlines()],dtype='<u2')
if got.shape!=(5120,):
    raise ValueError('expected exactly 5120 MoE outputs')
np.testing.assert_array_equal(got,np.fromfile(oracle,'<u2'))
print('PASS AXI MoE, 5120 outputs matched the current standalone BF16 replay, SHA256',
      evidence['bf16_sha256'])
if os.getenv('DS_BURST'):
    # Report useful matrix bytes separately from padded AXI transactions.
    # Missing performance targets must remain visible after functional success.
    def counter(name):
        summary='\n'.join(line for line in p.stderr.splitlines()
                          if line.startswith(('AXI cycles=', 'Burst latency=')))
        match=re.search(rf'\b{name}=(\d+)\b',summary)
        if not match or not int(match[1]):
            raise ValueError(f'missing or zero AXI counter {name}')
        return int(match[1])
    window,beats,cycles=map(counter,('bus_window','beats','cycles'))
    if not 0<payload_bytes<=32*beats or not beats<=window<=cycles:
        raise ValueError('inconsistent burst counters or missing matrix traffic')
    useful=payload_bytes/(32*window)
    print(f'MoE payload={payload_bytes} window={window} beat_rate={beats/window:.3%} '
          f'useful_utilization={useful:.3%} target_70pct_met={useful>=0.70} '
          f'cycles={cycles} target_12M_met={cycles<=12_000_000}')
