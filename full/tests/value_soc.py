"""Drive a full-width value head from PicoRV32 and inspect only AXI and token pins."""
import os
from pathlib import Path
import re
import struct
import subprocess
import tempfile

import numpy as np
from rv32 import load_word, store

ROOT = Path(__file__).resolve().parents[1]
D = 512
LIST = 0x20000
DEST = 0x3a004
SOURCES = (0x24004, 0x27000, 0x2b004)
POISON = 0x7fc0ffff
LEFT, RIGHT = 0x01234567, 0x76543210


def words(data):
    return struct.pack(f'<{len(data)}I', *data)


def program(slots, denominator):
    # Touch both edge lines before the launch. DMA must invalidate them
    # while preserving both neighbours of the unaligned output vector.
    emit = store(3, 1, 4)
    command = (slots << 18) | (1 << 17)
    code = [
        0x400000b7, LIST | 0x137, (DEST & ~4095) | 0x237, 0x00420213,  # x1, x2, x4
        load_word(3, 4), emit, load_word(3, 4, 2044), emit,
    ]
    if denominator is not None:
        # Load all 32 bits. ADDI sign extends its 12-bit immediate.
        d = struct.unpack('<I', struct.pack('<f', denominator))[0]
        code.extend((((d + 2048) & ~4095) | 0x2b7, ((d & 4095) << 20) | 0x28293,
                     store(5, 1, 41*4)))
        command |= 1 << 28
    code.extend((
        store(2, 1, 42*4), store(4, 1, 43*4),
        command | 0x2b7, 0x20028293, store(5, 1, 44*4),  # x5 = command | 512
        load_word(3, 4, -4), emit,
    ))
    for j in range(D):
        code.extend((load_word(3, 4, 4*j), emit))
    code.extend((0x00420213, load_word(3, 4, 2044), emit, store(0, 1, 8), 0x0000006f))
    return words(code)


def image(path, slots, normalize):
    lines = []

    def add(addr, name, blob):
        (path/name).write_bytes(blob)
        lines.append(f'R {addr} {name}')

    add(DEST-4, 'out', words([LEFT, *([POISON]*D), RIGHT]))
    rng = np.random.default_rng(1214)
    vectors = rng.integers(-127, 128, (3, D)).astype('<f4')
    vectors[:, 0] = [2**24, 1, -(2**24)]  # detect reassociation
    vectors[:, 1] = -0.0
    vectors[:, 2] = np.float32(2.0**-133)
    for i, addr in enumerate(SOURCES):
        add(addr-4, f'v{i}', words([POISON])+vectors[i].tobytes()+words([POISON]))

    descriptors = bytearray()
    result = np.zeros(D, dtype='<f4')
    denominator = np.float32(0.6234567)  # sink only contributes to the denominator
    dma_reads = slots  # one descriptor per slot
    for i in range(slots):
        k = i if i<3 else int(rng.integers(3))
        p = np.float32(1 if i<3 else rng.integers(257)/256)
        denominator += p
        descriptors.extend(struct.pack('<If', SOURCES[k], p))
        dma_reads += D//2 + int(bool(SOURCES[k] & 4))
        # Separate binary32 operations and the original slot order.
        product = np.multiply(vectors[k], p, dtype=np.float32)
        np.add(result, product, out=result)
    add(LIST, 'slots', descriptors)
    add(0x10000, 'code', program(slots, denominator if normalize else None))
    if normalize:
        u = np.divide(result, denominator, dtype=np.float32).view('<u4')
        u = (u + 32767 + ((u >> 16) & 1)) & 0xffff0000
    else:
        u = result.view('<u4')
    (path/'axi.txt').write_text('\n'.join(lines)+'\n')
    (path/'map.cfg').write_bytes(bytes([1,8,0,0,0,0,0,0,0,0,32]))
    return [POISON, POISON, LEFT, *u.tolist(), RIGHT], dma_reads


def run(path, target, slots, normalize):
    expected, dma_reads = image(path, slots, normalize)
    env = {k: v for k, v in os.environ.items() if not k.startswith('DS_')}
    env.update(DS_LIMIT='30000000', DS_TEST_RESTART='1')
    proc = subprocess.run([ROOT/'build'/target/'Vds_soc_burst', path],
                          cwd=ROOT.parent, env=env, capture_output=True, text=True)
    print(target, slots, proc.stderr, flush=True)
    proc.check_returncode()
    got = [int(x) for x in re.findall(r'^TOKEN (\d+)$', proc.stdout, re.M)]
    if got != expected:
        first = next((i for i,(a,b) in enumerate(zip(got,expected)) if a!=b),
                     min(len(got),len(expected)))
        raise ValueError(f'{target} {slots} slots: first output mismatch at {first}')
    fields = {k:int(v) for k,v in re.findall(r'\b(\w+)=(\d+)', proc.stderr)}
    if (fields['wr_work']!=D or fields['writes']!=D or fields['bursts'] or
            fields['beats'] or fields['rd_weight'] or fields['rd_stack'] or
            not dma_reads <= fields['rd_work'] <= dma_reads + len(expected)):
        raise ValueError('unexpected value DMA or CPU traffic')
    print('PASS value head', target, 'slots', slots, 'normalized', normalize, 'cycles', fields['cycles'],
          'DMA reads', dma_reads, 'external writes', fields['writes'], flush=True)
    return fields['rd_work']


if __name__=='__main__':
    with tempfile.TemporaryDirectory(dir=ROOT/'build') as directory:
        for target in ('prefill','stack'):
            for slots in (1,3,129,640):
                raw_reads = run(Path(directory), target, slots, False)
                if run(Path(directory), target, slots, True) != raw_reads:
                    raise ValueError('normalization changed work RAM reads')
