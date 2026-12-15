"""Exercise matrix setup, field truncation and first-embedding faults at the AXI pins."""
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile

from mmio_soc import BASE, EMIT, END, FAULT, RESULT, ROOT, execute
from rv32 import load_word, store

sys.path.insert(0, str(ROOT/'deploy'))
from image import segments

# Each weight is E4M3 1.0 with exponent scale 127. The CPU pushes 2.0
# directly for dense and the projection DMA fetches 1.0 from work RAM.
SETUP = (
    0x400000b7, 0x00020237, 0x000042b7, 0x10000313,  # x1 MMIO, x4 src, x5 BF16, x6 slot
    0x02a00393, 0x00021437, 0x04000493, 0x02000513,  # x7 mark, x8 dst, x9 scale, x10 K
    0x020005b7, 0x00158593,                           # x11 FP8, one row
)
# A full descriptor may be committed in either order, even when the
# high half or zero offset is identical to the previous row.
FIELDS = {6: 10, 7: 11, 16: 0, 17: 6, 18: 9, 19: 6}
PUSH = store(5, 1, 4*4)
MARK = store(7, 1, 3*4)
UNEXPECTED = (store(7, 1, 2*4), 0x0000006f)
RESULTS = {'dense': 0x42800000, 'projection': 0x42000000}


def program(engine, missing=None, reverse=False):
    ports = reversed(FIELDS) if reverse else FIELDS
    setup = tuple(store(FIELDS[p], 1, p*4) for p in ports if p != missing)
    if engine == 'projection':
        setup += (store(4, 1, 32*4), store(8, 1, 36*4))
        return setup, store(0, 1, 40*4), load_word(3, 8)
    return setup + (PUSH,)*32, store(0, 1, 5*4), RESULT


def run(path, bus, first, second, missing=None, mixed=False):
    code = SETUP
    completed = []
    if first:
        setup, launch, result = program(first)
        code += setup + (launch, result, EMIT)
        completed.append(first)
    setup, launch, result = program(second, missing, reverse=True)
    code += setup + ((PUSH,) if mixed else ()) + (MARK, launch)
    if missing is not None or mixed:
        code += UNEXPECTED
        fault = 0x120 if second == 'dense' else 0x121
    else:
        code += (result, EMIT) + END
        completed.append(second)
        fault = 0

    projections = completed.count('projection')
    name = f'{first} to {second}, missing={missing}, mixed={mixed}'
    log = execute(path, bus, code, name, [RESULTS[x] for x in completed], fault, projections)
    fields = {k: int(v) for k, v in re.findall(r'\b(\w+)=(\d+)', log)}
    # A rejected launch must not fetch even the first source line, scale
    # or matrix beat. Each completed projection reads 16 source lines
    # plus the CPU readback of the invalidated output, and writes one word.
    if ('pos=0 layer=42 ' not in log or fields['rd_work'] != 17*projections or
            fields['wr_work'] != projections or
            fields['rd_weight'] != len(completed)*(5 if bus == 'axi' else 1) or
            (bus != 'axi' and (fields['bursts'] != len(completed) or
                               fields['beats'] != len(completed)))):
        raise ValueError(f'{bus} {name} unexpected DMA or missing fault marker\n{log}')


def sweep(path, bus):
    modes = ('dense', 'projection') if bus in ('prefill', 'stack') else ('dense',)
    for second in modes:
        for first in (None, *modes):
            run(path, bus, first, second)
            for port in FIELDS:
                run(path, bus, first, second, missing=port)
        if second == 'projection':
            run(path, bus, 'dense', second, mixed=True)
    # An older normal store must drain. A bank select with bit 7 set
    # cannot wrap into bank zero and allow the next aperture store.
    code = SETUP + (0x10020637, 0x08000693, MARK, store(7, 4), store(13, 1, 30*4),
                    store(7, 12)) + UNEXPECTED
    log = execute(path, bus, code, 'KV bank overflow', [], FAULT, writes=1)
    if 'pos=0 layer=42 ' not in log or ' wr_work=1 ' not in log or ' rd_weight=0 ' not in log:
        raise ValueError(f'{bus} bank fault crossed a store fence\n{log}')
    # Program slot one and jump into a backed scalar page. The older
    # work store still has to retire before the instruction fault.
    code = SETUP + (0x20000193,store(3,1),0x800001b7,MARK,store(7,4),
                    0x00018067) + UNEXPECTED
    log = execute(path, bus, code, 'scalar instruction fetch', [], FAULT, writes=1)
    if 'pos=0 layer=42 ' not in log or ' wr_work=1 ' not in log or ' rd_weight=0 ' not in log:
        raise ValueError(f'{bus} scalar instruction issued a read or lost the fence\n{log}')
    print('PASS matrix setup, stale halves, ordered handoff and traffic', bus, flush=True)


