"""Run unmodified release firmware, decode error at the first intentionally absent tensor."""
from pathlib import Path
import os
import struct
import subprocess
import sys

sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'deploy'))
from image import ROOT,header,segments
from physical import layout,program

work=ROOT/'build/boot'
work.mkdir(exist_ok=True,parents=True)
audit=ROOT/'build/audit'
ram={'tensors.bin':0x4000000,'map.bin':0x5100000,'hash.bin':0x5200000,
     'prompt.bin':0x5800000,'rope.bin':0x20000000}
for name,addr,data in segments(ROOT/'build/release.elf'):
    assert (audit/name).read_bytes()==data
    ram[name]=addr

def address(shard,key):
    _,base,_,name,_=list(layout())[shard-1]
    start,tensors=header(ROOT/'build/headers'/name)
    return base+start+tensors[key]['data_offsets'][0]

bos=address(2,'embed.weight')
hc=address(3,'layers.0.hc_attn_fn')
assert struct.unpack_from('<I',(audit/'prompt.bin').read_bytes(),12)[0]==0
lines=[f'R {addr} ../audit/{name}' for name,addr in ram.items()]
lines.append(f"W {bos} {ROOT/'build/axi-probe/embed.weight'}")
program(work)
(work/'axi.txt').write_text('\n'.join(lines)+'\n')
p=subprocess.run([ROOT/'build/axi/Vds_soc_axi',work],cwd=ROOT.parent,capture_output=True,text=True,
                 env=dict(os.environ,DS_LIMIT='200000000'))
print(p.stderr.strip())
assert p.returncode==1 and not p.stdout
assert bos%4==0
assert f'DECERR address={hc&~7} weight_reads=2560\n' in p.stderr
assert 'tokens=0 halted=1 status=771 trap=0' in p.stderr
print('PASS release ELF reads 5120 BOS operands in 2560 scalar loads, missing HC triggers 0x303 without a token')
