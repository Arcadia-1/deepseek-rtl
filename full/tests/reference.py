"""Independent NumPy text graph for the 32-wide, 40-layer regression.

Read tensors by name, not the RV32 pointer table. No RTL outputs, emulated CPU
or firmware code enter this calculation. Run both the documented MoE fixed-point
specification and a continuous mathematical MoE, with a full sort for routing.
"""
import json
import sys
from pathlib import Path
import numpy as np

sys.path.insert(0,str(Path(__file__).resolve().parents[2]/'tests'))
from vectors import FP4,FP8,quantize
import vectors as v
from checkpoint import bf16 as bf, routing

def sig(x):
    return 1/(1+np.exp(-x))

def rms(x):
    return 1/np.sqrt(np.mean(x*x,axis=-1,keepdims=True)+1e-20)

def q8(x):
    codes,ex=quantize(x)
    return np.ldexp(FP8[codes],ex.astype(int).repeat(32)-127).reshape(x.shape)

def nearest(x,table):
    dist=abs(x[...,None]-table)
    # For exact midpoints, prefer the even code.
    i=dist.argmin(-1)
    j=np.minimum(i+1,len(table)-1)
    return table[np.where((i%2==1)&(abs(x-table[i])==abs(x-table[j])),j,i)]

def q4(x,group):
    a=abs(x.reshape(-1,group))
    s=a.max(1,keepdims=True)/6
    s=nearest(np.maximum(s,1/512),FP8[:127]) if group==16 else 2**np.ceil(np.log2(np.maximum(s,2.**-126)))
    return bf(np.sign(x)*(nearest(a/s,FP4[:8])*s).reshape(x.shape))

