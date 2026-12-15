"""Capture committed layer outputs from an existing burst image on simhost."""
import argparse
import os
from pathlib import Path
import subprocess

from image import ROOT, elf_symbols, segments
from traces import finish, prompt

BINARY = ROOT/'build/prefill/Vds_soc_burst'


def layout(image, tiled):
    ids,_,width,vocab = prompt(image/'prompt.bin')
    if width==32:
        variant = 'window' if len(ids)>64 else 'small'
        if tiled:
            variant += '-prefill'
    else:
        variant = 'prefill' if tiled else 'release'
    symbols = 'symbols' if variant=='release' else variant+'-symbols'
    firmware = ROOT/'build'/f'{variant}.elf'
    elf = ROOT/'build'/f'{symbols}.elf'
    loads = list(segments(firmware))
    if not loads or loads!=list(segments(elf)):
        raise ValueError('symbol ELF differs from firmware load segments')

    # Check the bytes and actual simulator addresses, not just filenames.
    expected = {addr:(name,data) for name,addr,data in loads}
    expected[0x05800000] = ('prompt.bin',(image/'prompt.bin').read_bytes())
    spans = []
    for line in (image/'axi.txt').read_text().splitlines():
        kind,key,name = line.split(maxsplit=2)
        if kind!='R':
            continue
        path = image/name
        addr = int(key)
        end = addr+path.stat().st_size
        if addr<0 or end>1<<30 or any(a<end and addr<b for a,b in spans):
            raise ValueError('invalid or overlapping RAM segments')
        spans.append((addr,end))
        if addr in expected and expected.pop(addr)!=(name,path.read_bytes()):
            raise ValueError(f'wrong image data at {addr:#x}')
    if expected:
        raise ValueError('incomplete firmware or prompt mapping')

    # streams is the first field of each TokenContext. The linker gives
    # the entire array size including any padding between contexts.
    key = 'context' if tiled else 'residual'
    base,size = elf_symbols(elf,[key])[key]
    if tiled:
        if size%4 or size//4<16*width:
            raise ValueError('bad four-position context layout')
        stride = size//4
    else:
        if size!=16*width:
            raise ValueError('bad serial residual layout')
        stride = 0
    if base&3 or stride&3 or base<65536 or base+size>0x03e00000:
        raise ValueError('invalid trace buffer')
    return dict(DS_PROFILE='1',DS_LOGITS=str(vocab),DS_TRACE_LAYOUT=f'{base} {stride}')


def capture(image,tiled):
    env = dict(os.environ, **layout(image,tiled))
    for name in ('tokens.log','axi.log','logits.f32','residuals.f32','prefix.bin','trace.json'):
        if (image/name).exists():
            raise FileExistsError(f'use a fresh image, found {image/name}')
    with (image/'tokens.log').open('x') as tokens, (image/'axi.log').open('x') as log:
        subprocess.run([BINARY,image],cwd=ROOT.parent,env=env,check=True,stdout=tokens,stderr=log)
    trace = finish(image,'rtl-tiled' if tiled else 'rtl-serial')
    print(f'Captured {len(trace.tokens)} predictions in {image}')


if __name__=='__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('image',type=Path)
    parser.add_argument('--prefill', action='store_true', help='image contains four-position firmware')
    args = parser.parse_args()
    capture(args.image.resolve(),args.prefill)
