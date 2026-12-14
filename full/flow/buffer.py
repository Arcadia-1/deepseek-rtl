"""Insert actual ICsprout55 buffers on mapped loads invisible to ABC.

This is a logical fanout tree, without placement information. Never touch
clock nets. Check the result against every original sink and output after
collapsing just the added identity cells.
"""
from collections import defaultdict
from pathlib import Path
import json
import sys


def insert_buffers(module, fanout=12):
    ports = module['ports']
    cells = module['cells']
    clk, = ports['clk']['bits']
    sinks = defaultdict(list)
    original = []
    constants = []
    last = max(bit for net in module['netnames'].values()
               for bit in net['bits'] if isinstance(bit, int))
    sources = {}

    def buffer(source, cell_type):
        nonlocal last
        last += 1
        cell_name = f'ds_buf_{last}'
        if cell_name in cells:
            raise ValueError('buffer name collision')
        cells[cell_name] = dict(hide_name=0, type=cell_type, parameters={}, attributes={},
                                port_directions={'A': 'input', 'Y': 'output'},
                                connections={'A': [source], 'Y': [last]})
        sources[last] = source
        return last

    def distribute(net, pins):
        if len(pins) <= fanout:
            for bits, i in pins:
                bits[i] = net
            return
        size = (len(pins) + fanout - 1) // fanout
        for start in range(0, len(pins), size):
            distribute(buffer(net, 'BUFX4_9TSVT'), pins[start:start + size])

    for cell in cells.values():
        for port, bits in cell['connections'].items():
            if cell['port_directions'][port] == 'input':
                for i, bit in enumerate(bits):
                    if isinstance(bit, int) and bit != clk:
                        sinks[bit].append((bits, i))
                        original.append((bits, i, bit))
    for name, port in ports.items():
        if port['direction'] != 'output':
            continue
        bits = port['bits']
        for i, bit in enumerate(bits):
            if bit in ('0', '1'):
                constants.append(f'{name}[{i}]' if len(bits) > 1 else name)
                continue
            if not isinstance(bit, int):
                raise ValueError(f'undefined output {name}[{i}]')
            original.append((bits, i, bit))
            # Isolate the block output load, including short FF -> pin paths.
            bits[i] = buffer(bit, 'BUFX1_9TSVT')
            sinks[bit].append((cells[f'ds_buf_{bits[i]}']['connections']['A'], 0))
        # Preserve port/netname identity across a Yosys JSON roundtrip.
        module['netnames'][name]['bits'] = bits.copy()
    for net, pins in sinks.items():
        distribute(net, pins)
    for bits, i, before in original:
        value = bits[i]
        while value in sources:
            value, = cells[f'ds_buf_{value}']['connections']['A']
        if value != before:
            raise ValueError(f'changed connectivity on signal {before}')
    print(f'{len(sources)} buffers, {len(original)} pin connections checked')
    return constants


if __name__ == '__main__':
    folder, top = Path(sys.argv[1]), sys.argv[2]
    design = json.loads((folder / f'{top}.raw.json').read_text())
    const = insert_buffers(design['modules'][top])
    (folder / f'{top}.json').write_text(json.dumps(design))
    (folder / f'{top}.constant').write_text(''.join(f'{p}\n' for p in sorted(const)))
