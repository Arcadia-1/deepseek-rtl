"""Audit and export per-instance SRAM/ROM requirements from the real hierarchy."""
import argparse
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
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--prefill', action='store_true')
    parser.add_argument('--stack', action='store_true', help='audit the tiled top with private stack SRAM')
    args = parser.parse_args()
    prefill = args.prefill or args.stack
    prefix = 'stack-' if args.stack else 'prefill-' if prefill else ''
    modules = json.loads((BUILD/(prefix+'hierarchy.json')).read_text())['modules']
    top = 'ds_soc_burst'
    rows = list(inventory(modules, top, top))
    if sum(row['wrapper'] == 'ds_rom' for row in rows) != 2:
        raise ValueError('expected both coefficient tables')
    macros = [r for r in rows if r['wrapper'].startswith('ds_sram_')]
    count = 29 if args.stack else 28 if prefill else 12
    if len(macros)!=count or 2*sum(r['ports']=='1RW' for r in macros)<=len(macros):
        raise ValueError(f'unexpected SRAM count, expected {count}, predominantly 1RW')
    banks = [r for r in macros if r['instance'].endswith('.vector_bank') and '.dense.' in r['instance']]
    if len(banks)!=4 or any((r['depth'],r['width'],r['write_granularity'])!=(1024,128,16) for r in banks):
        raise ValueError('expected four masked vector banks')
    with Path(__file__).with_name('memories.csv').open() as manifest:
        expected = list(csv.DictReader(manifest))
    if args.stack:
        expected.append(dict(instance=f'{top}.core.private_stack.ram.words',
                             wrapper='ds_sram_sp', depth='2048', width='32', bits='65536',
                             ports='1RW', write_granularity='8', read_clocks='1',
                             init_file='', file_sha256=''))
    if prefill:
        expected.append(dict(instance=f'{top}.core.prefill.value_sums',
                             wrapper='ds_sram_dp', depth='512', width='32', bits='16384',
                             ports='1R1W', write_granularity='32', read_clocks='1',
                             init_file='', file_sha256=''))
        # A shared ping-pong activation quantizer feeds every slot.
        expected.append(dict(instance=f'{top}.core.prefill.controller.quantizer.samples',
                             wrapper='ds_rf', depth='64', width='16', bits='1024',
                             ports='RF 1R1W', write_granularity='16', read_clocks='1',
                             init_file='', file_sha256=''))
        for slot in range(1, 4):
            stem = f'{top}.core.prefill.controller.companion[{slot}].dot.'
            for bank in range(5):
                scale = bank == 4
                path = 'scale_bank' if scale else f'bank[{bank}].vector_bank'
                width = 8 if scale else 128
                expected.append(dict(instance=stem+path, wrapper='ds_sram_sp', depth='256',
                                     width=str(width), bits=str(width*256), ports='1RW',
                                     write_granularity='8' if scale else '16', read_clocks='1',
                                     init_file='', file_sha256=''))
        expected.sort(key=lambda r: r['instance'])
        rows.sort(key=lambda r: r['instance'])
    actual = [{k: str(v) for k,v in r.items()} for r in rows]
    output = BUILD/(prefix+'memories.csv')
    with output.open('w') as f:
        writer = csv.DictWriter(f, fieldnames=rows[0], lineterminator='\n')
        writer.writeheader()
        writer.writerows(rows)
    if actual != expected:
        raise ValueError(f'hierarchy differs from required inventory, inspect {output}')
    for kind in ('ds_sram_dp', 'ds_sram_sp', 'ds_rf', 'ds_rom'):
        bits = [row['bits'] for row in rows if row['wrapper'] == kind]
        print(f'{kind}: {len(bits)} instances, {sum(bits):,} logical bits')
