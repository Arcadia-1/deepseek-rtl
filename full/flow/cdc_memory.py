"""Check the two independently clocked payload memories after Yosys memory_dff."""
import json
from pathlib import Path

path = Path(__file__).resolve().parents[1] / 'build/cdc-hierarchy.json'
top = json.loads(path.read_text())['modules']['ds_axi_cdc']
core = top['ports']['core_clk']['bits']
mem = top['ports']['mem_clk']['bits']
if core == mem:
    raise ValueError('collapsed core and memory clocks')

expected = {53: (core, mem), 259: (mem, core)}
for name, cell in top['cells'].items():
    if cell['type'] != '$mem_v2':
        continue
    params = cell['parameters']
    pins = cell['connections']
    width = int(params['WIDTH'], 2)
    clocks = expected.pop(width, None)
    if clocks is None or int(params['SIZE'], 2) != 8:
        raise ValueError(f'{name}: unexpected CDC memory shape')
    if (pins['WR_CLK'], pins['RD_CLK']) != clocks:
        raise ValueError(f'{name}: wrong clock domains')
    for port in ('WR', 'RD'):
        for key in ('PORTS', 'CLK_ENABLE', 'CLK_POLARITY'):
            if int(params[f'{port}_{key}'], 2) != 1:
                raise ValueError(f'{name}: expected one synchronous rising-edge {port} port')
if expected:
    raise ValueError(f'missing CDC memories: {list(expected)}')
print('PASS 8 x 53 request and 8 x 259 response SRAM clock directions')
