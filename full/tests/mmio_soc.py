"""Control-path tests with real CPU programs and synthetic weights at the AXI pins."""
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile

from rv32 import load_word, store

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT/'deploy'))
from physical import RAM_END as BASE, records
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


def execute(path, bus, code, name, expected, fault):
    (path/'code.bin').write_bytes(struct.pack(f'<{len(code)}I', *code))
    top = 'Vds_soc_axi' if bus == 'axi' else 'Vds_soc_burst'
    env = {k: v for k, v in os.environ.items() if not k.startswith('DS_')}
    env.update(DS_LIMIT='300000', DS_PROFILE='1')
    result = subprocess.run([ROOT/'build'/bus/top, path], cwd=ROOT.parent,
                            env=env, text=True, capture_output=True)
    tokens = [int(v) for v in re.findall(r'^TOKEN (\d+)$', result.stdout, re.M)]
    summary = f'writes=0 tokens={len(expected)} halted=1 status={fault} trap=0'
    if (result.returncode != int(bool(fault)) or summary not in result.stderr or
            tokens != expected or 'DECERR' in result.stderr):
        raise ValueError(f'{bus} {name}\n{result.stdout}\n{result.stderr}')
    return result.stderr


def dense(path, bus, name, delay):
    ops, expected = CASES[name]
    code = START + (0x13,)*delay + ops + END
    log = execute(path, bus, code, f'{name} delay={delay}', expected, 0 if expected else FAULT)
    # An immediate rejection can precede the final response. After a long
    # delay require a real row transfer and no extra scalar transaction.
    if delay or expected:
        reads = (8 if bus == 'axi' else 0) + int(bool(expected))
        if (f' rd_weight={reads} ' not in log or
                (bus == 'burst' and ' bursts=1 beats=2 ' not in log)):
            raise ValueError(f'{bus} {name} unexpected weight traffic\n{log}')


def moe(path, bus):
    # H=F=32. x2 holds a positive Q16 score, x6 selects slot one.
    prefix = (0x400000b7, 0x00010137, 0x10000313)
    native = prefix + (0x10100293, store(5, 1, 9*4))
    bypass = prefix + (0x10110293, store(5, 1, 9*4))
    push, high, scale = (store(0, 1, p*4) for p in (10, 28, 29))
    bias, gate = store(0, 1, 31*4), store(0, 1, 11*4)
    expert_id, launch = load_word(3, 1, 12*4), store(0, 1, 13*4)
    bases = tuple(store(6 if p & 1 else 0, 1, p*4) for p in range(16, 28))
    inputs = native + (push,)*32
    scores = bypass + (high, store(2, 1, 10*4))*384
    packed = scores + (scale,) + (high, push)*4
    pending = packed + bases + (expert_id,)
    bad = {
        'short-input': (native + (push,)*31, expert_id),
        'extra-input': (inputs, push),
        'missing-gate-high': (inputs + bases[:1], gate),
        'missing-score-high': (bypass, push),
        'missing-scale': (scores + (high,), push),
        'short-packed': (packed[:-2], expert_id),
        'duplicate-id': (pending, expert_id),
        'stale-bases': (pending, launch),
        'stale-last-half': (pending + bases[:-1], launch),
        'early-output': (pending, load_word(3, 1, 14*4)),
    }
    if bus == 'burst':
        bad.update({
            'partial-table': (inputs + bases[:2] + (bias,)*383, gate),
            'extra-bias': (inputs + (bias,)*384, bias),
        })
    for name, (before, op) in bad.items():
        # Mark the exact fault site. An earlier failure cannot pass, and
        # a retired bad instruction stops with a different software code.
        code = before + (0x02a00393, store(7, 1, 12), op, store(7, 1, 8), 0x0000006f)
        log = execute(path, bus, code, name, [], FAULT)
        if ('pos=0 layer=42 ' not in log or ' rd_weight=0 ' not in log or
                (bus == 'burst' and ' bursts=0 beats=0 ' not in log)):
            raise ValueError(f'{bus} {name} premature halt or DMA\n{log}')

    # The legal path executes all six routed experts and the shared one.
    # OR the 32 BF16 outputs and status into x7 before publishing a token.
    experts = ((expert_id,) + bases + (launch,))*7
    combine = 0x0033e3b3  # or x7,x7,x3
    outputs = (0x00000393,) + (load_word(3, 1, 14*4), combine)*32
    code = packed + experts + outputs + (STATUS, combine, store(7, 1, 4)) + END
    log = execute(path, bus, code, 'all experts', [0], 0)
    # Routed scales consume one byte per row, shared scales one per
    # 32-row tile on the wide DMA. Compact refetches each shared scale.
    reads = 6*(192+96) + 384+96 if bus == 'axi' else 3
    if (f' rd_weight={reads} ' not in log or
            (bus == 'burst' and ' bursts=42 beats=402 ' not in log)):
        raise ValueError(f'{bus} wrong expert traffic\n{log}')


