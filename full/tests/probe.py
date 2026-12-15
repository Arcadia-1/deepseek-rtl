"""End-to-end first attention projection from genuine BOS embedding via RV32."""
from pathlib import Path
import sys,struct,subprocess,json,hashlib,os
import numpy as np
sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'deploy'))
from image import ROOT,header,segments
from run import URL
from physical import layout,program
digests={
    'embed.weight': 'd1226f4f5eddd940a83c541d8b06ec19cf8c8111d759276710868d6e7ba21242',
    'layers.0.attn_norm.weight':'13b97924715cab3c2689fcb87bf787154154a2713e4db13d56d93fc9b393739c',
    'layers.0.attn.wq_a.weight':'6d7fa547f6dccd83bb8e009d20c38d2fb29d3e2244e8296bf198f9c1cc91c4ad',
    'layers.0.attn.wq_a.scale':'38560efaffe5b411a7f262bb4962de716b1b4af6c040d53f22de3e58df4fc8d8'
}
axi='--axi' in sys.argv
physical={i:p for i,p,_,_,_ in layout()}
rows=[]

backend='burst' if os.getenv('DS_BURST') else 'axi'
work=ROOT/'build'/(backend+'-probe' if axi else 'probe')
work.mkdir(exist_ok=True,parents=True)
if axi:program(work)
mem=[]
def add(addr,name,blob):
    (work/name).write_bytes(blob)
    mem.append(f'R {addr} {name}')
for name,addr,data in segments(ROOT/'build/probe.elf'):add(addr,name,data)
add(0x5800000,'prompt.bin',struct.pack('<4I',1,1,5120,0))
desc=bytearray(16*47363)
def get(shard,key,limit=None):
    name=f'model-{shard:05d}-of-00048.safetensors'
    base,h=header(ROOT/'build/headers'/name)
    start,end=h[key]['data_offsets']
    addr=base+start
    n=min(limit,end-start) if limit else end-start
    if not 0<n<=7_000_000:raise ValueError(key)
    file=work/key
    if not file.exists():
        blob=subprocess.check_output(['curl','-fsSL','--retry','3','--max-filesize',str(max(1<<20,n)),
            '--range',f'{addr}-{addr+n-1}',URL+name])
        if len(blob)!=n:raise ValueError((key,len(blob),n))
        file.write_bytes(blob)
    blob=file.read_bytes()
    assert len(blob)==n
    if hashlib.sha256(blob).hexdigest()!=digests[key]:raise ValueError(f'wrong bytes: {key}')
    print(key,n,digests[key],flush=True)
    if axi:
        rows.append(f'W {physical[shard]+addr} {file}')
        return (shard<<40)+addr,blob
    # Rebase each range to a different logical slot. No other tensor bytes are present.
    slot=len([s for s in mem if s.startswith('W ')])+1
    mem.append(f'W {slot} {file}')
    return slot<<40,blob
e,emb=get(2,'embed.weight',10240)
n,norm=get(3,'layers.0.attn_norm.weight')
w,W=get(3,'layers.0.attn.wq_a.weight')
s,S=get(3,'layers.0.attn.wq_a.scale')
struct.pack_into('<Q',desc,0,e);struct.pack_into('<Q',desc,3*16,n)
struct.pack_into('<QQ',desc,11*16,w,s)
add(0x4000000,'tensors.bin',desc)
(work/('axi.txt' if axi else 'memory.txt')).write_text('\n'.join(mem+rows)+'\n')
env=dict(os.environ,DS_STALL='1',DS_LIMIT='400000000')
sim=('build/burst/Vds_soc_burst' if os.getenv('DS_BURST') else 'build/axi/Vds_soc_axi') if axi else 'build/obj/Vds_soc'
res=subprocess.run([ROOT/sim,work],cwd=ROOT.parent,capture_output=True,text=True,env=env)
print(res.stderr.strip(),flush=True);res.check_returncode()
if axi and os.getenv('DS_BURST'):
    import re
    window=int(re.search(r'bus_window=(\d+)',res.stderr)[1])
    ratio=len(W)/(32*window)
    assert 0.80<=ratio<=1.0,ratio
    print(f'PASS Q-A matrix payload={len(W)} window={window} bytes/cycle={len(W)/window:.3f} utilization={ratio:.3%}')
capture=np.array([int(x.split()[1]) for x in res.stdout.splitlines() if x.startswith('TOKEN ')],dtype='<u4').view('<f4')
assert len(capture)==11520
before,after,out=np.split(capture,[5120,10240])
def bf(buf):return (np.frombuffer(buf,'<u2').astype('<u4')<<16).view('<f4').astype(float)
def rb(v):
    u=v.astype('<f4').view('<u4')
    return ((u+32767+((u>>16)&1))&0xffff0000).view('<f4')
x=bf(emb)
ref=rb(x/np.sqrt(np.mean(x*x)+1e-20)*bf(norm))
def err(x,y):return float(np.linalg.norm(x-y)/np.linalg.norm(y))
assert err(before,ref)<.003
cb=np.array([(i%8)/512 if i<8 else (1+i%8/8)*2.**(i//8-7) for i in range(127)])
v=before.astype(float).reshape(-1,32)
scale=2.**np.ceil(np.log2(np.maximum(.0001,np.max(abs(v),axis=1))/448))
a=abs(v)/scale[:,None]
hi=np.clip(np.searchsorted(cb,a),1,126);mid=(cb[hi]+cb[hi-1])/2
q=cb[hi-1+((a>mid)|((a==mid)&(hi%2==0))).astype(int)]*np.sign(v)*scale[:,None]
np.testing.assert_array_equal(q.ravel(),after)
codes=np.frombuffer(W,'u1').reshape(1280,160,32)
weight=cb[codes&127]*np.where(codes>=128,-1,1)
ex=np.frombuffer(S,'u1').astype(int).reshape(40,160).repeat(32,axis=0)-127
expected=np.ldexp(np.einsum('ijk,jk->ij',weight,q),ex).sum(1).astype('<f4')
assert np.isfinite(out).all() and np.max(abs(out))>0
assert err(out,expected)<1e-6
print('PASS BOS -> RMSNorm -> dynamic E4M3 -> 1280x5120 wq_a',
      'rms_relative_l2=',err(before,ref),'quantized_mismatches=',np.count_nonzero(after!=q.ravel()),
      'projection_relative_l2=',err(out,expected),'FP32_equal=',np.count_nonzero(out==expected))

if '--projection' in sys.argv:
    if not axi or not os.getenv('DS_BURST'):
        raise ValueError('projection comparison requires the burst probe')
    from projection_real import compare
    compare(work,rows,rb(out),physical[3]+(w&((1<<40)-1)))
