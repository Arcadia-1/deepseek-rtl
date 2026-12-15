"""PicoRV32 stack isolation, byte enables and bank aliases through AXI pins."""
import os
from pathlib import Path
import re
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def store(src, base, offset=0, width=2):
    imm = offset & 4095
    return ((imm >> 5) << 25 | src << 20 | base << 15 |
            width << 12 | (imm & 31) << 7 | 0x23)


def emit(base, offset=0):
    # lw x10, offset(base), then sw x10, 4(x1)
    return ((offset & 4095) << 20 | base << 15 | 2 << 12 | 10 << 7 | 3, store(10,1,4))


# The instruction stream and all loads are identical on the two tops.
# x2 and x3 bracket the private window. x4 uses the banked aperture.
CODE = (
    0x400000b7, 0x03ffe137, 0x040001b7, 0x13ffe237,
    0x12100293, 0x23400313, 0x01000393,  # x5=0x121, x6=0x234, x7=16
    *emit(2), *emit(3,-4),
    store(5,2,-4), store(6,3),            # neighbors must stay external
    store(5,2,1,0), store(6,2,2,1),      # sb + sh into an initially zero word
    store(5,3,-4), *emit(2), *emit(3,-4),
    *emit(4), store(6,4), *emit(2),      # bank 0 aliases the physical stack
    store(7,1,120), store(5,4), *emit(4), # bank 16 must stay external
    store(0,1,120), *emit(4), *emit(2,-4), *emit(3),
    store(0,1,8), 0x0000006f,
)
EXPECTED = [0,0,0x02342100,0x121,0x02342100,0x234,0x121,0x234,0x121,0x234]


def run(path, target):
    env = dict(os.environ,DS_LIMIT='50000',DS_PROFILE='0')
    for key in ('DS_LOGITS','DS_TRACE_LAYOUT'):
        env.pop(key,None)
    result = subprocess.run([ROOT/'build'/target/'Vds_soc_burst',path],
                            cwd=ROOT.parent,env=env,text=True,capture_output=True)
    print(target,result.stdout,result.stderr,flush=True)
    result.check_returncode()
    tokens = [int(x) for x in re.findall(r'^TOKEN (\d+)$',result.stdout,re.M)]
    if tokens!=EXPECTED:
        raise ValueError(f'{target} stack data mismatch {tokens}')
    activity, = [row for row in result.stderr.splitlines() if row.startswith('LITE ')]
    fields = {k:int(v) for k,v in re.findall(r'(\w+)=(\d+)',activity)}
    expected = dict(wr_stack=1 if target=='stack' else 5,wr_other=1,wr_kv=1,
                    wr_work=0,wr_fetch=0,wr_weight=0)
    if any(fields[k]!=v for k,v in expected.items()):
        raise ValueError(f'{target} bypass or write count error {activity}')


if __name__=='__main__':
    with tempfile.TemporaryDirectory(dir=ROOT/'build') as directory:
        path = Path(directory)
        (path/'code.bin').write_bytes(struct.pack(f'<{len(CODE)}I',*CODE))
        (path/'axi.txt').write_text('R 65536 code.bin\n')
        (path/'map.cfg').write_bytes(bytes([1,8,0,0,0,0,0,0,0,0,32]))
        for name in ('prefill','stack'):
            run(path,name)
    print('PASS stack boundaries, indirect access, bank isolation and byte strobes')
