"""Test full-width gate, expert DMA, MoE and the RV32 driver over AXI."""
import hashlib
import json
import os
import subprocess
import sys
from pathlib import Path
import numpy as np
ROOT=Path(__file__).resolve().parents[1]
sys.path[:0]=[str(ROOT/'deploy'),str(ROOT.parent/'tests')]
from image import segments,header
from physical import layout,program
from checkpoint import REV,stimulus,fetch

work=ROOT/'build/axi-moe'
work.mkdir(exist_ok=True)
_,base,_,name,_=list(layout())[2]
h,t=header(ROOT/'build/headers'/name)
items=json.loads((ROOT.parent/'reports/checkpoint-sha256.json').read_text())
lines=['R 67108864 ../audit/tensors.bin','R 88080384 x.bin','R 92274688 ../audit/prompt.bin']
# Fetch uses the same cache and fixed revision as make checkpoint.
os.chdir(ROOT.parent)
for key,sha in items.items():
    a,b=t[key]['data_offsets']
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
ref=np.fromfile(ROOT.parent/'reports/rtl-output.bf16','<u2')
assert got.shape==(5120,)
np.testing.assert_array_equal(got,ref)
print('PASS AXI MoE, 5120 outputs matched standalone hardware, BF16 SHA256',hashlib.sha256(got.tobytes()).hexdigest())
