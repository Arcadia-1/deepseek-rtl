"""First full-width block at BOS via the release ELF and the AXI integration top.

Use byte ranges at their true addresses. Unmapped weight reads cause DECERR.
The simulator stops at the layer-1 boundary. Compare RAM with independent
NumPy computations, never injecting the expected hidden state into the DUT.
"""
import hashlib
import csv
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import numpy as np

ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'deploy'))
from image import elf_symbols,header,rotary,segments
from physical import layout,program
from run import URL
from reference import bf,q8,sig,rms
from vectors import FP8,quantize
import vectors as v
from checkpoint import routing

cache=ROOT/'build/layer0-ranges'
audit=ROOT/'build/audit'
profile=os.getenv('DS_PROFILE')=='1'
im_control=os.getenv('DS_IM_CONTROL')=='1'
cache_mode=os.getenv('DS_CACHE_MODE','')
if cache_mode not in ('','word','discard','merge'):
    raise ValueError('unknown cache control')
if (im_control or cache_mode) and (profile or not os.getenv('DS_BURST')):
    raise ValueError('CPU controls require uninstrumented burst hardware')
executable=ROOT/'build'/('profile.elf' if profile else 'im-control.elf' if im_control else 'release.elf')
mix_mode=os.getenv('DS_MIX_MODE','')
tiled=mix_mode in ('control','dot','stack')
if mix_mode:
    if mix_mode not in ('cpu','dma','serial','control','dot','stack') or not os.getenv('DS_BURST') or im_control or cache_mode:
        raise ValueError('residual controls require the same burst hardware and ISA')
    if mix_mode in ('dma','serial'):
        executable=ROOT/'build'/('residual-profile.elf' if profile else 'residual.elf')
    if tiled:
        stem='prefill-control' if mix_mode=='control' else 'prefill'
        executable=ROOT/'build'/(stem+('-profile.elf' if profile else '.elf'))
backend='burst' if os.getenv('DS_BURST') else 'axi'
variant=('-im' if im_control else '')+('-profile' if profile else '')
root=ROOT/'build/layer0' if (cache_mode or mix_mode) else ROOT/'build'/('layer0-'+backend+variant)
diagnostic=profile or im_control or mix_mode in ('dma','serial') or tiled
snapshot_tag=mix_mode or cache_mode
if mix_mode and profile:snapshot_tag+='-profile'
hashes=json.loads((ROOT/'tests/layer0-ranges.json').read_text())
regions={tuple(map(int,key.split('-'))):cache/key for key in hashes}
_,base,_,name,_=list(layout())[2]
h,t=header(ROOT/'build/headers'/name)
bos_digest='d1226f4f5eddd940a83c541d8b06ec19cf8c8111d759276710868d6e7ba21242'

def fetch(path,shard,lo,hi,digest):
    if not path.exists():
        tmp=path.with_suffix('.part')
        with tmp.open('wb') as out:
            for a in range(lo,hi,8<<20):
                end=min(a+(8<<20),hi)
                chunk=subprocess.check_output(['curl','-fsSL','--retry','4','--max-time','120',
                    '--range',f'{a}-{end-1}','--max-filesize',str(max(end-a,1<<20)),URL+shard])
                if len(chunk)!=end-a:raise ValueError('expected HTTP range')
                out.write(chunk)
        if hashlib.sha256(tmp.read_bytes()).hexdigest()!=digest:raise ValueError(tmp.name)
        tmp.replace(path)
    if path.stat().st_size!=hi-lo or hashlib.sha256(path.read_bytes()).hexdigest()!=digest:
        raise ValueError('corrupt local range '+path.name)

