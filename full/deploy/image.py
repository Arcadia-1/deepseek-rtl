"""Load the fixed V4.1-Flash-1214 text graph without rewriting weight shards."""
import argparse
import json
import math
import struct
import sys
from pathlib import Path
from types import SimpleNamespace
import numpy as np
from sympy import nextprime

ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'vendor/deepseek/encoding'))
from encoding import encode_messages,tokenize_prompt

def layout(small):
    primes=[];sizes=[]
    prime=(100 if small else 16_000_000)-1
    for _ in range(2):
        for _ in range(24):
            prime=int(nextprime(prime));primes.append(prime)
        sizes.append(sum(primes[-24:]))
    if not small: assert sizes==[384006168,384016682],sizes
    return primes,sizes

def multipliers(v):
    return np.array([np.random.default_rng(10007*i).integers(
        0,(2**63-1)//v//2,size=4,dtype=np.int64)*2+1 for i in [1,14]],dtype='<u8')

def text_inputs(directory,prompt):
    from tokenizers import Tokenizer,Regex,normalizers as n
    tok=Tokenizer.from_file(str(directory/'tokenizer.json'))
    ids=tokenize_prompt(encode_messages([dict(role='user',content=prompt)],thinking_mode='chat'),
                        SimpleNamespace(backend_tokenizer=tok))
    normalizer=n.Sequence([n.NFKC(),n.NFD(),n.StripAccents(),n.Lowercase(),
        n.Replace(Regex(r'[ \t\r\n]+'),' '),n.Replace(Regex('^ $'),'\ue000'),
        n.Strip(),n.Replace('\ue000',' ')])
    keys={};lookup=[]
    for j in range(tok.get_vocab_size()):
        t=tok.decode([j],skip_special_tokens=False)
        key=tok.id_to_token(j) if '\ufffd' in t else normalizer.normalize_str(t) or t
        lookup.append(keys.setdefault(key,len(keys)))
    if len(keys)!=99092 or len(lookup)!=129280:
        raise ValueError(f'Engram vocab mismatch {len(keys)}, {len(lookup)}')
    return ids,lookup

def rotary(r,length):
    values=[]
    for base in [10000,160000]:
        def corr(rot):
            return r*math.log(65536/(2*math.pi*rot))/(2*math.log(base))
        lo=max(0,math.floor(corr(32)));hi=min(r-1,math.ceil(corr(1)))
        i=np.arange(r//2,dtype=np.float32)
        ramp=np.clip((i-lo)/max(hi-lo,.001),0,1)
        f=1/(base**(i*2/r))
        if base==160000:f=f/16*ramp+f*(1-ramp)
        angles=np.arange(length,dtype=np.float32)[:,None]*f
        values.append(np.stack((np.cos(angles),np.sin(angles)),axis=-1))
    return np.array(values,dtype='<f4').tobytes()

def header(path):
    with path.open('rb') as stream:
        n,=struct.unpack('<Q',stream.read(8))
        if not 0<n<32*1024**2:raise ValueError(path)
        return n+8,json.loads(stream.read(n))

class Shards:
    def __init__(self,path,metadata):
        self.mapping={};self.entries={};self.used=set()
        manifest=json.loads((ROOT/'deploy/files.json').read_text())
        for slot in range(1,49):
            name=f'model-{slot:05d}-of-00048.safetensors'
            f=path/name;begin,tensors=header(f)
            if not metadata and f.stat().st_size!=manifest[name][0]:raise ValueError(f)
            for key,t in tensors.items():
                if key=='__metadata__':continue
                a,b=t['data_offsets']
                if not 0<=a<=b<=manifest[name][0]-begin or key in self.entries:raise ValueError(key)
                self.entries[key]=((slot<<40)+begin+a,t['shape'],t['dtype'],b-a)
            self.mapping[slot]=f.resolve()
    def address(self,name,shape,kind):
        sizes={'I8':1,'F8_E4M3':1,'F8_E8M0':1,'F32':4,'BF16':2}
        addr,s,t,sz=self.entries[name]
        if list(shape)!=s or kind!=t or sz!=math.prod(shape)*sizes[kind] or addr%sizes[kind]:
            raise ValueError((name,shape,kind,s,t,sz))
        self.used.add(name)
        return addr

def descriptors(source,small,sizes):
    H,F,Q,D,N,O,G,EG,V=(32,32,32,32,1,32,1,32,64) if small else (5120,2304,1280,512,64,1024,8,256,129280)
    IH,ID=(1,32) if small else (32,128)
    out=[]
    def skip(n):out.extend([(0,0)]*n)
    def tensor(name,shape,kind='BF16',scale=None):
        a=source.address(prefix+name,shape,kind)
        b=source.address(prefix+name[:-6]+'scale',scale,'F8_E8M0') if scale else 0
        out.append((a,b))
    def fp8(name,n,k):tensor(name+'.weight',(n,k),'F8_E4M3',(n//32,k//32))
    prefix=''
    tensor('embed.weight',(V,H));tensor('norm.weight',(H,));tensor('head.weight',(V,H))
    for i in range(40):
        prefix=f'layers.{i}.'
        for sub in ('attn','ffn'):tensor(sub+'_norm.weight',(H,))
        for sub in ('attn','ffn'):
            for suffix,shape in [('fn',(24,4*H)),('scale',(3,)),('base',(24,))]:
                tensor(f'hc_{sub}_{suffix}',shape,'F32')
        fp8('attn.wq_a',Q,H);tensor('attn.q_norm.weight',(Q,));fp8('attn.wq_b',N*D,Q)
        fp8('attn.wkv',D,H);tensor('attn.kv_norm.weight',(D,));tensor('attn.attn_sink',(N,),'F32')
        fp8('attn.wo_a',G*O,N*D//G);fp8('attn.wo_b',H,O*G)
        if i in [2,8,14,20]:
            tensor('attn.compressor.wkv.weight',(D,H))
            if i!=20:tensor('attn.compressor.wgate.weight',(D,H))
            else:skip(1)
            tensor('attn.compressor.norm.weight',(D,))
        else:skip(3)
        if i in (1,14):
            rows=sizes[int(i==14)]
            tensor('engram.embed.weight',(rows,EG),'F8_E4M3',(rows,EG//32))
            fp8('engram.wkv',5*H,24*EG)
            tensor('engram.q_weight',(4,H));tensor('engram.k_weight',(4,H))
        else:skip(4)
        tensor('ffn.gate.weight',(384,H));tensor('ffn.gate.bias',(384,),'F32')
        for e in range(385):
            for name,n,k in [('w1',F,H),('w3',F,H),('w2',H,F)]:
                if e==384:fp8('ffn.shared_experts.'+name,n,k)
                else:tensor(f'ffn.experts.{e}.{name}.weight',(n,k//2),'I8',(n,k//32))
        if i in (2,8,14,20,24,28,32,36):
            fp8('attn.indexer.wq_b',IH*ID,Q)
            tensor('attn.indexer.weights_proj.weight',(IH,H))
            if i<=20:
                tensor('attn.indexer.wk.weight',(ID,D))
                tensor('attn.indexer.k_norm.weight',(ID,))
            else:skip(2)
        else:skip(4)
        assert len(out)==3+1184*(i+1)
    return np.asarray(out,dtype='<u8').tobytes()

def emit(args):
    out=args.out;out.mkdir(exist_ok=True,parents=True)
    for file in ('memory.txt','axi.txt','axi.json','map.cfg'):(out/file).unlink(missing_ok=True)
    source=Shards(args.headers or args.raw,bool(args.headers))
    ids,lookup=text_inputs(args.raw,args.prompt)
    emit_image(out,source,ids,lookup,args.new,headers=args.headers,prefill=getattr(args,"prefill",False))
    if not args.headers:
        from physical import manifest
        data=manifest(out)
        (out/'axi.json').write_text(json.dumps(data,indent=2)+'\n')
        lines=[]
        for entry in data['segments']:
            if 'sha256' in entry:lines.append(f"W {entry['addr']} {entry['file']}")
            else:lines.append(f"R {entry['addr']} {Path(entry['file']).name}")
        (out/'axi.txt').write_text('\n'.join(lines)+'\n')

def emit_image(out,source,ids,lookup,new,*,headers=False,small=False,prefill=False,long_window=False):
    plan=out/"memory.txt"
    if long_window and not small:raise ValueError('window fixture requires reduced dimensions')
    limit=(256 if long_window else 64) if small else 1048576
    if not ids or new<1 or len(ids)+new>limit:
        raise ValueError(f'{len(ids)} prompt + {new} generated outside compiled context')
    primes,sizes=layout(small)
    mem=[]
    def add(addr,path,data):
        (out/path).write_bytes(data)
        mem.append(f'R {addr} {path}')
    cfg=descriptors(source,small,sizes)
    add(0x4000000,'tensors.bin',cfg)
    add(0x5800000,'prompt.bin',np.array([len(ids),new,32 if small else 5120,*ids],dtype='<u4').tobytes())
    add(0x5100000,'map.bin',np.array(lookup,dtype='<u4').tobytes())
    add(0x5200000,'hash.bin',multipliers(max(lookup)+1).tobytes()+np.array(primes,dtype='<u4').tobytes())
    add(0x20000000,'rope.bin',rotary(8 if small else 64,len(ids)+new))
    if small:
        name=('window' if long_window else 'small')+('-prefill' if prefill else '')
    else:
        name='prefill' if prefill else 'release'
    fw=ROOT/'build'/(name+'.elf')
    for name,addr,blob in segments(fw):
        add(addr,name,blob)
    for slot,p in source.mapping.items():mem.append(f'W {slot} {p}')
    if not small:print(f'validated {len(source.used)} required tensors in {len(source.mapping)} shards')
    print('40 layers,',len(cfg)//16,'descriptors, token map',len(lookup),'->',max(lookup)+1,'prompt',ids)
    if headers:print('HEADER AUDIT ONLY. No runnable memory manifest emitted.')
    else:plan.write_text('\n'.join(mem)+'\n')

def elf_symbols(fw, names):
    # Match by symbol name only in the unstripped build with identical load
    # segments. Every requested buffer must resolve to one defined object.
    data=fw.read_bytes()
    offset=struct.unpack_from('<I',data,32)[0]
    stride,count=struct.unpack_from('<HH',data,46)
    if stride!=40:raise ValueError('expected ELF32 section headers')
    def section(i):
        if not 0<=i<count:raise ValueError('invalid section index')
        return struct.unpack_from('<10I',data,offset+stride*i)
    found={}
    for i in range(count):
        sym=section(i)
        if sym[1]!=2:continue
        if sym[9]!=16 or sym[5]%16:raise ValueError('invalid ELF32 symbol table')
        strings=section(sym[6])
        for j in range(sym[4],sym[4]+sym[5],16):
            name,addr,size,info,_,shndx=struct.unpack_from('<IIIBBH',data,j)
            if not shndx or info&15!=1:continue
            start=strings[4]+name
            key=data[start:data.index(b'\0',start,strings[4]+strings[5])].decode()
            if key in names:
                if key in found:raise ValueError('ambiguous symbol '+key)
                found[key]=(addr,size)
    if set(found)!=set(names):raise ValueError('missing ELF buffers '+str(set(names)-set(found)))
    return found

def segments(fw):
    data=fw.read_bytes()
    if data[:6]!=b'\x7fELF\x01\x01' or struct.unpack_from('<H',data,18)[0]!=243 or struct.unpack_from('<I',data,24)[0]!=65536:
        raise ValueError('expected RV32 ELF with entry at 0x10000')
    off=struct.unpack_from('<I',data,28)[0]
    for i in range(struct.unpack_from('<H',data,44)[0]):
        ty,p,va,pa,n,sz,flags,align=struct.unpack_from('<8I',data,off+i*32)
        if ty!=1:continue
        if va!=pa or va+sz>0x3e00000 or n>sz or p+n>len(data):raise ValueError('ELF mapping')
        if n:yield f'load{i}.bin',va,data[p:p+n]

if __name__=='__main__':
    p=argparse.ArgumentParser()
    p.add_argument('--out',type=Path,required=True)
    p.add_argument('--raw',type=Path);p.add_argument('--headers',type=Path)
    p.add_argument('--prompt',default='你好，请介绍自己。');p.add_argument('--new',type=int,default=16)
    p.add_argument('--prefill',action='store_true',help='requires ds_soc_burst with Prefill=1')
    args=p.parse_args()
    if not args.raw:p.error('--raw is required')
    emit(args)
