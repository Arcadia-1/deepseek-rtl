"""Generate the Q20 piecewise-linear correction to ReLU for SiLU."""
import math
from pathlib import Path
table = [round((i/64)/(1+math.exp(i/64))*(1<<20)) for i in range(1025)]
assert max(table) < (1<<19)
with Path('rtl/silu.hex').open('w') as out:
    for a, b in zip(table, table[1:]):
        assert -(1<<14) <= b-a < (1<<14)
        print(f'{(a<<15) | ((b-a)&32767):09x}', file=out)

# sqrt(softplus(logit)) over [-24,40), linear interpolation in Q20.
table = [round(math.sqrt(math.log1p(math.exp(i/64-24)))*(1<<20))
         for i in range(4097)]
with Path('rtl/gate.hex').open('w') as out:
    for a,b in zip(table,table[1:]):
        assert a < 2**23 and 0 <= b-a < 2**13
        print(f'{(a<<13) | (b-a):09x}',file=out)
