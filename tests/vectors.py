"""Generate complete input streams and two independent numerical references.

The exact oracle uses decoded floating-point values, blockwise dot products
and the chip's documented rounding points. A second, mathematical path uses
BF16 projections, continuous SiLU and unrounded route scores.
"""
import argparse
import json
from pathlib import Path
import struct
import numpy as np
from checkpoint import BUILD, Layer0, REV, bf16, stimulus, routing

FP4 = np.array([0,.5,1,1.5,2,3,4,6,0,-.5,-1,-1.5,-2,-3,-4,-6])
FP8 = np.array([(-1 if x&128 else 1)*(
    (x%8)/512 if (x&120)==0 else (1+(x%8)/8)*2.**(((x>>3)&15)-7))
    for x in range(256)])
FP8[[127,255]]=np.nan
WIRE = np.dtype([('data','<u8'),('scale','u1')])
UNIT=1<<24

def quantize(x):
    v = x.reshape(-1,32)
    e = np.ceil(np.log2(np.maximum(1.e-4,np.abs(v).max(1))/448)).astype(int)
    a = np.ldexp(np.abs(v),-e[:,None])
    # Search the entire finite positive FP8 codebook. Resolve ties to even.
    hi = np.clip(np.searchsorted(FP8[:127],a),1,126)
    mid = (FP8[hi]+FP8[hi-1])/2
    ids = np.where((a>mid)|((a==mid)&(hi%2==0)),hi,hi-1)
    return (ids+128*(v<0)).astype('u1').reshape(-1),(127+e).astype('u1')

def nearest(x):
    return np.copysign(np.floor(np.abs(x)+.5),x).astype(np.int64)

def as_bf(x):
    # Binary64 to eight significant bits without an intermediate FP32 rounding.
    _,exponent=np.frexp(x)
    return np.ldexp(np.rint(np.ldexp(x,8-exponent)),exponent-8)

def projection(mat, inp, shared, fp_inp=None):
    w, scales = mat
    if shared:
        decoded=FP8[w]
    else:
        decoded=FP4[np.stack((w&15,w>>4),axis=-1).reshape(w.shape[0],-1)]
    weights=decoded.reshape(len(w),-1,32)
    def blocks(a):
        values, exponents=a
        products=np.einsum('ijk,jk->ij',weights,FP8[values].reshape(-1,32))
        return np.ldexp(products,scales.astype(int)+exponents.astype(int)-254)
    partial=blocks(inp)
    assert np.isfinite(partial).all()
    fixed=nearest(partial*UNIT).sum(1)
    # BF16 output for the high-level model. FP64 sum avoids library-specific
    # accelerator reduction order. This is not an official GPU kernel run.
    baseline=bf16((partial if fp_inp is None else blocks(fp_inp)).sum(1))
    return as_bf(fixed).astype(np.int64),baseline

def hidden(gate,up,alpha):
    g=nearest(np.minimum(gate,10*UNIT)/16)
    u=nearest(np.clip(up,-10*UNIT,10*UNIT)/16)
    # Interpolate between directly evaluated samples (no RTL ROM reads).
    def point(i):
        v=i/64.
        return np.rint((1<<20)*v/(1+np.exp(v)))
    p=np.minimum(np.abs(g)/16384.,1024)
    k=np.floor(p)
    corr=np.floor(point(k)*(1-(p-k))+point(k+1)*(p-k)+.5)
    silu=np.where(p>=1024,0,np.maximum(0,g)-corr).astype(np.int64)
    # Use Python integers for the Q55 product, which can exceed int64.
    def weight(x):
        prod=int(x)*alpha
        return (-1 if prod<0 else 1)*((abs(prod)+(1<<30))>>31)
    z=np.array([weight(x) for x in silu*u],dtype=np.int64)
    return quantize(as_bf(z/UNIT))

