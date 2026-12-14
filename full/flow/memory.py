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
    if name in ('ds_sram_dp', 'ds_rom'):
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
                   bits=width*depth, ports='1R' if file else '1R1W',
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
    with (BUILD/'memories.csv').open('w') as f:
        writer = csv.DictWriter(f, fieldnames=rows[0], lineterminator='\n')
        writer.writeheader()
        writer.writerows(rows)
    for kind in ('ds_sram_dp', 'ds_rom'):
        bits = [row['bits'] for row in rows if row['wrapper'] == kind]
        print(f'{kind}: {len(bits)} instances, {sum(bits):,} logical bits')
