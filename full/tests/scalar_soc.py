"""Interleaved scalar reads on the real RV32 and both AXI interfaces."""
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT/'deploy'))
from image import segments
from physical import records


def image(path, byte_lane, half_lane, exhaust):
    # Each span starts shortly before a different boundary. Only the
    # referenced lines have backing bytes, with poison in unused lanes.
    streams = [
        (1, 1 << 35, 1 << 31, byte_lane, 1, [(i*53+7) & 255 for i in range(33)]),
        (37, 1 << 36, 1 << 32, half_lane, 2, [0x8000,1]+[0xbf80+i for i in range(31)]),
        (63, 1 << 37, 1 << 36, 0, 4, [0x80000000,1]+[0x3f800001+i for i in range(31)]),
    ]
    lines = ['R 67108864 descriptors.bin','R 92274688 prompt.bin']
    desc = bytearray()
    cfg = []
    reads = 0
    for slot, physical, boundary, lane, width, values in streams:
        offset = boundary-16
        desc.extend(struct.pack('<QQ', (slot << 40)+lane, offset))
        data = b''.join(v.to_bytes(width,'little') for v in values)
        reads += (lane+len(data)+3)//4
        blob = b'\xff'*lane + data
        blob += b'\xff'*(-len(blob)%8)
        cfg.append((slot,physical,offset+len(blob)))
        file = path/f'weights-{slot}'
        file.write_bytes(blob)
        lines.append(f'W {physical+offset} {file}')
    for name,addr,data in segments(ROOT/'build/scalar-probe.elf'):
        (path/name).write_bytes(data)
        lines.append(f'R {addr} {name}')
    (path/'descriptors.bin').write_bytes(desc)
    (path/'map.cfg').write_bytes(records(cfg))
    (path/'prompt.bin').write_bytes(struct.pack('<4I',1,1,5120,int(exhaust)))
    (path/'axi.txt').write_text('\n'.join(lines)+'\n')
    expected = []
    for byte,half,word in zip(*(s[-1] for s in streams)):
        expected.extend((byte,half << 16,word))
    return expected,reads


def run(path,bus,byte_lane,half_lane,exhaust):
    expected,reads = image(path,byte_lane,half_lane,exhaust)
    env = {k:v for k,v in os.environ.items() if not k.startswith('DS_')}
    env.update(DS_LIMIT='300000',DS_TEST_RESTART='1')
    binary = 'Vds_soc_axi' if bus=='axi' else 'Vds_soc_burst'
    p = subprocess.run([ROOT/'build'/bus/binary,path],cwd=ROOT.parent,env=env,
                       text=True,capture_output=True)
    actual = [int(v) for v in re.findall(r'^TOKEN (\d+)$',p.stdout,re.M)]
    status = 0x126 if exhaust else 0
    if (p.returncode!=int(exhaust) or actual!=expected or
            f'tokens=99 halted=1 status={status} trap=0' not in p.stderr or
            f' rd_weight={reads} ' not in p.stderr or 'DECERR' in p.stderr or
            (bus!='axi' and ' bursts=0 beats=0 ' not in p.stderr)):
        raise ValueError(f'{bus} lanes {byte_lane}/{half_lane} exhaust {exhaust}\n'
                         f'{p.stdout}\n{p.stderr}')
    print('PASS scalar streams',bus,byte_lane,half_lane,'reads',reads,'exhaust',exhaust,flush=True)


if __name__=='__main__':
    if not sys.argv[1:]:
        raise SystemExit('specify one or more AXI configurations')
    with tempfile.TemporaryDirectory(dir=ROOT/'build') as directory:
        for target in sys.argv[1:]:
            for byte_lane in range(4):
                for half_lane in (0,2):
                    run(Path(directory),target,byte_lane,half_lane,False)
            run(Path(directory),target,3,2,True)
