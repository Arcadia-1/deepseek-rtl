"""One 40-bit AXI address space, 32 GiB work RAM aperture, page-aligned raw shards."""
import argparse
import json
from pathlib import Path

ROOT=Path(__file__).resolve().parents[1]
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

def records(entries):
    """Serialize by ascending physical base, preserving the logical slot IDs."""
    payload=bytearray()
    slots=set()
    previous_end=RAM_END
    for slot,base,size in sorted(entries, key=lambda entry: entry[1]):
        if (slot in slots or not 1<=slot<=63 or base<RAM_END or base%32
                or size<=0 or size%8 or base+size>1<<40):
            raise ValueError(f'invalid mapping {slot} {base} {size}')
        if base<previous_end:
            raise ValueError('overlapping map')
        slots.add(slot)
        previous_end=base+size
        payload.extend(bytes([slot])+base.to_bytes(5,'big')+size.to_bytes(5,'big'))
    if not slots:
        raise ValueError('empty map')
    return bytes(payload)

def program(directory):
    stream=records((i,p,n) for i,p,n,_,_ in layout())
    (directory/'map.cfg').write_bytes(stream)
    return stream

def manifest(directory):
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
    return dict(configuration_file="map.cfg",configuration_bytes=len(program(directory)),address_bits=40,clear_before_load=[[0,1<<30]],segments=plan)

if __name__=='__main__':
    parser=argparse.ArgumentParser()
    g=parser.add_mutually_exclusive_group(required=True)
    g.add_argument('--generate',type=Path,metavar='DIRECTORY')
    g.add_argument('--check',action='store_true')
    g.add_argument('--image',type=Path)
    args=parser.parse_args()
    if args.generate:program(args.generate)
    elif args.image:
        print(json.dumps(manifest(args.image),indent=2))
    else:
        records((i,p,n) for i,p,n,_,_ in layout())
        _,base,n,_,_=list(layout())[-1]
        print(f'PASS 48 shards, RAM below 0x{RAM_END:x}, exclusive end 0x{base+n:x}')
