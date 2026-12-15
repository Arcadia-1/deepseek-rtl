"""Exercise native gate retry through the RV32 firmware and external AXI pins."""
import argparse
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile

from mmio_soc import BASE, FAULT, ROOT, execute
from rv32 import load_word, store

sys.path.insert(0, str(ROOT/'deploy'))
from image import segments
from physical import records


def image(work, ram, weights):
    shard = work/'weights.bin'
    shard.write_bytes(weights)
    (work/'map.cfg').write_bytes(records([(1, BASE, len(weights))]))
    rows = [f'R {addr} {name}' for name, addr, _ in ram]
    rows.append(f'W {BASE} {shard}')
    (work/'axi.txt').write_text('\n'.join(rows)+'\n')
    for name, _, data in ram:
        (work/name).write_bytes(data)


def traffic(bus, log, lite, bursts, beats):
    if (f' rd_weight={lite} ' not in log or 'DECERR' in log or
            (bus != 'axi' and f' bursts={bursts} beats={beats} ' not in log)):
        raise ValueError(f'{bus} unexpected weight traffic\n{log}')


def fences(work, bus):
    # H=F=32. All gate rows give exactly 40. x5=BF16(1), x6=slot 1 high.
    image(work, [('code.bin', 65536, b'')], struct.pack('<H', 0x3fa0)*(384*32))
    code = (0x400000b7, 0x10100293, store(5, 1, 9*4), 0x10000313,
            0x000042b7, 0xf8028293) + (store(5, 1, 10*4),)*32
    row = (store(0, 1, 16*4), store(6, 1, 17*4), store(0, 1, 11*4))
    code += row*384 if bus == 'axi' else (store(0, 1, 31*4),)*384 + row
    # Expose both the retry word and sticky status on the progress pins.
    # Leave status 16 in x3 and load the independent software stop code 42 into x7.
    code += (load_word(3, 1, 12*4), store(3, 1, 12),
             load_word(3, 1, 15*4), store(3, 1, 12), 0x02a00393)
    cases = {
        'token': (store(3, 1, 4), FAULT),
        'clean-stop': (store(0, 1, 8), FAULT),
        'duplicate-id': (load_word(3, 1, 12*4), FAULT),
        'result': (load_word(3, 1, 14*4), FAULT),
        'expert-start': (store(0, 1, 13*4), 0x101),
        'software-error': (store(7, 1, 8), 42),
    }
    for name, arg in [('native', 0x101), ('wrong-h', 0x10102), ('wrong-f', 0x10201)]:
        load = ((arg & 0xfffff000) | 0x2b7, ((arg & 4095) << 20) | 0x28293)
        cases[name] = (load + (store(5, 1, 9*4),), FAULT)
    for name, (ops, status) in cases.items():
        probe = ops if isinstance(ops, tuple) else (ops,)
        # If an instruction retires unexpectedly, report x6 (256).
        log = execute(work, bus, code + probe + (store(6, 1, 8), 0x0000006f),
                      name, [], status)
        if re.findall(r'^pos=(\d+) layer=(\d+) ', log, re.M)[-2:] != [('1','255'), ('0','16')]:
            raise ValueError(f'{bus} {name} missing retry/status\n{log}')
        traffic(bus, log, 3072 if bus == 'axi' else 0, 48, 768)
    print('PASS', bus, len(cases), 'retry fences, no expert traffic')


def firmware(work, bus, name, row_word, attempts, direct=False, bad_scale=False):
    # Layer 0 has 23 tensors before the gate, after three global tensors.
    # Leave all but the expected top six and shared expert unmapped.
    descriptors = bytearray((28+385*3)*16)
    weights = bytearray()

    def append(data):
        weights.extend(bytes(-len(weights) % 512))
        ptr = (1 << 40) + len(weights)
        weights.extend(data)
        return ptr

    def tensor(index, pointer, scale=0):
        struct.pack_into('<QQ', descriptors, 16*index, pointer, scale)

    # Only the last row is nonzero. Its last MAC can set the range flag.
    tensor(26, append(bytes(383*64) + struct.pack('<H', row_word)*32))
    tensor(27, append(bytes(384*4)))
    zero = append(bytes(512))
    scale = append(bytes([127])*32)
    for expert in (0, 1, 2, 3, 4, 383):
        for mat in range(3):
            tensor(28+3*expert+mat, zero, scale)

    # Only the shared identity matrices contribute. A direct-bypass input
    # of 32 uses 1/32 scales on W1 and W3 to yield the same unit vectors.
    # SiLU(1) rounds to 0.75 after BF16 then block E4M3 quantization.
    identity = append(bytes(0x38 if i % 33 == 0 else 0 for i in range(1024)))
    small = append(bytes([122])*32)
    for mat in range(3):
        exponent = small if direct and mat < 2 else scale
        if bad_scale and mat == 2:
            exponent = append(bytes([255])*32)
        tensor(28+3*384+mat, identity, exponent)
    ram = list(segments(ROOT/'build/small-moe-probe.elf'))
    ram += [('model.bin', 0x04000000, descriptors),
            ('x.bin', 0x05400000, struct.pack('<f', 32.0 if direct else 1.0)*32),
            ('prompt.bin', 0x05800000, struct.pack('<4I', 1, 1, 32, 0))]
    image(work, ram, weights)
    top = 'Vds_soc_axi' if bus == 'axi' else 'Vds_soc_burst'
    env = {k: v for k, v in os.environ.items() if not k.startswith('DS_')}
    env.update(DS_LIMIT='10000000', DS_PROFILE='1')
    result = subprocess.run([ROOT/'build'/bus/top, work], cwd=ROOT.parent,
                            env=env, text=True, capture_output=True)
    words = [int(v) for v in re.findall(r'^TOKEN (\d+)$', result.stdout, re.M)]
    expected = [] if bad_scale else [0x3f40]*32
    # UE8M0 255 is reserved and its sum with the hidden scale exceeds 259.
    status = 0x106 if bad_scale else 0
    log = result.stderr
    if (result.returncode != int(bad_scale) or words != expected or
            f' tokens={len(expected)} halted=1 status={status} trap=0' not in log):
        raise ValueError(f'{bus} {name}\n{result.stdout}\n{log}')

    # Each attempt reads 384 biases and a 24 KiB gate. Only one expert
    # sequence is allowed, even on a subsequent arithmetic error.
    compact = bus == 'axi'
    lite = attempts*(384 + (3072 if compact else 0)) + (2208 if compact else 3)
    traffic(bus, log, lite, attempts*48+42, attempts*768+402)
    print('PASS', bus, name, 'gate passes', attempts, 'expert sequences 1',
          re.search(r'^AXI cycles=\d+', log, re.M)[0])


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--tops', nargs='+', choices=['axi', 'burst', 'prefill', 'stack'],
                        default=['axi', 'burst'])
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir=ROOT/'build') as directory:
        work = Path(directory)
        for bus in args.tops:
            fences(work, bus)
            firmware(work, bus, 'native 39.75', 0x3f9f, 1)
            firmware(work, bus, 'last-row 40', 0x3fa0, 2)
            firmware(work, bus, 'direct bypass 40', 0x3d20, 1, direct=True)
            firmware(work, bus, 'bad W2 scale after retry', 0x3fa0, 2, bad_scale=True)
