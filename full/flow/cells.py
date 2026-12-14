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
    if top == 'ds_dense':
        views = [cells(directory / f'mem-{corner}.lib') for corner in ('ss','tt','ff')]
        macros = set(types).intersection(views[1])
        if not macros or sum(name in macros for name in types)<5:
            raise ValueError('expected four masked vector banks and one scale bank or their physical tiles')
        if not all(macros <= view for view in views):
            raise ValueError('missing memory timing view')
        print('Dense memory cells', sorted(macros))


if __name__ == '__main__':
    main(Path(sys.argv[1]), *sys.argv[2:])