def embedding_fault(path, bus):
    # Use the production firmware and the real embedding descriptor ABI.
    # Map two consecutive slots without backing bytes. A carry into
    # the next slot must fail before it can reach a valid translation.
    tiled = bus in ('prefill', 'stack')
    elf = ROOT/'build'/('prefill.elf' if tiled else 'release.elf')
    top = 'Vds_soc_axi' if bus == 'axi' else 'Vds_soc_burst'
    lines = [f'R {0x04000000} embedding.bin', f'R {0x05800000} prompt.bin']
    (path/'map.cfg').write_bytes(b''.join(
        bytes([i])+(BASE+96*(i-1)).to_bytes(5,'big')+(96).to_bytes(5,'big')
        for i in (1,2)))
    for name, addr, data in segments(elf):
        (path/name).write_bytes(data)
        lines.append(f'R {addr} {name}')
    (path/'axi.txt').write_text('\n'.join(lines)+'\n')
    env = {k: v for k, v in os.environ.items() if not k.startswith('DS_')}
    env.update(DS_LIMIT='300000', DS_TEST_RESTART='1')
    slot, row = 1 << 40, 2*5120
    cases = [
        (slot,0,0x303), (slot+2,0,0x303), (slot+1,0,FAULT),
        (slot+96,0,0x301), (3*slot,0,0x301),
        (0,0,FAULT), (64*slot,0,FAULT),
        (slot-row,1,FAULT), (2*slot-row,1,FAULT),
        (2*slot-row+2,0,FAULT), ((1 << 64)-row,1,FAULT),
        *((slot | (1 << bit),0,FAULT) for bit in (48,62,63)),
    ]
    for pointer,token,status in cases:
        (path/'prompt.bin').write_bytes(struct.pack('<4I', 1, 1, 5120, token))
        (path/'embedding.bin').write_bytes(struct.pack('<QQ', pointer, 0))
        proc = subprocess.run([ROOT/'build'/bus/top, path], cwd=ROOT.parent, env=env,
                              text=True, capture_output=True)
        no_read = status != 0x303
        log = proc.stderr
        missing = f'DECERR address={BASE} weight_reads=0'
        if (proc.returncode != 1 or proc.stdout or
                f'tokens=0 halted=1 status={status} trap=0' not in log or
                f' rd_weight={0 if no_read else 1} ' not in log or
                (bus != 'axi' and ' bursts=0 beats=0 ' not in log) or
                ('DECERR' in log if no_read else missing not in log)):
            raise ValueError(f'{bus} embedding {pointer:#x} token {token}\n{proc.stdout}\n{log}')
    print('PASS malformed scalar pages, spans, alignment and legal DECERR', bus, len(cases), flush=True)


if __name__ == '__main__':
    if not sys.argv[1:]:
        raise SystemExit('specify at least one AXI configuration')
    with tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parents[1]/'build') as tmp:
        path = Path(tmp)
        weights = path/'weights.bin'
        weights.write_bytes(bytes([0x38])*32 + bytes(32) + bytes([127]) + bytes(31))
        (path/'source.bin').write_bytes(struct.pack('<32f', *([1.0]*32)))
        (path/'axi.txt').write_text(f'R 65536 code.bin\nR 131072 source.bin\nW {BASE} {weights}\n')
        (path/'map.cfg').write_bytes(b'\x01' + BASE.to_bytes(5, 'big') + (96).to_bytes(5, 'big'))
        for bus in sys.argv[1:]:
            sweep(path, bus)
        for bus in sys.argv[1:]:
            embedding_fault(path, bus)
