"""Expose real memory boundaries as ports for a separate logic-only STA run."""
import json
import sys
from pathlib import Path

EXPECTED = {
    'ds_weight_map': [('ds_rf', 64, 80)] * 2,
    'ds_stack_ram': [('ds_sram_sp', 2048, 32)],
    'ds_cpu_cache': [('ds_sram_sp', 2048, 87)],
    'ds_dense': [('ds_sram_sp', 1024, 8)] + [('ds_sram_sp', 1024, 128)] * 4,
    'ds_axi_stream': [('ds_sram_dp', 32, 256)],
    'ds_wide_dma': [('ds_rf', 384, 32), ('ds_sram_sp', 160, 256)],
}


def cut(directory, top):
    design = json.loads((directory / f'{top}.hier.json').read_text())
    modules = design['modules']
    block = modules[top]
    found, report = [], []
    for name, cell in sorted(list(block['cells'].items())):
        if cell['type'] not in modules:
            continue
        child = modules[cell['type']]
        wrapper = child['attributes'].get('hdlname', cell['type'])
        if wrapper not in ('ds_rf', 'ds_sram_sp', 'ds_sram_dp'):
            raise ValueError(f'unexpected submodule {name}')
        params = child['parameter_default_values']
        depth, width = (int(params[k], 2) for k in ('Depth', 'Width'))
        found.append((wrapper, depth, width))
        if cell['connections']['clk'] != block['ports']['clk']['bits']:
            raise ValueError(f'unexpected clock on {name}')
        for pin, bits in cell['connections'].items():
            if pin == 'clk':
                continue
            direction = {'input': 'output', 'output': 'input'}[child['ports'][pin]['direction']]
            port = f'memory{len(found)}_{pin}'
            if port in block['netnames'] or not bits:
                raise ValueError(f'bad port {port}')
            if direction == 'input' and (pin != 'rd' or len(bits) != width):
                raise ValueError(f'unexpected memory output {pin}')
            block['ports'][port] = dict(direction=direction, bits=bits)
            block['netnames'][port] = dict(hide_name=0, bits=bits, attributes={})
            report.append(f'{port} {direction} {len(bits)} {name}.{pin}')
        del block['cells'][name]
    if sorted(found) != sorted(EXPECTED[top]):
        raise ValueError(f'unexpected memory cuts {found}')
    design['modules'] = {top: block}
    (directory / f'{top}.cut.json').write_text(json.dumps(design))
    (directory / f'{top}.ports.txt').write_text('\n'.join(report) + '\n')


if __name__ == '__main__':
    cut(Path(sys.argv[1]), sys.argv[2])
