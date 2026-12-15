"""Exercise real PicoRV32 store look-ahead and write-through at the AXI pins."""
import os
from pathlib import Path
import re
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
# The instruction stream never maps to the data rows. Emit both loaded words
# through the token port, evict with a 16 KiB alias and repeat from memory.
LOAD_AND_EMIT = (
    0x00012283,  # lw x5,0(x2)
    0x00412303,  # lw x6,4(x2)
    0x0050a223,  # sw x5,4(x1)
    0x0060a223,  # sw x6,4(x1)
)
CODE = (
    0x400000b7,  # lui x1,0x40000
    0x18000113,  # addi x2,x0,0x180
    0x12100193,  # addi x3,x0,0x121
    0x00312023,  # sw x3,0(x2)
    0x23400213,  # addi x4,x0,0x234
    0x00412223,  # sw x4,4(x2)
    0x003102a3,  # sb x3,5(x2)
    *LOAD_AND_EMIT,
    0x000043b7,  # lui x7,4
    0x1803a403,  # lw x8,0x180(x7)
    0x1843a483,  # lw x9,0x184(x7)
    *LOAD_AND_EMIT,
    0x0000a423,  # sw x0,8(x1)
    0x0000006f,  # j .
)


def run(image, name, refills):
    top = 'Vds_soc_axi' if name == 'axi' else 'Vds_soc_burst'
    env = dict(os.environ, DS_LIMIT='50000', DS_PROFILE='0')
    env.pop('DS_LOGITS', None)
    result = subprocess.run([ROOT/'build'/name/top, image], cwd=ROOT.parent,
                            env=env, text=True, capture_output=True)
    print(name, result.stdout, result.stderr, flush=True)
    result.check_returncode()
    tokens = [int(v) for v in re.findall(r'^TOKEN (\d+)$', result.stdout, re.M)]
    if tokens != [0x121, 0x2134]*2:
        raise ValueError(f'{name} wrong CPU or RAM data {tokens}')
    activity, = [line for line in result.stderr.splitlines() if line.startswith('LITE ')]
    counts = {k:int(v) for k,v in re.findall(r'(\w+)=(\d+)', activity)}
    if counts['rd_fetch'] == 0 or counts['rd_other'] != refills or counts['wr_other'] != 3:
        raise ValueError(f'{name} unexpected refills or stores {activity}')
    if any(v for k,v in counts.items() if k not in ('rd_fetch','rd_other','wr_other')):
        raise ValueError(f'{name} unexpected address class {activity}')


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(dir=ROOT/'build') as directory:
        path = Path(directory)
        (path/'code.bin').write_bytes(struct.pack(f'<{len(CODE)}I', *CODE))
        (path/'axi.txt').write_text('R 65536 code.bin\n')
        (path/'map.cfg').write_bytes(bytes([1,8,0,0,0,0,0,0,0,0,32]))
        # Merge only refills the alias and original line. Discard also misses
        # on the first read. The single-word cache refills the partial store
        # and both words of each alias in separate transactions.
        for target, reads in [('axi',2), ('burst',2), ('burst-discard',3), ('burst-word',5)]:
            run(path, target, reads)
    print('PASS CPU stores, byte merge, eviction, refill and external transaction counts')
