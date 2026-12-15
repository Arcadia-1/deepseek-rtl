"""Mandatory matrix subset with explicit reuse, prompt and channel assumptions.

Report compute and bus floors, not a prediction of full-model throughput.
Clock rates are hypothetical. The engines serialize the matrix operations.
"""
import argparse
import json
import math
from pathlib import Path


def traffic(c):
    h, f = c['dim'], c['moe_inter_dim']
    q, d, heads = c['q_lora_rank'], c['head_dim'], c['n_heads']
    groups, o = c['o_groups'], c['o_lora_rank']
    layers, m = c['n_layers'], c['hc_mult']
    assert c['n_shared_experts'] == 1 and heads*d % groups == 0
    # Matrix name, MACs, weight bits, MAC lanes, payload bytes per clock.
    attention = layers*(q*h + heads*d*q + d*h + o*heads*d + h*o*groups)
    expert = layers*3*h*f
    return [
        ('FP8 attention', attention, 8, 32, 32),
        ('FP32 hyper-connections', layers*2*(m+2)*m*m*h, 32, 8, 32),
        ('BF16 vocabulary head', c['vocab_size']*h, 16, 16, 32),
        ('FP4 routed experts', expert*c['n_activated_experts'], 4, 64, 32),
        ('FP8 shared expert', expert, 8, 32, 32),
    ]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--mhz', type=float, default=100.)
    parser.add_argument('--efficiency', type=float, default=1., help='burst bandwidth fraction')
    parser.add_argument('--target-tps', type=float, default=1., help='design scenario, not measured')
    parser.add_argument('--tokens', type=int, default=1, help='prompt length or independent decode streams')
    parser.add_argument('--prefill', action='store_true', help='run the vocabulary head only at the last position')
    parser.add_argument('--projection-dma', action='store_true',
                        help='model the four-slot burst implementation, sharing only FP8 attention')
    parser.add_argument('--tile', type=int, choices=(1, 2, 4, 8, 16, 32), default=1)
    parser.add_argument('--channels', type=int, choices=(1, 2, 4, 8), default=1)
    parser.add_argument('--routes', choices=('same', 'uniform', 'disjoint'), default='uniform')
    args = parser.parse_args()
    if args.projection_dma:
        if not args.prefill or args.channels!=1 or args.tile not in (1,4):
            parser.error('--projection-dma requires --prefill, one channel and a four-position tile')
        args.tile = 4
    numbers = (args.mhz, args.efficiency, args.target_tps)
    if args.tokens < 1 or not all(math.isfinite(x) and x > 0 for x in numbers) or args.efficiency > 1:
        parser.error('expected finite positive numbers and efficiency <= 1')
    cfg = Path(__file__).resolve().parents[1]/'vendor/deepseek/inference/config.json'
    config = json.loads(cfg.read_text())
    matrices = traffic(config)
    hz = args.mhz * 1e6
    bw = 32 * args.channels * args.efficiency
    print(f'Scenario {args.mhz:g} MHz, {args.channels} x 256 bits, {hz*bw/1e9:.3f} GB/s')
    print(f'{"Prefill" if args.prefill else "Independent decode"} tokens={args.tokens} '
          f'T={args.tile}, routes={args.routes}')
    if args.projection_dma:
        print('Projection DMA budget only. All routed and shared experts execute per position.')
    elif args.tile > 1 or args.channels > 1:
        print('Architectural projection only. Assumes replicated arithmetic and balanced channels.')
    print('Excludes scales, gate, index, Engram, compression, CPU and cache/KV.')
    routed, active = config['n_routed_experts'], config['n_activated_experts']

    def group(name, t, last):
        if name == 'BF16 vocabulary head' and args.prefill:
            return (1, 1.) if last else (0, 0.)
        if args.projection_dma:
            return t, 1 if name=='FP8 attention' else t
        if name != 'FP4 routed experts':
            return t, 1.
        if args.routes == 'same' or t == 1:
            return t, 1.
        if args.routes == 'disjoint':
            return t, min(t, routed / active)
        return t, routed * (1 - (1 - active / routed)**t) / active

    # For each unique expert stripe the whole weight row must be presented
    # once even if only one member of the activation tile selected it.
    count, tail = divmod(args.tokens - 1, args.tile)
    total_bytes = total_mac = cycles = 0
    print(f'{"matrix":<24} {"MACs":>17} {"bytes":>17} {"compute cyc":>15} {"bus cyc":>15} {"floor cyc":>15}')
    for name, mac, bits, lanes, port_bytes in matrices:
        work = size = compute = bus = floor = 0
        for groups, t, last in ((count, args.tile, False), (1, tail+1, True)):
            tokens, loads = group(name, t, last)
            payload = mac*bits/8*loads
            calc = math.ceil(mac*loads/(lanes*args.channels))
            transfer = math.ceil(payload/bw)
            work += groups*tokens*mac
            size += groups*payload
            compute += groups*calc
            bus += groups*transfer
            floor += groups*max(calc, transfer, math.ceil(payload/(port_bytes*args.channels)))
        print(f'{name:<24} {work:>17,} {size:>17,.0f} {compute:>15,} {bus:>15,} {floor:>15,}')
        total_mac += work
        total_bytes += size
        cycles += floor
    print(f'Mandatory subset: {total_mac:,} MACs, {total_bytes:,.0f} B.')
    print(f'Optimistic floor {cycles:,} cycles, {cycles/hz:.4f} s, '
          f'ceiling {args.tokens*hz/cycles:.4f} aggregate tokens/s.')
    gate = config['dim'] * config['n_routed_experts'] // 4
    experts = sum(math.ceil(mac/lanes) for _, mac, _, lanes, _ in matrices[-2:]) // config['n_layers']
    print(f'Single-channel T=1 native MoE needs at least {gate:,} gate + {experts:,} expert '
          f'clocks, or {gate+experts:,} before control and stalls.')
    rate = args.target_tps / args.tokens
    print(f'For {args.target_tps:g} aggregate tokens/s: >= {total_bytes*rate/1e9:.3f} GB/s payload, '
          f'>= {math.ceil(total_mac*rate/hz)} sustained MACs/cycle.')


if __name__ == '__main__':
    main()
