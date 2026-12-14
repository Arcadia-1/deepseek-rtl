"""Decode roofline for the mandatory matrix subset, batch 1, no prefill.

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
    # Matrix name, MACs, weight bits, MAC lanes, minimum DMA cycles per group.
    # The expert DMA alternates Data and DataOut. Two 8-lane dot operations
    # consume one 64-bit routed payload. Shared uses one dot per payload.
    attention = layers*(q*h + heads*d*q + d*h + o*heads*d + h*o*groups)
    expert = layers*3*h*f
    return [
        ('FP8 attention', attention, 8, 32, 1),
        ('FP32 hyper-connections', layers*2*(m+2)*m*m*h, 32, 8, 1),
        ('BF16 vocabulary head', c['vocab_size']*h, 16, 16, 1),
        ('FP4 routed experts', expert*c['n_activated_experts'], 4, 8, 2),
        ('FP8 shared expert', expert, 8, 8, 2),
    ]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--mhz', type=float, default=100.)
    parser.add_argument('--efficiency', type=float, default=1., help='burst bandwidth fraction')
    parser.add_argument('--target-tps', type=float, default=1., help='design scenario, not measured')
    args = parser.parse_args()
    if not all(math.isfinite(x) and x > 0 for x in vars(args).values()) or args.efficiency > 1:
        parser.error('expected finite positive numbers and efficiency <= 1')
    cfg = Path(__file__).resolve().parents[1]/'vendor/deepseek/inference/config.json'
    matrices = traffic(json.loads(cfg.read_text()))
    hz = args.mhz * 1e6
    bw = 32 * args.efficiency
    print(f'Scenario {args.mhz:g} MHz, 256 bits, {bw:.3f} B/cycle, {hz*bw/1e9:.3f} GB/s')
    print('Excludes scales, gate, index, Engram, compression, CPU, cache/KV and prefill.')
    print(f'{"matrix":<24} {"MACs":>15} {"bytes":>15} {"MAC/cy":>7} {"compute cyc":>13} {"bus cyc":>13} {"floor cyc":>13}')
    total_bytes = total_mac = cycles = 0
    for name, mac, bits, lanes, interval in matrices:
        size = mac*bits//8
        compute = math.ceil(mac/lanes)
        bus = math.ceil(size/bw)
        dma = interval * math.ceil(size/8) if interval == 2 else 0
        floor = max(compute, bus, dma)
        print(f'{name:<24} {mac:>15,} {size:>15,} {lanes:>7} {compute:>13,} {bus:>13,} {floor:>13,}')
        total_mac += mac
        total_bytes += size
        cycles += floor
    print(f'Mandatory subset: {total_mac:,} MACs, {total_bytes:,} B.')
    print(f'AXI-Lite: >= {5*(total_bytes//8):,} cycles (5 per aligned 8-byte weight read).')
    print(f'Burst scenario: >= {cycles:,} cycles, >= {cycles/hz:.3f} s/step, <= {hz/cycles:.4f} steps/s.')
    target = args.target_tps
    print(f'For {target:g} steps/s: >= {total_bytes*target/1e9:.3f} GB/s payload, '
          f'>= {math.ceil(total_mac*target/hz)} sustained MACs/cycle, '
          f'CPU 5% budget {math.floor(hz/target*.05):,} cycles/step.')


if __name__ == '__main__':
    main()