def packets(matrix, shared):
    w,s=matrix
    step=8 if shared else 4
    r=np.empty((len(w),w.shape[1]//step),dtype=WIRE)
    r['data']=np.ascontiguousarray(w).view('<u8' if shared else '<u4')
    r['scale']=np.repeat(s,4,axis=1)
    return r

def fake_expert(rng,h,f,idx,mode):
    shared=idx==384
    for n,k in ((f,h),(f,h),(h,f)):
        if shared:
            w=rng.integers(0,254,(n,k),dtype='u1')
            w[w>=127]+=1
            base=114
        else:
            w=rng.integers(0,256,(n,k//2),dtype='u1')
            base=119
        s=rng.integers(base-2,base+4,(n//32 if shared else n,k//32),dtype='u1')
        if mode=='limit':
            s[:]=127
        if mode=='tiny':
            s[:]=0
        yield w, s.repeat(32,0) if shared else s

def front_scores(x,w):
    # Quantize each BF16 operand at the external interface. These stimuli
    # have dot products well inside int64 even in Q48.
    logits=nearest(w*UNIT) @ nearest(x*UNIT)
    assert np.all(logits<40*UNIT**2)
    index,rem=np.divmod(logits,2**42)
    def sample(i):
        return np.rint(np.sqrt(np.logaddexp(0.,i/64.))*(1<<20)).astype(np.int64)
    base=sample(index)
    adj=sample(index+1)-base
    interp=(base<<16)+adj*(rem>>26)
    return np.where(index < -1536,0,(interp+(1<<19))>>20)/65536.

def bf_codes(x):
    return (np.asarray(x,dtype='<f4').view('<u4')>>16).astype('<u2')

def one(name,h,f,seed,mode='normal'):
    rng=np.random.default_rng(seed)
    full=mode=='real'
    native=mode in ('real','native','bounds')
    if full:
        layer=Layer0()
        x=stimulus()
        s,b=layer.gate(x)
        wg=layer.gate_w
    else:
        x=bf16(rng.normal(size=h))
        s=np.sqrt(np.logaddexp(0.,rng.normal(size=384)))
        b=rng.normal(0,1,size=384)
        if mode=='zero': x.fill(0)
        if mode=='limit':
            s[:]=0; s[383]=65535.9; b[:]=-32768; b[383]=32767
        if mode=='tie':
            s[:]=1; b[:]=-2; s[0]=2; b[0]=-3; b[222]=1
        if mode=='raw':
            s[:]=65535; b[:]=-32768; b[0:6]=32767
        if native:
            wg=bf16(rng.normal(0,1/np.sqrt(h),(384,h)))
            if mode=='bounds':
                x.fill(1)
                wg.fill(0)
                wg[:,0]=np.linspace(-30,30,384)
                wg=bf16(wg)
                wg[:2,:2]=[[20.,19.75],[-20.,-19.75]]
                b.fill(0)
                b[1]=8 # include a large negative logit via selection bias
            s=np.sqrt(np.logaddexp(0.,wg@x))
    chip_s=front_scores(x,wg) if native else s
    raw,bias,ids,alpha=routing(chip_s,b)
    baseline_ids=np.argsort(-(s+b),kind='stable')[:6].tolist()
    if full:
        assert baseline_ids==ids[:6], (baseline_ids,ids)
    xq=quantize(as_bf(nearest(x*UNIT)/UNIT) if native else x)
    if mode=='codes':
        # Cover every finite E4M3FN activation including negative zero.
        xq=(np.resize(np.delete(np.arange(256,dtype='u1'),[127,255]),h),
            np.full(h//32,120,'u1'))
    y=np.zeros(h,dtype=np.int64)
    y_math=np.zeros(h,dtype=np.float64)
    path=BUILD/f'{name}.bin'
    with path.open('wb') as stream:
        stream.write(struct.pack('<16I',h,f+(int(native)<<31),*ids,*alpha))
        stream.write(bytes(10*h)) # patch the expected outputs after computing all seven
        if native:
            front=np.zeros((385,h),dtype=WIRE)
            front['data'][0]=bf_codes(x)
            front['data'][1:]=bf_codes(wg)
            front['data'][1:,-1]|=bias.astype('uint64')<<32
            front.tofile(stream)
        else:
            header=np.zeros(384,dtype=WIRE)
            header['data']=raw.astype('uint64') | (bias.astype('uint64')<<32)
            header.tofile(stream)
            packets((xq[0][None,:],xq[1][None,:]),True).tofile(stream)
        for idx,coeff in zip(ids,alpha):
            shared=idx==384
            w1,w3,w2=layer.expert(idx) if full else fake_expert(rng,h,f,idx,mode)
            g,gm=projection(w1,xq,shared)
            u,um=projection(w3,xq,shared)
            z=hidden(g,u,coeff)
            gm=np.minimum(gm,10)
            mix=1. if shared else 1.5*s[idx]/sum(s[ids[:6]])
            zm=quantize(bf16(mix*gm/(1+np.exp(np.clip(-gm,-100,100)))*np.clip(um,-10,10)))
            out,om=projection(w2,z,shared,zm)
            y+=out
            y_math+=om
            np.stack([packets(w1,shared),packets(w3,shared)],axis=1).tofile(stream)
            packets(w2,shared).tofile(stream)
        assert stream.tell()==64+10*h+9*((385*h if native else 384+h//8)+7*3*h*f//8)
        stream.seek(64)
        y.astype('<i8').tofile(stream)
        bf_codes(as_bf(y/UNIT)).tofile(stream)
    print(f"{name} H={h} F={f} selected={ids} alpha={alpha}",flush=True)
    if full:
        checksum=Path(__file__).resolve().parent/'fixtures/checkpoint-sha256.json'
        if layer.hashes!=json.loads(checksum.read_text()):
            raise ValueError('input weight hash mismatch')
        (BUILD/'checkpoint-sha256.json').write_text(json.dumps(layer.hashes,indent=2,sort_keys=True)+'\n')
        np.savez(BUILD/'reference.npz',math=bf16(y_math),exact=y,s=s,chip_s=chip_s,b=b,x=x,ids=ids,alpha=alpha,revision=REV)

if __name__=='__main__':
    a=argparse.ArgumentParser()
    a.add_argument('--checkpoint',action='store_true')
    if a.parse_args().checkpoint:
        one('real',5120,2304,1214,'real')
    else:
        for i,mode in enumerate(('normal','zero','tie','raw','limit','tiny','codes','normal','normal')):
            h,f=[(32,32),(64,32),(32,64),(96,64),(64,96),(128,64),(256,128),
                 (5120,32),(32,2304)][i]
            one(f'v{i}',h,f,6300+i,mode)
        one('v9',96,128,1214,'native')
        one('v10',32,32,1214,'bounds')
