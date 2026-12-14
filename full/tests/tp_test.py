"""Exercise the actual official converter on CPU. No inference or CUDA stubs."""
from pathlib import Path
import tempfile
import sys
import torch
from safetensors.torch import load_file,save_file

ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'deploy'))
from run import convert, REV

with tempfile.TemporaryDirectory() as d:
    root=Path(d)
    raw=root/'raw';raw.mkdir()
    real=ROOT/'build/probe'
    def read(name,dtype,*dims):
        return torch.frombuffer(bytearray((real/name).read_bytes()),dtype=dtype).reshape(*dims)
    # Include one real replicated matrix, its real scales and synthetic split tensors.
    wq=read('layers.0.attn.wq_a.weight',torch.float8_e4m3fn,1280,5120)
    sc=read('layers.0.attn.wq_a.scale',torch.float8_e8m0fnu,40,160)
    tensors={'layers.0.attn.wq_a.weight':wq,'layers.0.attn.wq_a.scale':sc,
             'layers.0.attn.wq_b.weight':torch.arange(256,dtype=torch.float32).reshape(32,8),
             'layers.0.attn.wo_b.weight':torch.arange(256,dtype=torch.float32).reshape(8,32),
             'layers.1.engram.embed.weight':torch.arange(72,dtype=torch.float32).reshape(9,8)}
    for i in range(8):
        tensors[f'layers.0.ffn.experts.{i}.w1.weight']=torch.full((32,16),i,dtype=torch.int8)
    save_file(tensors,raw/'split.safetensors')
    (raw/'tokenizer.json').write_text('{}')
    (raw/'tokenizer_config.json').write_text('{}')
    out=root/'converted'
    # The production disk check budgets 510 GB. This CPU test uses only one small shard.
    import run
    run.TOTAL=sum(p.stat().st_size for p in raw.iterdir())*10
    convert(raw,out,8)
    assert (out/'revision.txt').read_text().strip()==REV
    for i in range(8):
        a=load_file(out/f'model{i}-mp8.safetensors')
        assert torch.equal(a['layers.0.attn.wq_a.weight'].view(torch.uint8),wq.view(torch.uint8))
        assert torch.equal(a['layers.0.attn.wq_a.scale'].view(torch.uint8),sc.view(torch.uint8))
        assert torch.equal(a['layers.0.attn.wq_b.weight'],tensors['layers.0.attn.wq_b.weight'][i*4:i*4+4])
        assert torch.equal(a['layers.0.attn.wo_b.weight'],tensors['layers.0.attn.wo_b.weight'][:,i*4:i*4+4])
        assert a['layers.1.engram.embed.weight'].shape==(2,8)
        assert [key for key in a if '.experts.' in key]==[f'layers.0.ffn.experts.{i}.w1.weight']
        assert (a[f'layers.0.ffn.experts.{i}.w1.weight'].view(torch.int8)==i).all()
    print('PASS CPU converter: 8 rank files, real wq_a and scales, synthetic splits, FP4 ownership and Engram padding')