class Reference:
    def __init__(self,directory,hardware):
        self.hardware=hardware
        self.spec=json.loads((directory/'spec.json').read_text())
        self.buf=(directory/'fixture.bin').read_bytes()
        self.freq=np.fromfile(directory/'rope.bin','<f4').reshape(2,-1,4,2)
        self.mult=np.fromfile(directory/'hash.bin','<u8',count=8).reshape(2,4)
        self.primes=np.fromfile(directory/'hash.bin','<u4',offset=64).reshape(2,24)
        self.windows=[[] for _ in range(40)]
        self.pending={}
        self.cache={i:[] for i in (2,8,14,20)}
        self.keys={i:[] for i in self.cache}
        self.ids=[]

    def tensor(self,key):
        off,shape,kind=self.spec[key]
        dtype={'BF16':'<u2','F32':'<f4'}.get(kind,'u1')
        data=np.frombuffer(self.buf,dtype,count=int(np.prod(shape)),offset=off).reshape(shape)
        if kind=='BF16':
            return (data.astype('<u4')<<16).view('<f4').astype(float)
        if kind=='F32':return data.astype(float)
        if kind=='F8_E8M0':return data.astype(int)-127
        scale=self.tensor(key[:-6]+'scale').repeat(32,axis=-1)
        if kind=='I8':
            v=FP4[np.stack((data&15,data>>4),axis=-1).reshape(len(data),-1)]
        else:
            v=FP8[data]
            if len(scale)!=len(v):scale=scale.repeat(32,axis=0)
        return np.ldexp(v,scale)

    def get(self,name):
        return self.tensor(self.prefix+name)

    def fc(self,name,x):
        return bf(self.get(name+'.weight')@q8(x))

    def norm(self,name,x):
        return bf(self.get(name+'.weight')*x*rms(x))

    def rope(self,x,pos,yarn,inverse=False):
        c,s=self.freq[int(yarn),pos].T.astype(float)
        v=x[-8:].reshape(4,2)
        a,b=v.T
        if inverse:s=-s
        return np.r_[x[:-8],bf(np.stack((a*c-b*s,a*s+b*c),1).ravel())]

    def engram(self,x,i):
        which=int(i==14)
        ids=(self.ids[::-1]+[2]*3)[:4]
        hashes=np.bitwise_xor.accumulate(self.mult[which]*np.array(ids,dtype='uint64'))
        primes=self.primes[which].astype('uint64')
        rows=np.cumsum(primes)-primes+hashes[1:].repeat(8)%primes
        emb=self.get('engram.embed.weight')[rows]
        out=self.fc('engram.wkv',emb.ravel()).reshape(5,32)
        k=out[:4]
        weights=self.get('engram.q_weight')*self.get('engram.k_weight')
        z=(x*k*weights).sum(-1,keepdims=True)*rms(x)*rms(k)/np.sqrt(32)
        gate=sig(np.copysign(np.sqrt(np.maximum(abs(z),1e-6)),z))
        return bf(x+gate*out[-1])

    def attention(self,x,i,pos):
        src=max((s for s in self.cache if s<=i),default=None)
        qr=self.norm('attn.q_norm',self.fc('attn.wq_a',x))
        q=self.rope(self.fc('attn.wq_b',qr),pos,i>=2)
        kv=self.norm('attn.kv_norm',self.fc('attn.wkv',x))
        self.windows[i].append(q8(self.rope(kv,pos,i>=2)))
        context=self.windows[i][-2:]
        if i in self.cache:
            v=self.get('attn.compressor.wkv.weight')@x
            if i!=20:
                score=self.get('attn.compressor.wgate.weight')@x
                if pos%2:
                    old,gate=self.pending[i]
                    ratio=sig(gate-score)
                    v=old*ratio+v*(1-ratio)
                else:
                    self.pending[i]=v,score
                    v=None
            if v is not None:
                latent=self.norm('attn.compressor.norm',bf(v))
                key=self.norm('attn.indexer.k_norm',bf(self.get('attn.indexer.wk.weight')@latent))
                first=pos-int(i!=20)
                self.keys[i].append(q4(self.rope(key,first,True),32))
                self.cache[i].append(q4(self.rope(latent,first,True),16))
        if src is not None and self.cache[src]:
            if i in (2,8,14,20,24,28,32,36):
                iq=q4(self.rope(self.fc('attn.indexer.wq_b',qr),pos,True),32)
                wt=bf(bf(self.get('attn.indexer.weights_proj.weight')@x)/np.sqrt(32))
                scores=np.maximum(bf(np.array(self.keys[src])@iq),0)*wt
                if i==20:
                    ranks=scores.copy()
                    ranks[-1]=np.inf
                    self.candidates=np.argsort(-ranks,kind='stable')[:2]
                if i>20:scores[~np.isin(np.arange(len(scores)),self.candidates)]=-np.inf
                self.chosen=int(np.argmax(scores))
            context.append(self.cache[src][self.chosen])
        context=np.asarray(context)
        scores=np.r_[context@q/np.sqrt(32),self.get('attn.attn_sink')]
        a=np.exp(scores-scores.max())
        out=bf((bf(a[:-1])@context)/a.sum())
        o=self.rope(out,pos,i>=2,True)
        return self.fc('attn.wo_b',self.fc('attn.wo_a',o))

    def chip_moe(self,x):
        g=self.get('ffn.gate.weight')
        if max(abs(x))>=32: score=np.sqrt(np.logaddexp(0,g@x))
        else:score=v.front_scores(x,g)
        _,_,ids,alphas=routing(score,self.get('ffn.gate.bias'))
        xq=quantize(x)
        result=0
        for e,coeff in zip(ids,alphas):
            shared=e==384
            path=self.prefix+('ffn.shared_experts.' if shared else f'ffn.experts.{e}.')
            def matrix(name):
                key=path+name
                off,shape,_=self.spec[key+'.weight']
                w=np.frombuffer(self.buf,'u1',count=int(np.prod(shape)),offset=off).reshape(shape)
                s=self.tensor(key+'.scale')+127
                if shared:s=s.repeat(32,axis=0)
                return w,s
            gate,_=v.projection(matrix('w1'),xq,shared)
            up,_=v.projection(matrix('w3'),xq,shared)
            z=v.hidden(gate,up,coeff)
            result=result+v.projection(matrix('w2'),z,shared)[0]
        return bf(result/v.UNIT)

    def moe(self,x):
        if self.hardware:return self.chip_moe(x)
        raw=np.sqrt(np.logaddexp(0,self.get('ffn.gate.weight')@x))
        order=np.argsort(-raw-self.get('ffn.gate.bias'),kind='stable')[:6]
        coeff=1.5*raw[order]/raw[order].sum()
        result=np.zeros(32)
        for e,alpha in zip([*order,384],[*coeff,1.]):
            path='ffn.shared_experts.' if e==384 else f'ffn.experts.{e}.'
            g=np.minimum(self.fc(path+'w1',x),10.)
            u=np.clip(self.fc(path+'w3',x),-10.,10.)
            z=bf(alpha*g*sig(g)*u)
            result+=self.fc(path+'w2',z)
        return bf(result)

    def step(self,token):
        self.layer_states=[]
        pos=len(self.ids)
        self.ids.append(token)
        x=np.tile(self.tensor('embed.weight')[token],(4,1))
        pre=np.array([1.,0.,0.,0.])
        for i in range(40):
            self.prefix=f'layers.{i}.'
            if i in (1,14):x=self.engram(x,i)
            for op in ('attn','ffn'):
                sub=self.norm(op+'_norm',bf(pre@x))
                key='hc_'+op+'_'
                a=(self.get(key+'fn')@x.ravel())*rms(x.ravel())
                a=a*self.get(key+'scale').repeat([4,4,16])+self.get(key+'base')
                pre=sig(a[:4])+1e-6
                post=2*sig(a[4:8])
                comb=np.exp(a[8:].reshape(4,4))
                comb=comb/comb.sum(1,keepdims=True)+1e-6
                for it in range(20):
                    if it:comb/=comb.sum(1,keepdims=True)+1e-6
                    comb/=comb.sum(0,keepdims=True)+1e-6
                y=self.attention(sub,i,pos) if op=='attn' else self.moe(sub)
                x=bf(comb.T@x+post[:,None]*y)
            self.layer_states.append(x.copy())
        self.prefix=''
        return self.tensor('head.weight')@self.norm('norm',bf(pre@x))

def expected(directory,hardware=True,states=None):
    model=Reference(directory,hardware)
    length,budget,width,*ids=np.fromfile(directory/'prompt.bin','<u4').tolist()
    assert width==32 and length==len(ids)
    logits=[]
    for token in ids:out=model.step(token)
    for i in range(budget):
        logits.append(out)
        if states is not None:states.append(model.layer_states)
        token=int(out.argmax())
        if token==1 or i+1==budget:break
        out=model.step(token)
    return np.array(logits)
