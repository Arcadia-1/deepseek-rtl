"""Host-side map encoding, independent of any checkpoint downloads."""
from pathlib import Path
import tempfile
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/'deploy'))
from physical import layout, records, program, RAM_END

with tempfile.TemporaryDirectory() as tmp:
    folder = Path(tmp)
    raw = program(folder)
    assert raw == (folder/'map.cfg').read_bytes()
    assert len(raw) == 48*11
    for i, base, length, _, _ in layout():
        record = raw[(i-1)*11:i*11]
        assert record[0] == i
        assert int.from_bytes(record[1:6], 'big') == base
        assert int.from_bytes(record[6:11], 'big') == length
        assert base % 4096 == 0

top = 1 << 40
first = (1, RAM_END, 40)
assert records([(63, top-32, 32)]).hex() == '3fffffffffe00000000020'
assert len(records([(2, RAM_END+64, 8), first])) == 22
bad = [[], [first, first], [first, (2, RAM_END+32, 32)],
       [(0, RAM_END, 8)], [(64, RAM_END, 8)], [(1, RAM_END-32, 8)],
       [(1, RAM_END+8, 8)], [(1, RAM_END, 0)], [(1, RAM_END, 9)],
       [(1, top-32, 40)]]
for case in bad:
    try:
        records(case)
    except ValueError:
        continue
    raise AssertionError(f'accepted invalid layout {case}')
print('PASS physical map: 528-byte configuration round trip, relocation, exact 40-bit limit, 10 invalid layouts')
