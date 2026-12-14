"""Seeded reduced model for numerical regression. Only the test runner imports this."""
import json
import sys
from pathlib import Path
import numpy as np

sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'deploy'))
from image import ROOT, emit_image

class Fixture:
    def __init__(self,path):
        self.mapping={1:(path/'fixture.bin').resolve()}
        self.data=bytearray()
        self.spec={}
        self.rng=np.random.default_rng(1214)

    def address(self,name,shape,kind):
        rng=self.rng
        if kind=='BF16':
            if len(shape)==1 or name.endswith(('q_weight','k_weight')):
                # Exercise the alternate MoE gate through a large norm, without changing firmware.
                a=rng.uniform(.8,1.2,size=shape)*(64 if name=='layers.8.ffn_norm.weight' else 1)
            else:
                a=rng.normal(0,.08 if name!='embed.weight' else 1,size=shape)
            data=(a.astype('<f4').view('<u4')>>16).astype('<u2').tobytes()
        elif kind=='F32':
            data=rng.normal(0,.08,size=shape).astype('<f4').tobytes()
        elif kind=='F8_E8M0':
            lo=120 if '.experts.' in name else 121
            data=rng.integers(lo,lo+2,size=shape,dtype='u1').tobytes()
        elif kind=='I8':
            data=rng.integers(0,256,size=shape,dtype='u1').tobytes()
        else:
            code=rng.integers(0,64,size=shape,dtype='u1')
            data=((code&31)+40+((code>>5)<<7)).tobytes()
        self.data.extend(bytes(-len(self.data)%8))
        addr=len(self.data)
        self.spec[name]=[addr,shape,kind]
        self.data.extend(data)
        return (1<<40)+addr

if __name__=='__main__':
    out=ROOT/'build/small'
    out.mkdir(exist_ok=True,parents=True)
    weights=Fixture(out)
    emit_image(out,weights,[3,5],list(range(64)),2,small=True)
    weights.mapping[1].write_bytes(weights.data)
    (out/'spec.json').write_text(json.dumps(weights.spec))
