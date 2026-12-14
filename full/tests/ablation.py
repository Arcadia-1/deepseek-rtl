"""Hold prompts and all non-MoE operations fixed. Toggle only MoE rounding."""
from pathlib import Path
import csv
import numpy as np
from reference import Reference, bf, sig, v, routing, expected

class Study(Reference):
    def __init__(self, path, mode):
        super().__init__(path, True)
        self.mode = mode
        self.trace = []

    def moe(self, x):
        g = self.get('ffn.gate.weight')
        bias = self.get('ffn.gate.bias')
        raw = np.sqrt(np.logaddexp(0, g @ x))
        order = np.argsort(-raw-bias, kind='stable')[:6]
        if 'route' in self.mode:
            _, _, ids, weights = routing(raw if max(abs(x))>=32 or max(g@x)>=40 else v.front_scores(x,g),bias)
            factors = np.array(weights)/32768
        else:
            ids = [*order,384]
            factors = np.r_[1.5*raw[order]/raw[order].sum(),1.]
        result = 0
        for expert, alpha in zip(ids,factors):
            prefix = 'ffn.shared_experts.' if expert==384 else f'ffn.experts.{expert}.'
            gate = self.fc(prefix+'w1',x)
            up = self.fc(prefix+'w3',x)
            if 'activation' in self.mode:
                # Use the fixed SiLU datapath, with the selected route weights.
                # Isolate its effect by allowing real alpha in the final Q24 rounding.
                gq = v.nearest(np.minimum(gate,10)*2**20)
                uq = v.nearest(np.clip(up,-10,10)*2**20)
                p = np.minimum(abs(gq)/16384.,1024)
                j = np.floor(p)
                def correction(i):
                    return np.rint((1<<20)*(i/64)/(1+np.exp(i/64)))
                delta = np.floor(correction(j)*(1-(p-j))+correction(j+1)*(p-j)+.5)
                silu = np.where(p>=1024,0,np.maximum(0,gq)-delta)
                z = bf(v.nearest(silu*uq*alpha/65536)/v.UNIT)
            else:
                gate = np.minimum(gate,10)
                z = bf(alpha*gate*sig(gate)*np.clip(up,-10,10))
            result += self.fc(prefix+'w2',z)
        y = bf(result)
        if 'projection' in self.mode:
            y = self.chip_moe(x)
        self.trace.append((x.copy(),y.copy(),set(ids)))
        return y

def relative(a,b):
    return np.linalg.norm(a-b)/max(1e-20,np.linalg.norm(b))

path=Path('build/small')
prompt=np.fromfile(path/'prompt.bin','<u4')[3:].tolist()
baseline=expected(path,False)
ref=expected(path)
models={}
for mode in ('math','route','activation','route+activation','route+activation+projection'):
    model=Study(path,mode)
    outputs=np.array([model.step(t) for t in [*prompt,int(baseline[0].argmax())]])[-2:]
    models[mode]=model
    error=[relative(a,b) for a,b in zip(outputs,baseline)]
    print(mode,'logits relative L2',*[f'{x:.8f}' for x in error], 'greedy',outputs.argmax(1).tolist())
    if mode=='math':np.testing.assert_array_equal(outputs,baseline)
    if 'projection' in mode:np.testing.assert_array_equal(outputs,ref)
with Path('build/ablation.csv').open('w') as f:
    table=csv.writer(f,lineterminator='\n')
    table.writerow(['position','layer','input_rel_l2','moe_output_rel_l2','different_experts'])
    for i,((x,y,ids),(a,b,other)) in enumerate(zip(models['math'].trace,model.trace)):
        table.writerow([i//40,i%40,relative(a,x),relative(b,y),len(other-ids)])
        if not np.array_equal(b,y) and (i==0 or np.array_equal(x,a)):
            print('Same input, MoE output diverged',i//40,i%40,relative(b,y))
        if ids!=other:print('Expert set changed',i//40,i%40,sorted(ids-other),sorted(other-ids))