def relocated(path):
    # Slot 1 contains the last two full beats of the address space.
    # Slot 3 is immediately below it. Give the two slots distinct data.
    top = 1 << 40
    row, scalar = path/'row.bin', path/'scalar.bin'
    row.write_bytes(struct.pack('<32H', *([0x3f80]*32)))
    scalar.write_bytes(struct.pack('<8I', *([0x12345678]*8)))
    (path/'map.cfg').write_bytes(records([(1, top-64, 64), (3, top-96, 32)]))
    (path/'axi.txt').write_text(f'R 65536 code.bin\nW {top-64} {row}\nW {top-96} {scalar}\n')
    code = START + (RESULT, EMIT,
                    0x60000193, store(3, 1, 0), SCALAR, EMIT,  # slot 3
                    0x20000193, store(3, 1, 0), SCALAR, EMIT) + END
    for bus in ('axi', 'burst'):
        log = execute(path, bus, code, 'relocation', [0x42800000, 0x12345678, 0x3f803f80], 0)
        reads = 10 if bus == 'axi' else 2
        if (f' rd_weight={reads} ' not in log or
                (bus == 'burst' and ' bursts=1 beats=2 ' not in log)):
            raise ValueError(f'{bus} wrong relocated traffic\n{log}')

    # Backing files have their own interval checks. Feed an intact map
    # but a broken simulation manifest, before the CPU can issue a fetch.
    invalid = [
        (f'W {top-64} {row}\nW {top-80} {scalar}', 'overlapping AXI weights'),
        (f'W {top-32} {row}', 'bad AXI region'),
        (f'W {top} {scalar}', 'bad AXI region'),
        (f'R {BASE-8} scalar.bin', 'RAM image crosses weight aperture'),
        ('R 65552 scalar.bin\nR 65536 row.bin', 'overlapping AXI RAM'),
        ('R 65536 row.bin\nR 65536 scalar.bin', 'duplicate RAM region'),
    ]
    env = {k:v for k,v in os.environ.items() if not k.startswith('DS_')}
    env['DS_LIMIT'] = '300000'
    for manifest, reason in invalid:
        (path/'axi.txt').write_text(manifest+'\n')
        for binary in ('axi/Vds_soc_axi', 'burst/Vds_soc_burst'):
            result = subprocess.run([ROOT/'build'/binary, path], cwd=ROOT.parent,
                                    env=env, text=True, capture_output=True)
            if result.returncode!=2 or reason not in result.stderr or result.stdout:
                raise ValueError(f'{binary} missed {reason}\n{result.stdout}{result.stderr}')
    print('PASS relocated RV32 dense and scalar reads at 2^40, backing interval errors')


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
                    dense(path, bus, name, delay)
        weights.write_bytes(bytes(1024))
        (path/'map.cfg').write_bytes(b'\x01' + BASE.to_bytes(5, 'big') + (1024).to_bytes(5, 'big'))
        for bus in ('axi', 'burst'):
            moe(path, bus)
        relocated(path)
    print('PASS dense retirement, MoE ordering, descriptor freshness and all seven expert transfers')
