"""Read selected layer-0 tensors from the pinned, public release with HTTP Range."""
from pathlib import Path
import hashlib
import json
import subprocess
import numpy as np

REV = "1589ebaad349c28fa53ee02584ff0b48c1728522"
URL = f"https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/resolve/{REV}/model-00003-of-00048.safetensors"
BUILD = Path(__file__).resolve().parents[1] / 'build'
CACHE = BUILD / REV

def fetch(begin, size):
    # A server ignoring Range must not trigger a multi-GB download.
    assert 0 < size <= 12*1024**2
    CACHE.mkdir(exist_ok=True, parents=True)
    dest = CACHE / f"{begin}-{size}"
    if not dest.is_file() or dest.stat().st_size != size:
        part = dest.with_suffix('.part')
        http = subprocess.check_output([
            "curl","-fsSL","--retry","3","--max-time","120","--range",
            f"{begin}-{begin+size-1}","--max-filesize",str(max(size,1<<20)),"-w","%{http_code}",
            "-o",str(part),URL],text=True)
        if http!='206' or part.stat().st_size != size:
            raise ValueError(f"invalid Range reply {http}, wanted {size} bytes")
        part.replace(dest)
    return dest.read_bytes()

class Layer0:
    def __init__(self):
        n = int.from_bytes(fetch(0,8),"little")
        self.base = n + 8
        self.info = json.loads(fetch(8,n))
        self.hashes = {}

    def tensor(self, name, shape, kind):
        name = 'layers.0.ffn.' + name
        desc = self.info[name]
        assert desc['shape']==list(shape) and desc['dtype']==kind, desc
        lo, hi = desc["data_offsets"]
        data = fetch(self.base+lo, hi-lo)
        self.hashes[name]=hashlib.sha256(data).hexdigest()
        dtype = {'BF16':'<u2','F32':'<f4'}.get(kind, 'u1')
        a = np.frombuffer(data,dtype).reshape(shape)
        if kind=='BF16':
            return (a.astype('<u4')<<16).view('<f4')
        return a

    def gate(self, x):
        w = self.tensor('gate.weight',(384,5120),'BF16')
        self.gate_w = w
        b = self.tensor('gate.bias',(384,),'F32')
        # Use FP64 accumulation for a deterministic host-side gate projection.
        logits = np.sum(w.astype(np.float64) * x,axis=1)
        return np.sqrt(np.logaddexp(0.,logits)),b.astype(np.float64)

    def expert(self, idx):
        shared = idx==384
        prefix = 'shared_experts' if shared else f'experts.{idx}'
        for name,n,k in [('w1',2304,5120),('w3',2304,5120),('w2',5120,2304)]:
            key = prefix+'.'+name
            scale = self.tensor(key+'.scale', (n//32 if shared else n,k//32),'F8_E8M0')
            weight = self.tensor(key+'.weight',(n,k if shared else k//2),'F8_E4M3' if shared else 'I8')
            if shared:
                scale = scale.repeat(32,axis=0)
            assert np.all(scale != 255)
            yield weight,scale

def bf16(x):
    u = np.asarray(x, dtype='<f4').view('<u4')
    return ((u + 0x7fff + ((u >> 16)&1)) & 0xffff0000).view('<f4').astype(np.float64)

def stimulus():
    return bf16(np.random.default_rng(1214).standard_normal(5120))

def routing(s,b):
    raw = np.rint(s*65536).astype(np.int64)
    bias = np.rint(b*65536).astype(np.int64)
    assert np.all((0<=raw)&(raw<2**32)) and np.all((-2**31<=bias)&(bias<2**31))
    ids = sorted(range(384), key=lambda i: (-int(raw[i]+bias[i]),i))[:6]
    denom = int(sum(raw[ids]))
    alpha = [(49152*int(raw[i])+denom//2)//denom if denom else 0 for i in ids]
    return raw,bias,ids+[384],alpha+[32768]

if __name__=='__main__':
    layer = Layer0()
    s,b = layer.gate(stimulus())
    _,_,ids,alphas = routing(s,b)
    print("selected",ids,alphas,flush=True)
    for i in ids:
        print(i,[(w.shape,int(t.min()),int(t.max())) for w,t in layer.expert(i)],flush=True)
    (BUILD/'checkpoint-sha256.json').write_text(json.dumps(layer.hashes,indent=2,sort_keys=True)+'\n')
