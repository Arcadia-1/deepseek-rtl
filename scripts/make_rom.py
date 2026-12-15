"""Generate or compare the exact Q20 interpolation tables used by ds_rom."""
import argparse
import math
from pathlib import Path

RTL = Path(__file__).resolve().parents[1] / 'rtl'


def coefficients():
    # ReLU correction for SiLU. Delta is signed 15-bit.
    silu = [round((i/64)/(1+math.exp(i/64))*(1<<20)) for i in range(1025)]
    if max(silu) >= (1<<19) or any(not -(1<<14) <= b-a < (1<<14)
                                    for a,b in zip(silu, silu[1:])):
        raise ValueError('SiLU table out of range')
    yield 'silu.hex', [(a<<15) | ((b-a)&32767) for a,b in zip(silu, silu[1:])]
    # sqrt(softplus(logit)) over [-24,40).
    gate = [round(math.sqrt(math.log1p(math.exp(i/64-24)))*(1<<20)) for i in range(4097)]
    if any(a >= 2**23 or not 0 <= b-a < 2**13 for a,b in zip(gate, gate[1:])):
        raise ValueError('gate table out of range')
    yield 'gate.hex', [(a<<13) | (b-a) for a,b in zip(gate, gate[1:])]


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', action='store_true', help='compare without writing')
    check = parser.parse_args().check
    for name, values in coefficients():
        path = RTL/name
        blob = ''.join(f'{value:09x}\n' for value in values).encode('ascii')
        if check:
            if path.read_bytes()!=blob:
                raise SystemExit(f'stale coefficients in {name}')
        else:
            path.write_bytes(blob)