def prepare():
    root.mkdir(exist_ok=True)
    cache.mkdir(exist_ok=True)
    ram={'tensors.bin':0x4000000,'map.bin':0x5100000,'hash.bin':0x5200000,
         'prompt.bin':0x5800000,'rope.bin':0x20000000}
    assert struct.unpack_from('<I',(audit/'prompt.bin').read_bytes(),12)[0]==0
    lines=[]
    if tiled or mix_mode=='serial':
        # A tile would also fetch later prompt embeddings. The pinned
        # fixture provides only row zero. Match the complete boot input.
        for file,data in [('prompt.bin',struct.pack('<4I',1,2,5120,0)),('rope.bin',rotary(64,3))]:
            (root/file).write_bytes(data)
            lines.append(f'R {ram.pop(file)} {file}')
    lines.extend(f'R {addr} ../audit/{file}' for file,addr in ram.items())
    for file,addr,data in segments(executable):
        if diagnostic:
            (root/file).write_bytes(data)
            lines.append(f'R {addr} {file}')
        else:
            assert (audit/file).read_bytes()==data
            lines.append(f'R {addr} ../audit/{file}')
    _,embed,_,shard,_=list(layout())[1]
    start,table=header(ROOT/'build/headers'/shard)
    first=start+table['embed.weight']['data_offsets'][0]
    fetch(cache/'embedding',shard,first,first+10240,bos_digest)
    lines.append(f"W {embed+first} {cache/'embedding'}")
    for (lo,hi),path in regions.items():
        fetch(path,name,lo,hi,hashes[path.name])
        lines.append(f'W {base+lo} {path}')
    program(root)
    (root/'axi.txt').write_text('\n'.join(lines)+'\n')
    print('Verified BOS and',len(regions),'layer 0 ranges, bytes',10240+sum(b-a for a,b in regions),flush=True)

def symbols():
    # Require identical load segments before using a separate, unstripped
    # symbol table. The diagnostic ELF carries its own symbols.
    elf=executable if diagnostic else ROOT/'build/symbols.elf'
    if tiled and not profile:
        elf=executable.with_name(executable.stem+'-symbols.elf')
    if elf!=executable and list(segments(elf))!=list(segments(executable)):
        raise ValueError('symbol ELF differs from execution image')
    if tiled:
        # Offsets in words are asserted against TokenContext in fw/main.c.
        base,size=elf_symbols(elf,('context',))['context']
        offsets={'residual':(0,20480),'x':(20480,5120),'y':(25600,5120),'pre':(106240,4)}
        if size<4*4*(106240+4) or base<0x10000 or base+size>0x3e00000:
            raise ValueError('invalid tiled context array')
        return {key:(base+4*offset,4*words) for key,(offset,words) in offsets.items()}
    return elf_symbols(elf, ('residual','pre','x','y'))

def tensor(key):
    spec=t['layers.0.'+key]
    a,b=[h+v for v in spec['data_offsets']]
    lo,hi=next((start,end) for start,end in regions if start<=a and b<=end)
    ty=spec['dtype']
    data=np.memmap(regions[lo,hi],dtype={'BF16':'<u2','F32':'<f4'}.get(ty,'u1'),mode='r',offset=a-lo,shape=tuple(spec['shape']))
    if ty=='BF16':return (data.astype('<u4')<<16).view('<f4').astype(float)
    if ty=='F32':return data.astype(float)
    return data

