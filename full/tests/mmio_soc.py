"""Check progress with an unread dense row using the public AXI interfaces."""
import os
from pathlib import Path
import re
import struct
import subprocess
import tempfile

from rv32 import load_word, store

ROOT = Path(__file__).resolve().parents[1]
BASE = 1 << 35
FAULT = 0x126
# One BF16 row, 32 copies of 2.0 times 1.0. Both the scalar aperture
# and the dense base point to slot 1 so either path can complete normally.
START = (
    0x400000b7,  # lui x1,0x40000
    0x80000237,  # lui x4,0x80000
    0x20000193, store(3, 1, 0),       # page 512
    0x10000193, store(3, 1, 17*4),    # base 0 high half
    0x02000193, store(3, 1, 6*4),     # K = 32
    0x010001b7, 0x00118193, store(3, 1, 7*4),  # BF16, one row
    0x000042b7,  # x5 = 0x4000
    *([store(5, 1, 4*4)] * 32),
    store(0, 1, 5*4),
)
RESULT = load_word(3, 1, 8*4)
STATUS = load_word(3, 1, 15*4)
SCALAR = load_word(3, 4)
EMIT = store(3, 1, 4)
END = (store(0, 1, 8), 0x0000006f)
CASES = {
    'retire': ((RESULT, EMIT, SCALAR, EMIT, STATUS, EMIT), [0x42800000, 0x3f803f80, 0]),
    'status': ((STATUS, EMIT), []),
    'scalar': ((SCALAR, EMIT), []),
    'second-start': ((store(0, 1, 5*4),), []),
    'premature-token': ((EMIT,), []),
}


def run(path, bus, name, delay):
    ops, expected = CASES[name]
    code = START + (0x13,)*delay + ops + END
    (path/'code.bin').write_bytes(struct.pack(f'<{len(code)}I', *code))
    top = 'Vds_soc_axi' if bus == 'axi' else 'Vds_soc_burst'
    env = {k: v for k, v in os.environ.items() if not k.startswith('DS_')}
    env['DS_LIMIT'] = '50000'
    result = subprocess.run([ROOT/'build'/bus/top, path], cwd=ROOT.parent,
                            env=env, text=True, capture_output=True)
    tokens = [int(v) for v in re.findall(r'^TOKEN (\d+)$', result.stdout, re.M)]
    fault = 0 if expected else FAULT
    summary = f'writes=0 tokens={len(expected)} halted=1 status={fault} trap=0'
    if (result.returncode != int(bool(fault)) or summary not in result.stderr or
            tokens != expected or 'DECERR' in result.stderr):
        raise ValueError(f'{bus} {name} delay={delay}\n{result.stdout}\n{result.stderr}')
    # An immediate rejection can precede the final response. After a long
    # delay require a real row transfer and no extra scalar transaction.
    if delay or expected:
        reads = (8 if bus == 'axi' else 0) + int(bool(expected))
        if (f' rd_weight={reads} ' not in result.stderr or
                (bus == 'burst' and ' bursts=1 beats=2 ' not in result.stderr)):
            raise ValueError(f'{bus} {name} unexpected weight traffic\n{result.stderr}')


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(dir=ROOT/'build') as directory:
        path = Path(directory)
        weights = path/'weights.bin'
        weights.write_bytes(struct.pack('<32H', *([0x3f80]*32)))
        (path/'axi.txt').write_text(f'R 65536 code.bin\nW {BASE} {weights}\n')
        (path/'map.cfg').write_bytes(b'\x01' + BASE.to_bytes(5, 'big') + (64).to_bytes(5, 'big'))
        for bus in ('axi', 'burst'):
            for name in CASES:
                for delay in (0, 128):
                    run(path, bus, name, delay)
    print('PASS dense retirement, scalar readback and rejection before consumption on both AXI tops')
