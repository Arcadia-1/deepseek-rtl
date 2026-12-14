"""Matched block-0 controls for line width and firmware instruction encoding."""
import os
from pathlib import Path
import re
import struct
import subprocess
import sys


def text_bytes(name):
    data = Path('build', name+'.elf').read_bytes()
    if data[:6] != b'\x7fELF\x01\x01':
        raise ValueError('expected little-endian ELF32')
    offset = struct.unpack_from('<I', data, 32)[0]
    stride, count, strings = struct.unpack_from('<3H', data, 46)
    sections = [struct.unpack_from('<10I', data, offset+i*stride) for i in range(count)]
    base = sections[strings][4]
    size, = [s[5] for s in sections if data[base+s[0]:base+s[0]+6] == b'.text\0']
    return size


def run(word, im):
    tag = f'line{4 if word else 8}-rv32im{"" if im else "c"}'
    env = dict(os.environ, DS_PROFILE='0', DS_BURST='1',
               DS_WORD_CONTROL=str(int(word)), DS_IM_CONTROL=str(int(im)))
    p = subprocess.run([sys.executable, 'tests/layer0.py'], env=env,
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    Path('build', tag+'.log').write_text(p.stdout)
    print(p.stdout, flush=True)
    p.check_returncode()
    line, = [s for s in p.stdout.splitlines() if s.startswith('AXI cycles=')]
    fields = dict(re.findall(r'(\w+)=(\d+)', line))
    return tuple(int(fields[k]) for k in ('cycles', 'reads', 'writes'))


if __name__ == '__main__':
    im, imc = text_bytes('im-control'), text_bytes('release')
    print(f'.text bytes RV32IM={im} RV32IMC={imc} reduction={1-imc/im:.3%}', flush=True)
    base = run(True, True)
    wider = run(False, True)
    current = run(False, False)
    for label, old, new in [('8B fill', base, wider), ('RVC', wider, current)]:
        print(label, ' '.join(f'{k}={b} reduction={1-b/a:.3%}'
                               for k,a,b in zip(('cycles','reads','writes'), old, new)))
