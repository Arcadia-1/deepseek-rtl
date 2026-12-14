"""Compare the same subset of mandatory weight reads per decoded position.

One outstanding AXI-Lite transaction in ds_axi_bridge. IDLE, AR, RX, ACK
each take at least one clock. No clock rate is established by synthesis.
"""
import argparse
import json
from pathlib import Path

def traffic(c):
    h,f=c['dim'],c['moe_inter_dim']
    q=c['q_lora_rank']
    d=c['head_dim']
    heads=c['n_heads']
    groups=c['o_groups']
    o=c['o_lora_rank']
    l=c['n_layers']
    m=c['hc_mult']
    top=c['n_activated_experts']
    assert c['n_shared_experts']==1 and heads*d%groups==0
    # Q-A, Q-B, sliding KV, grouped O-A, O-B.
    attention=l*(q*h+heads*d*q+d*h+o*heads*d+h*o*groups)
    hc=l*2*(m+2)*m*m*h
    head=c['vocab_size']*h
    expert=l*3*h*f
    return {
        'FP8 attention': (attention,attention//8),
        'FP32 hyper-connections': (hc,hc//2),
        'BF16 vocabulary head': (head,head//4),
        'FP4 routed experts': (expert*top//8,expert*top//16),
        'FP8 shared expert': (expert//8,expert//8),
    }

if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--mhz',type=float,default=100.0)
    args=parser.parse_args()
    if args.mhz<=0:parser.error('frequency must be positive')
    cfg=Path(__file__).resolve().parents[1]/'vendor/deepseek/inference/config.json'
    values=traffic(json.loads(cfg.read_text()))
    print('Mandatory subset only. No scales, gate, index, Engram, compression, CPU or prompt prefill.')
    print(f'{"AXI reads":<26} {"490191c":>16} {"packed":>16}')
    for key,(a,b) in values.items():print(f'{key:<26} {a:>16,} {b:>16,}')
    old,new=map(sum,zip(*values.values()))
    print(f'{"total reads":<26} {old:>16,} {new:>16,}')
    print(f'{"minimum clocks":<26} {4*old:>16,} {4*new:>16,}')
    print(f'At a hypothetical {args.mhz:g} MHz: at least {4*old/args.mhz/1e6:.3f} s vs {4*new/args.mhz/1e6:.3f} s per decode step.')