def linear(name,x):
    w=tensor(name+'.weight')
    scale=tensor(name+'.scale').astype(int)-127
    z=q8(x).reshape(-1,32)
    out=[]
    for p in range(0,len(w),512):
        m=w[p:p+512]
        block=np.einsum('ijk,jk->ij',FP8[m].reshape(len(m),-1,32),z)
        out.append(np.ldexp(block,scale[p//32:p//32+len(m)//32].repeat(32,0)).sum(1))
    return bf(np.concatenate(out))

def norm(key,x):return bf(x*rms(x)*tensor(key+'.weight'))
def mix(op,x):
    key='hc_'+op+'_'
    a=tensor(key+'fn')@x.ravel()*rms(x.ravel())
    a=a*tensor(key+'scale').repeat([4,4,16])+tensor(key+'base')
    pre=sig(a[:4])+1e-6
    post=2*sig(a[4:8])
    m=a[8:].reshape(4,4)
    comb=np.exp(m-m.max(axis=1,keepdims=True))
    comb=comb/comb.sum(1,keepdims=True)+1e-6
    for i in range(20):
        if i:comb/=comb.sum(1,keepdims=True)+1e-6
        comb/=comb.sum(0,keepdims=True)+1e-6
    return pre,post,comb
def bos():
    e=(np.fromfile(cache/'embedding','<u2').astype('<u4')<<16).view('<f4').astype(float)
    res=np.tile(e,(4,1))
    pre,post,comb=mix('attn',res)
    x=norm('attn_norm',e)
    qr=norm('attn.q_norm',linear('attn.wq_a',x))
    q=linear('attn.wq_b',qr).reshape(64,512)
    kv=q8(norm('attn.kv_norm',linear('attn.wkv',x)))
    # At position zero RoPE is identity and the only other softmax term is the sink.
    score=q@kv/np.sqrt(512)
    sink=tensor('attn.attn_sink')
    m=np.maximum(sink,score)
    a=np.exp(score-m)
    o=bf(np.outer(bf(a)/(a+np.exp(sink-m)),kv))
    lo=[]
    for j,g in enumerate(q8(o).reshape(8,4096)):
        w=tensor('attn.wo_a.weight')[j*1024:(j+1)*1024]
        s=tensor('attn.wo_a.scale')[j*32:(j+1)*32].astype(int)-127
        dot=np.einsum('ijk,jk->ij',FP8[w].reshape(1024,-1,32),g.reshape(-1,32))
        lo.append(bf(np.ldexp(dot,s.repeat(32,0)).sum(1)))
    y=linear('attn.wo_b',np.concatenate(lo))
    res=bf(comb.T@res+post[:,None]*y)
    x=norm('ffn_norm',bf(pre@res))
    return x,res

def moe(x,hardware):
    g=tensor('ffn.gate.weight')
    raw=np.sqrt(np.logaddexp(0,g@x))
    b=tensor('ffn.gate.bias')
    ids=np.argsort(-raw-b,kind='stable')[:6].tolist()+[384]
    weights=list(1.5*raw[ids[:-1]]/raw[ids[:-1]].sum())+[1.]
    if hardware:
        _,_,ids,weights=routing(v.front_scores(x,g),b)
    print('Fixed-point selection' if hardware else 'Mathematical selection',ids,flush=True)
    total=np.zeros(5120)
    for e,alpha in zip(ids,weights):
        shared=e==384
        prefix='ffn.shared_experts.' if shared else f'ffn.experts.{e}.'
        def mat(key):
            w=tensor(prefix+key+'.weight')
            s=tensor(prefix+key+'.scale')
            return w, s.repeat(32,0) if shared else s
        gate,gm=v.projection(mat('w1'),quantize(x),shared)
        up,um=v.projection(mat('w3'),quantize(x),shared)
        if hardware:
            hidden=v.hidden(gate,up,alpha)
            total+=v.projection(mat('w2'),hidden,shared)[0]/v.UNIT
        else:
            gm=np.minimum(gm,10)
            hidden=quantize(bf(gm*sig(gm)*np.clip(um,-10,10)*alpha))
            total+=v.projection(mat('w2'),hidden,shared)[1]
    return bf(total),ids

def compare(table):
    def read(key,count):
        addr,size=table[key]
        assert size==count*4
        arr=np.fromfile(root/'state.bin','<f4',count=count,offset=addr).astype(float)
        assert len(arr)==count and np.isfinite(arr).all()
        return arr
    def report(label,actual,expected,limit):
        error=np.linalg.norm(actual-expected)/np.linalg.norm(expected)
        print(f'{label} relative L2 {error:.9g}, equal {np.count_nonzero(actual==expected)}/{actual.size}')
        assert error<limit
    # Independent path starting at the true embedding. No DUT inputs used here.
    x,res=bos()
    y,ids=moe(x,False)
    pre,post,comb=mix('ffn',res)
    end=bf(comb.T@res+post[:,None]*y)
    actual_x=read('x',5120)
    actual_y=read('y',5120)
    report('FFN input',actual_x,x,.005)
    report('FFN output',actual_y,y,.005)
    report('Next pre',read('pre',4),pre,.001)
    report('Block output',read('residual',20480).reshape(4,5120),end,.00047)
    # Separate bit-model check isolates the FFN from the attention error.
    fixed,chosen=moe(actual_x,True)
    assert sorted(ids)==sorted(chosen)
    np.testing.assert_array_equal(fixed,actual_y)
    if snapshot_tag:
        # Use this ELF's own symbol addresses. Linker layouts can differ.
        with (root/f'{snapshot_tag}-state.u32').open('wb') as f:
            for key in ('pre','x','y','residual'):
                addr,size=table[key]
                with (root/'state.bin').open('rb') as ram:
                    ram.seek(addr)
                    data=ram.read(size)
                if len(data)!=size:raise ValueError(f'truncated {key}')
                f.write(data)
    kind='instrumented' if profile else 'uninstrumented'
    print(f'PASS full-width BOS block 0, {kind} ELF, 5120/5120 FFN values match the fixed specification at observed input')

def check_profile(log):
    with (root/'phases.csv').open() as f:
        rows=list(csv.DictReader(f))
    expected=set('boot_embedding hc_attn norm index_compress quant8 wq_a wq_b wkv '
                 'attention_heads wo_a wo_b expand hc_ffn moe_gate moe_experts'.split())
    if len(rows)!=len(expected) or {r['phase'] for r in rows}!=expected:
        raise ValueError('missing or duplicate block-0 phase markers')
    # Count distinct aligned 32-bit words within each scalar stream.
    # RMS spans are separate even if their edge words happen to overlap.
    weight_reads={row['phase']:int(row['rd_weight']) for row in rows}
    gain_reads=0
    for key in ('attn_norm','attn.q_norm','attn.kv_norm','ffn_norm'):
        lo,hi=t[f'layers.0.{key}.weight']['data_offsets']
        gain_reads+=((h+lo)%4+hi-lo+3)//4
    if weight_reads['boot_embedding']!=2560 or weight_reads['norm']!=gain_reads:
        raise ValueError(f'unexpected packed scalar reads {weight_reads}, expected 2560 and {gain_reads}')
    print('PASS scalar weight reads at BOS',2560,'and RMSNorm',gain_reads)
    totals={}
    for line in log.splitlines():
        if line.startswith(('AXI cycles=', 'Burst latency=', 'LITE ')):
            totals.update((k,int(v)) for k,v in re.findall(r'(\w+)=(\d+)',line))
    kinds=('fetch','stack','work','kv','weight','other')
    fields=[f'{op}_{kind}' for op in ('rd','wr') for kind in kinds]
    for row in rows:
        for op,total in [('rd','reads'),('wr','writes')]:
            if sum(int(row[f'{op}_{k}']) for k in kinds)!=int(row[total]):
                raise ValueError(f"unclassified {total} in {row['phase']}")
    for field in ('cycles','reads','writes','bursts','beats','bus_window',*fields):
        value=sum(int(row[field]) for row in rows)
        actual=totals.get(field)
        if not os.getenv('DS_BURST') and field in ('bursts','beats','bus_window'):
            actual=0
        if value!=actual:
            raise ValueError(f'phase {field} sum {value} differs from AXI total {actual}')
    print((root/'phases.csv').read_text(),end='')
    print('PASS phase sums match AXI totals. Instrumented cycles include marker overhead.')

if __name__=='__main__':
    if profile:
        subprocess.run(['make','PYTHON='+sys.executable,str(executable.relative_to(ROOT))],cwd=ROOT,check=True)
        (root/'phases.csv').unlink(missing_ok=True)
    prepare()
    table=symbols()
    (root/'state.bin').unlink(missing_ok=True)
    directory={'word':'burst-word','discard':'burst-discard'}.get(cache_mode,'burst')
    binary=f'build/{directory}/Vds_soc_burst'
    if mix_mode:binary='build/prefill/Vds_soc_burst'
    if mix_mode=='stack':binary='build/stack/Vds_soc_burst'
    print('Simulator',binary if os.getenv('DS_BURST') else 'compact','firmware',executable.name,flush=True)
    result=subprocess.run([ROOT/(binary if os.getenv('DS_BURST') else 'build/axi/Vds_soc_axi'),root,'--capture-layer0'],cwd=ROOT.parent,
                          stderr=subprocess.PIPE if profile else None,text=True,
                          env=dict(os.environ,DS_LIMIT='2500000000'))
    if profile:print(result.stderr,file=sys.stderr,end='')
    result.check_returncode()
    if profile:check_profile(result.stderr)
    compare(table)
