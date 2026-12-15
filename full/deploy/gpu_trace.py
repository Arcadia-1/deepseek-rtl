"""Run the pinned DeepSeek backbone on exactly the token IDs in prompt.bin."""
import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import struct
import sys

from run import FILES, REF, REV, sha
from traces import EOS, LAYERS, STREAMS, finish, prompt

sys.path.insert(0, str(REF))
import torch
import torch.distributed as dist
from safetensors.torch import load_model
from transformers import AutoTokenizer
from model import ModelArgs, Transformer


@torch.inference_mode()
def generate(tp, prompt_file, out, rank, world):
    # Use the same initialization and full-vocabulary head as generate.py.
    # No speculative decoding or synthetic EOS appended after the last row.
    torch.cuda.memory._set_allocator_settings("expandable_segments:True")
    torch.set_default_dtype(torch.bfloat16)
    torch.set_num_threads(8)
    torch.manual_seed(33377335)
    ids,budget,width,vocab = prompt(prompt_file)
    args = ModelArgs(**json.loads((REF/'config.json').read_text()))
    if (width,vocab,LAYERS,STREAMS)!=(args.dim,args.vocab_size,args.n_layers,args.hc_mult):
        raise ValueError('prompt or configuration is not full-width 1214')
    if (tp/'revision.txt').read_text().strip()!=REV:
        raise ValueError('wrong tensor-parallel checkpoint revision')
    for name in ('tokenizer.json','tokenizer_config.json'):
        if sha(tp/name)!=FILES[name][1]:
            raise ValueError('tokenizer differs from the pinned release')
    checkpoint = tp/f'model{rank}-mp{world}.safetensors'
    tokenizer = AutoTokenizer.from_pretrained(str(tp),local_files_only=True)
    if tokenizer.eos_token_id!=EOS or len(tokenizer)!=vocab:
        raise ValueError('unexpected vocabulary or EOS')
    args.temperature = 0.0
    args.max_batch_size = 1
    args.max_seq_len = max(args.max_seq_len, (len(ids)+budget+127)//128*128)
    if rank==0:
        out.mkdir(parents=True,exist_ok=False)
        (out/'prompt.bin').write_bytes(struct.pack('<III',len(ids),budget,width)+ids.tobytes())
    with torch.device("cuda"):
        model = Transformer(args,tokenizer)
    load_model(model,str(checkpoint),strict=True)
    model.eval()
    torch.set_default_device("cuda")
    with ExitStack() as stack:
        if rank==0:
            tokens = stack.enter_context((out/'tokens.log').open('x'))
            logits = stack.enter_context((out/'logits.f32').open('xb'))
            states = stack.enter_context((out/'residuals.f32').open('xb'))
            outputs = []

            def capture(layer, inputs, result):
                if layer is not model.layers[len(outputs)]:
                    raise RuntimeError('out-of-order decoder block')
                # Block.forward returns the four post-FFN streams and the
                # next pre coefficients. Copy only the final input position.
                state = result[0][0,-1]
                if tuple(state.shape)!=(STREAMS,width):
                    raise RuntimeError('unexpected block output')
                outputs.append(state.float().clone())

            for layer in model.layers:
                stack.callback(layer.register_forward_hook(capture).remove)
        start = 0
        x = torch.tensor([ids.tolist()],dtype=torch.long,device='cuda')
        for _ in range(budget):
            next_id,row,_hidden = model(x,start)
            if tuple(row.shape)!=(1,vocab) or row.dtype!=torch.float32:
                raise RuntimeError('expected gathered FP32 logits')
            token = next_id.item()
            if world>1:
                # Stop all ranks at the same EOS, including the last step.
                agreed = next_id.clone()
                dist.broadcast(agreed,src=0)
                if token!=agreed.item():
                    raise RuntimeError('inconsistent ranks')
            if rank==0:
                if len(outputs)!=LAYERS:
                    raise RuntimeError('missing block outputs')
                torch.stack(outputs).cpu().numpy().astype('<f4',copy=False).tofile(states)
                outputs.clear()
                row.cpu().numpy().astype('<f4',copy=False).tofile(logits)
                print('TOKEN',token,file=tokens,flush=True)
            if token==EOS:
                break
            start += x.shape[1]
            x = next_id.reshape(1,1)
    if world>1:
        dist.barrier()
    if rank==0:
        trace = finish(out,'gpu')
        print(f'Captured {len(trace.tokens)} predictions at TP{world}, revision {REV}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--tp',type=Path,required=True)
    parser.add_argument('--prompt-file',type=Path,required=True)
    parser.add_argument('--out',type=Path,required=True)
    args = parser.parse_args()
    world = int(os.environ.get('WORLD_SIZE','1'))
    rank = int(os.environ.get('RANK','0'))
    torch.cuda.set_device(int(os.environ.get('LOCAL_RANK','0')))
    if world>1:
        dist.init_process_group('nccl')
    try:
        generate(args.tp,args.prompt_file,args.out,rank,world)
    finally:
        if dist.is_initialized():
            dist.destroy_process_group()


if __name__=='__main__':
    main()
