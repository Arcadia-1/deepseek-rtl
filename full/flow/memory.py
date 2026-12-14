"""Audit and export per-instance SRAM/ROM requirements from the real hierarchy."""
import csv
import hashlib
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BUILD = ROOT / 'full/build'


def inventory(modules, kind, path):
    mod = modules[kind]
    name = mod['attributes'].get('hdlname', kind)
    if name in ('ds_sram_dp', 'ds_sram_sp', 'ds_rf', 'ds_rom'):
        params = mod['parameter_default_values']
        depth, width = int(params['Depth'], 2), int(params['Width'], 2)
        if len(mod['ports']['rd']['bits']) != width:
            raise ValueError(f'{path}: data port width')
        file = params.get('File', '')
        digest = ''
        if name == 'ds_rom':
            data = (ROOT / file).read_bytes()
            words = data.split()
            if len(words) != depth or any(not 0 <= int(w, 16) < 2**width for w in words):
                raise ValueError(f'{path}: ROM shape or coefficient overflow')
            digest = hashlib.sha256(data).hexdigest()
        yield dict(instance=path, wrapper=name, depth=depth, width=width,
                   bits=width*depth, ports={'ds_rom':'1R', 'ds_sram_sp':'1RW',
                   'ds_rf':'RF 1R1W', 'ds_sram_dp':'1R1W'}[name],
                   write_granularity=int(params['WordBits'], 2) if name=='ds_sram_sp' else (0 if file else width),
                   read_clocks=1, init_file=file, file_sha256=digest)
        return
    # The vendored CPU is independent of the application memory wrappers.
    if name != 'picorv32':
        for mem, spec in mod.get('memories', {}).items():
            if spec['size']*spec['width'] > 1024:
                raise ValueError(f'{path}.{mem}: unwrapped application memory')
    for inst, cell in sorted(mod['cells'].items()):
        if cell['type'] in modules:
            yield from inventory(modules, cell['type'], f'{path}.{inst}')


if __name__ == '__main__':
    modules = json.loads((BUILD/'hierarchy.json').read_text())['modules']
    top = 'ds_soc_burst'
    rows = list(inventory(modules, top, top))
    if sum(row['wrapper'] == 'ds_rom' for row in rows) != 2:
        raise ValueError('expected both coefficient tables')
    macros = [r for r in rows if r['wrapper'].startswith('ds_sram_')]
    if len(macros)>12 or 2*sum(r['ports']=='1RW' for r in macros)<=len(macros):
        raise ValueError('expected at most 12 SRAMs, predominantly 1RW')
    banks = [r for r in macros if r['instance'].endswith('.vector_bank')]
    if len(banks)!=4 or any((r['depth'],r['width'],r['write_granularity'])!=(1024,128,16) for r in banks):
        raise ValueError('expected four masked vector banks')
    with Path(__file__).with_name('memories.csv').open() as manifest:
        expected = list(csv.DictReader(manifest))
    actual = [{k: str(v) for k,v in r.items()} for r in rows]
    with (BUILD/'memories.csv').open('w') as f:
        writer = csv.DictWriter(f, fieldnames=rows[0], lineterminator='\n')
        writer.writeheader()
        writer.writerows(rows)
    if actual != expected:
        raise ValueError('hierarchy differs from flow/memories.csv, inspect build/memories.csv')
    for kind in ('ds_sram_dp', 'ds_sram_sp', 'ds_rf', 'ds_rom'):
        bits = [row['bits'] for row in rows if row['wrapper'] == kind]
        print(f'{kind}: {len(bits)} instances, {sum(bits):,} logical bits')
