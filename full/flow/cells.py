"""Emit concrete ABC exclusions and check the mapped instances before STA."""
import json
import re
import sys
from pathlib import Path


def cells(lib):
    return set(re.findall(r'^\s*cell\s*\(\s*"?([A-Za-z_][A-Za-z0-9_]*)"?\s*\)',
                          lib.read_text(), re.M))


def main(directory, top=None):
    library = cells(directory / 'tt.lib')
    weak = {name for name in library if 'X0P5' in name}
    clock = {name for name in library if name.startswith('CLK')}
    if not weak or not clock:
        raise ValueError('expected both X0P5 and CLK cells in the ICsprout55 library')
    forbidden = weak | clock
    if not top:
        print(' '.join(f'-dont_use {name}' for name in sorted(forbidden)))
        return
    mod = json.loads((directory / f'{top}.raw.json').read_text())['modules'][top]
    types = [instance['type'] for instance in mod['cells'].values()]
    excluded = forbidden.intersection(types)
    if excluded:
        raise ValueError(f'{top} mapped excluded cells {sorted(excluded)}')
    if directory.name == 'ics55-logic-only':
        if not (directory / f'{top}.ports.txt').read_text().strip():
            raise ValueError('missing logic-only port inventory')
        unknown = set(types) - library - {'$scopeinfo'}
        if unknown:
            raise ValueError(f'unexpected cells after logic-only mapping: {unknown}')
    elif top in ('ds_dense', 'ds_axi_stream', 'ds_stack_ram'):
        views = [cells(directory / f'{top}-mem-{corner}.lib') for corner in ('ss','tt','ff')]
        if any(library.intersection(view) for view in views):
            raise ValueError('provide memory-only views distinct from the standard cells')
        macros = set(types).intersection(views[1])
        count = sum(name in macros for name in types)
        if count < (5 if top == 'ds_dense' else 1):
            raise ValueError(f'{top}: missing required physical memory instances')
        if not all(macros <= view for view in views):
            raise ValueError('missing memory timing view')
        bits = {'ds_axi_stream':8192, 'ds_stack_ram':65536}.get(top)
        if bits and sum('DFF' in name for name in types) >= bits:
            raise ValueError(f'{top}: inspect possible memory expansion into flip-flops')
        print(top, 'memory instances', count, 'types', sorted(macros))


if __name__ == '__main__':
    main(Path(sys.argv[1]), *sys.argv[2:])
