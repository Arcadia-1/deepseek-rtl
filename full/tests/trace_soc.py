"""Run short CPU programs through real memory pins, without model weights."""
import os
from pathlib import Path
import struct
import subprocess
import tempfile

from rv32 import store

ROOT = Path(__file__).resolve().parents[1]


def control(port, value):
    # ADDI x5,x0,value and SW x5,port*4(x1).
    return (value << 20 | 0x293, store(5, 1, 4*port))


def program(fault):
    # x1 MMIO, x2 logit scratch, x3 FP32 1.0, x4 KV bank aperture.
    code = [0x400000b7, 0x05400137, 0x3f8001b7, 0x10000237]
    for pos in range(2):
        # A one-position prompt creates only source 3. The decode input
        # completes a pair for each other source and extends source 3.
        for src in (range(4) if pos else (3,)):
            idx = pos if src==3 else 0
            code.extend(control(3, (pos<<8) | (2+6*src)))
            code.extend(control(30, 16+2*src))
            code.append((1+16*src+idx)<<20 | 0x293)
            for j in range(10):
                if pos and src==3 and j==9 and fault=='kv':
                    continue
                code.append(store(5, 4, 512*idx + 4*j))
        code.extend(control(3, (pos<<8) | 39))
        for j in range(64):
            # The omitted byte would be zero in BOTH predictions. A
            # numerical comparator alone would accept the stale result.
            if pos and j==63 and fault=='word':
                continue
            width = 1 if pos and j==63 and fault=='half' else 2
            code.append(store(3 if j==3+pos else 0, 2, 4*j, width))
        code.extend(control(1, 3+pos))
    code.extend((store(0, 1, 8), 0x0000006f))
    return struct.pack(f'<{len(code)}I', *code)


def run(path, axi, fault):
    (path/'code.bin').write_bytes(program(fault))
    binary = 'prefill/Vds_soc_burst' if axi else 'obj/Vds_soc'
    env = {k:v for k,v in os.environ.items() if not k.startswith('DS_')}
    env.update(DS_LIMIT='200000', DS_STALL='1', DS_LOGITS='64')
    result = subprocess.run([ROOT/'build'/binary, path], cwd=ROOT.parent, env=env,
                            capture_output=True, text=True)
    if fault:
        reason = ('incomplete compressed prefix at token' if fault=='kv'
                  else 'incomplete logit writes at word 63')
        if result.returncode!=2 or reason not in result.stderr or result.stdout!='TOKEN 3\n':
            raise ValueError(f'{binary} {fault} missed error\n{result.stdout}{result.stderr}')
        return
    if result.returncode or result.stdout!='TOKEN 3\nTOKEN 4\n':
        raise ValueError(f'{binary} valid program failed\n{result.stdout}{result.stderr}')
    expected = [float(j==3+pos) for pos in range(2) for j in range(64)]
    if (path/'logits.f32').read_bytes()!=struct.pack('<128f', *expected):
        raise ValueError('wrong captured logits')
    if axi:
        records = b''.join(struct.pack('<I', v)*10 + bytes(472) for v in (49,1,17,33,50))
        if (path/'prefix.bin').read_bytes()!=records:
            raise ValueError('wrong compressed append order or padding')


if __name__=='__main__':
    with tempfile.TemporaryDirectory(dir=ROOT/'build') as temporary:
        path = Path(temporary)
        (path/'prompt.bin').write_bytes(struct.pack('<4I', 1, 2, 32, 3))
        for name in ('memory.txt','axi.txt'):
            (path/name).write_text('R 65536 code.bin\nR 92274688 prompt.bin\n')
        (path/'map.cfg').write_bytes(bytes([1,8,0,0,0,0,0,0,0,0,32]))
        for axi in (False,True):
            for fault in (None,'word','half'):
                run(path,axi,fault)
        run(path,True,'kv')
    print('PASS RV32 RAM and AXI fresh logits, stale word, missing bytes and decode KV')
