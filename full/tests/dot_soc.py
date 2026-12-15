"""Exercise the ordered dot from PicoRV32, including the result fence and AXI stalls."""
import os
from pathlib import Path
import re
import struct
import subprocess
import tempfile

import numpy as np
from rv32 import load_word, store

ROOT = Path(__file__).resolve().parents[1]
POISON = struct.pack('<I', 0x7fc0ffff)


def program(a, b, n):
    def immediate(reg, value):
        hi = (value + 2048) & 0xfffff000
        return (hi | (reg << 7) | 0x37,
                ((value & 4095) << 20) | (reg << 15) | (reg << 7) | 0x13)

    code = [
        0x400000b7,  # x1 = MMIO
        *immediate(2, a), *immediate(4, b), *immediate(5, n),
        store(2, 1, 42*4), store(4, 1, 43*4), store(5, 1, 45*4),
        load_word(3, 1, 45*4), store(3, 1, 4), store(0, 1, 8), 0x0000006f,
    ]
    return struct.pack(f'<{len(code)}I', *code)


def run(path, target, n, a, b):
    rng = np.random.default_rng(1214+n)
    x = rng.integers(-15, 16, n).astype('<f4')
    if a == b:
        y = x
    else:
        y = rng.integers(-15, 16, n).astype('<f4')
        # Reordering the additions can change the tie at 2^24.
        x[:3] = [2**24, 1, -(2**24)]
        y[:3] = 1
    terms = np.empty(n+1, dtype='<f4')
    terms[0] = 0
    np.multiply(x, y, out=terms[1:])
    expected = int(np.add.accumulate(terms, dtype=np.float32).view('<u4')[-1])

    (path/'code').write_bytes(program(a, b, n))
    lines = ['R 65536 code']
    reads = 0
    for addr, data in {a: x, b: y}.items():
        name = f'operand-{addr}'
        (path/name).write_bytes(POISON + data.tobytes() + POISON)
        lines.append(f'R {addr-4} {name}')
        reads += n//2 + ((addr >> 2) & 1)
    (path/'axi.txt').write_text('\n'.join(lines)+'\n')
    (path/'map.cfg').write_bytes(bytes([1,8,0,0,0,0,0,0,0,0,32]))
    env = {k:v for k,v in os.environ.items() if not k.startswith('DS_')}
    env.update(DS_LIMIT='1000000', DS_TEST_RESTART='1', DS_PROFILE='1')
    proc = subprocess.run([ROOT/'build'/target/'Vds_soc_burst', path], cwd=ROOT.parent,
                          env=env, capture_output=True, text=True)
    case = f'{target} n={n} a={a:#x} b={b:#x}'
    print(case, proc.stderr, flush=True)
    proc.check_returncode()
    got = [int(v) for v in re.findall(r'^TOKEN (\d+)$', proc.stdout, re.M)]
    if got != [expected]:
        raise ValueError(f'{case} expected {expected:#010x}, got {got}')
    counts = {k:int(v) for k,v in re.findall(r'\b(\w+)=(\d+)', proc.stderr)}
    if (counts['rd_work'] != reads or counts['reads'] != reads + counts['rd_fetch'] or
            counts['writes'] or counts['beats'] or counts['bursts']):
        raise ValueError(f'{case} unexpected work, weight or stack traffic')
    # Count fetch, MMIO, result collection and bus stalls after cfg_run.
    # Only gate sufficiently long dots to amortize the CPU overhead.
    serial_floor = 1 + 11*n + reads
    if n >= 1280 and counts['cycles'] >= serial_floor:
        raise ValueError(f'{case} did not beat the serialized controller floor')
    print('PASS ordered dot', case, 'cycles', counts['cycles'], 'work reads', reads,
          'serialized controller floor', serial_floor, flush=True)


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(dir=ROOT/'build') as directory:
        for target in ('prefill', 'stack'):
            for n in (32, 128, 512, 1280, 5120, 20480):
                for a in (0x20000, 0x20004):
                    for b in (a, 0x40000, 0x40004):
                        run(Path(directory), target, n, a, b)
