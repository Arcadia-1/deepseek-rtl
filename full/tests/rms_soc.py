"""Check in-place RMS scaling through real RV32 instructions and external AXI pins."""
import os
from pathlib import Path
import re
import struct
import subprocess
import tempfile

import numpy as np
from rv32 import load_word, store

ROOT = Path(__file__).resolve().parents[1]
SLOT, BASE = 37, 1 << 35
OFFSET = (1 << 32) - 8  # carry to the high offset byte, also crosses a page
LEFT, RIGHT = 0x12345678, 0x89abcdef
FACTOR = 0x3f123457


def words(data):
    return struct.pack(f'<{len(data)}I', *data)


def program(addr, weight, x, y):
    # x1 = MMIO, x4 = block, x5 = immediate, x3 = observed word.
    code = [0x400000b7]
    expected = []

    def immediate(reg, value):
        hi = (value + 2048) & 0xfffff000
        code.extend((hi | (reg << 7) | 0x37,
                     (value & 4095) << 20 | reg << 15 | reg << 7 | 0x13))

    def observe(i, value):
        code.extend((load_word(3, 4, 4*i), store(3, 1, 4)))
        expected.append(value)

    for start in range(0, len(x), 512):
        n = min(512, len(x)-start)
        gain = weight + 2*start
        immediate(4, addr+4*start)
        if not start:
            observe(-1, LEFT)
        # Warm the edge lines, then revisit them immediately after DMA.
        observe(0, x[start])
        observe(n-1, x[start+n-1])
        immediate(5, FACTOR)
        code.append(store(5, 1, 41*4))
        immediate(5, gain & 0xffffffff)
        code.extend((store(5, 1, 42*4), store(4, 1, 43*4)))
        immediate(5, (1 << 31) | ((n//32) << 24) | (gain >> 32))
        code.append(store(5, 1, 44*4))
        observe(n-1, y[start+n-1])
        if not start:
            observe(-1, LEFT)
        for j in range(n):
            observe(j, y[start+j])
    immediate(4, addr+4*len(x))
    observe(0, RIGHT)
    code.extend((store(0, 1, 8), 0x0000006f))
    return words(code), expected


def run(path, target, n, skew):
    addr = 0x40000 + (4 if skew else 0)
    rng = np.random.default_rng(1214+n)
    x = rng.integers(-127, 128, n).astype('<f4').view('<u4')
    x[:4] = [0, 0x80000000, 0x00010000, 0x80010000]
    gains = (rng.integers(0x3e80, 0x4001, n, dtype='<u2') |
             (rng.integers(0, 2, n, dtype='<u2') << 15))
    gains[:4] = [0xbf80, 0x3f80, 0x4000, 0xc000]
    r = np.array([FACTOR], dtype='<u4').view('<f4')
    first = np.multiply(x.view('<f4'), r, dtype=np.float32)
    weights = (gains.astype('<u4') << 16).view('<f4')
    u = np.multiply(first, weights, dtype=np.float32).view('<u4')
    y = (u + 32767 + ((u >> 16) & 1)) & 0xffff0000
    code, expected = program(addr, (SLOT << 40)+OFFSET+skew, x.tolist(), y.tolist())
    (path/'code').write_bytes(code)
    (path/'inputs').write_bytes(words([LEFT])+x.tobytes()+words([RIGHT]))
    data = b'\xff'*skew + gains.tobytes() + b'\xff'*(-skew % 8)
    blob = path/'weights'
    blob.write_bytes(data)
    # Only the referenced physical lines exist. The final line ends exactly
    # at the configured limit. Any other weight address must fail.
    (path/'map.cfg').write_bytes(bytes([SLOT])+BASE.to_bytes(5,'big')+
                                 (OFFSET+len(data)).to_bytes(5,'big'))
    (path/'axi.txt').write_text(f'R 65536 code\nR {addr-4} inputs\nW {BASE+OFFSET} {blob}\n')
    env = {k:v for k,v in os.environ.items() if not k.startswith('DS_')}
    env.update(DS_LIMIT='3000000', DS_TEST_RESTART='1')
    proc = subprocess.run([ROOT/'build'/target/'Vds_soc_burst', path], cwd=ROOT.parent,
                          env=env, capture_output=True, text=True)
    print(target, n, skew, proc.stderr, flush=True)
    proc.check_returncode()
    got = [int(v) for v in re.findall(r'^TOKEN (\d+)$', proc.stdout, re.M)]
    if got != expected:
        first_bad = next((i for i,(a,b) in enumerate(zip(got,expected)) if a!=b),
                         min(len(got),len(expected)))
        raise ValueError(f'{target} {n} skew {skew} first RMS mismatch at {first_bad}')
    counts = {k:int(v) for k,v in re.findall(r'\b(\w+)=(\d+)',proc.stderr)}
    weight_reads = n//4 * (2 if skew else 1)
    input_reads = n//2 + ((n+511)//512 if skew else 0)
    if (counts['wr_work']!=n or counts['writes']!=n or counts['rd_weight']!=weight_reads or
            counts['bursts'] or counts['beats'] or counts['rd_stack'] or counts['wr_stack'] or
            not input_reads <= counts['rd_work'] <= input_reads+len(expected)):
        raise ValueError('unexpected RMS work, gain or stack traffic')
    print('PASS RMS scale',target,n,'skew',skew,'cycles',counts['cycles'],
          'Lite gain reads',weight_reads,'writes',n,flush=True)


if __name__=='__main__':
    with tempfile.TemporaryDirectory(dir=ROOT/'build') as directory:
        for target in ('prefill','stack'):
            for n in (32,128,512,1280,5120):
                for skew in (0,2,4,6):
                    run(Path(directory),target,n,skew)
