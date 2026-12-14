"""One 40-bit AXI address space, 32 GiB work RAM aperture, page-aligned raw shards."""
import argparse
import json
from pathlib import Path

ROOT=Path(__file__).resolve().parents[1]
RTL=ROOT/'rtl/ds_weight_map.sv'
RAM_END=1<<35
FILES=json.loads((ROOT/'deploy/files.json').read_text())

def layout():
    p=RAM_END
    for i in range(1,49):
        name=f'model-{i:05d}-of-00048.safetensors'
        length,digest=FILES[name]
        if length%8 or p+length>1<<40:raise ValueError(name)
        yield i,p,length,name,digest
        p=(p+length+4095)&~4095

def render():
    lines=['// Generated from deploy/files.json by deploy/physical.py --generate.',
           'module ds_weight_map(input wire [7:0] slot, output reg [39:0] base, length);',
           '    always @* begin','        case(slot)']
    for slot,base,size,_,_ in layout():
        lines.append(f"            8'd{slot}: begin base=40'h{base:010x}; length=40'd{size}; end")
    return '\n'.join(lines+['            default: begin base=0; length=0; end','        endcase','    end','endmodule',''])

def manifest(directory):
    if RTL.read_text()!=render():raise ValueError('stale hardware shard map')
    plan=[]
    shards={i:(p,n,name,digest) for i,p,n,name,digest in layout()}
    ranges=[]
    for line in (directory/'memory.txt').read_text().splitlines():
        kind,key,path=line.split(maxsplit=2)
        path=(directory/path).resolve()
        n=path.stat().st_size
        if kind=='R':
            addr=int(key)
            if not 0<=addr<addr+n<=1<<30:raise ValueError(line)
            plan.append(dict(addr=addr,bytes=n,file=str(path)))
        elif kind=='W':
            addr,size,name,digest=shards.pop(int(key))
            if path.name!=name or n!=size:raise ValueError(line)
            plan.append(dict(addr=addr,bytes=n,file=str(path),sha256=digest))
        else:raise ValueError(kind)
        ranges.append((addr,addr+n))
    if shards:raise ValueError('missing weight shards')
    ranges.sort()
    if any(a[1]>b[0] for a,b in zip(ranges,ranges[1:])):raise ValueError('overlapping segments')
    return dict(address_bits=40,clear_before_load=[[0,1<<30]],segments=plan)

if __name__=='__main__':
    parser=argparse.ArgumentParser()
    g=parser.add_mutually_exclusive_group(required=True)
    g.add_argument('--generate',action='store_true')
    g.add_argument('--check',action='store_true')
    g.add_argument('--image',type=Path)
    args=parser.parse_args()
    if args.generate:RTL.write_text(render())
    elif args.image:
        print(json.dumps(manifest(args.image),indent=2))
    elif RTL.read_text()!=render():raise SystemExit('ds_weight_map.sv differs from pinned shard layout')
    else:
        _,base,n,_,_=list(layout())[-1]
        print(f'PASS 48 shards, RAM below 0x{RAM_END:x}, exclusive end 0x{base+n:x}')
