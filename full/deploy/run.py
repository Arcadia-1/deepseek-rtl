#!/usr/bin/env python3
"""Pinned 1214 deployment. GPU uses the official code, RTL uses only the raw shards."""
import argparse, hashlib, json, os, shutil, struct, subprocess, sys, tempfile
from pathlib import Path

HERE=Path(__file__).resolve().parent
ROOT=HERE.parent
REF=ROOT/'vendor/deepseek/inference'
REPO='deepseek-ai/DeepSeek-V4.1-Flash-1214'
REV='1589ebaad349c28fa53ee02584ff0b48c1728522'
URL=f'https://huggingface.co/{REPO}/resolve/{REV}/'
FILES=json.loads((HERE/'files.json').read_text())
TOTAL=sum(size for size,_ in FILES.values())

def run(cmd,cwd=ROOT):
    print('+',*cmd,flush=True)
    subprocess.run(list(map(str,cmd)),cwd=cwd,check=True)

def sha(file):
    h=hashlib.sha256()
    with file.open('rb') as f:
        for block in iter(lambda:f.read(8<<20),b''):h.update(block)
    return h.hexdigest()

def good(path,full):
    size,digest=FILES[path.name]
    return path.is_file() and path.stat().st_size==size and (not full or sha(path)==digest)

def space(path):
    while not path.exists():path=path.parent
    return shutil.disk_usage(path).free

def rest(raw):
    return sum(sz for n,(sz,_) in FILES.items() if not good(raw/n,False))

def fetch(raw,small=False):
    if not small and rest(raw)>space(raw):
        raise RuntimeError(f'raw weight files need {rest(raw):,} more bytes, available {space(raw):,}')
    raw.mkdir(parents=True,exist_ok=True)
    for name,(size,digest) in FILES.items():
        if small and name.endswith('.safetensors'):continue
        p=raw/name
        if p.exists():
            if not good(p,True):raise RuntimeError(f'existing file failed SHA-256: {p}')
            continue
        tmp=raw/(name+'.part')
        if not tmp.exists() or tmp.stat().st_size<size:
            run(['curl','-fL','--retry','5','-C','-','-o',tmp,URL+name])
        if tmp.stat().st_size!=size or sha(tmp)!=digest:raise RuntimeError(f'failed SHA-256: {tmp}')
        tmp.replace(p)
        print('verified',name,flush=True)

def headers(directory):
    directory.mkdir(exist_ok=True,parents=True)
    for file,(size,_) in FILES.items():
        if not file.endswith('.safetensors'):continue
        target=directory/file
        if target.is_file():
            with target.open('rb') as f:
                k,=struct.unpack('<Q',f.read(8))
                if 0<k<=2097152 and target.stat().st_size==k+8:
                    json.loads(f.read(k))
                    continue
            raise RuntimeError(f'unexpected existing header file {target}')
        def part(start,last):
            b=subprocess.check_output(['curl','-fsSL','--retry','4','--max-filesize','2097152',
                                     '--range',f'{start}-{last}',URL+file])
            if len(b)!=last-start+1:raise RuntimeError('HTTP Range unsupported')
            return b
        b=part(0,7);k,=struct.unpack('<Q',b)
        if not 0<k<=2097152:raise RuntimeError('invalid header length')
        body=part(8,k+7)
        h=json.loads(body)
        if k+8+max(t['data_offsets'][1] for name,t in h.items() if name!='__metadata__')!=size:
            raise RuntimeError('unexpected tensor boundaries '+file)
        target.write_bytes(b+body)

def check_raw(raw):
    for n in FILES:
        if not good(raw/n,True):raise RuntimeError('missing or corrupt '+str(raw/n))
    print('All 48 shard digests, tokenizers and index match the pinned release.')

def convert(raw,tp,mp):
    if tp.exists():raise RuntimeError(f'refusing to overwrite {tp}')
    if space(tp)<TOTAL:raise RuntimeError('insufficient free disk for converted checkpoint')
    tp.parent.mkdir(exist_ok=True,parents=True)
    work=Path(tempfile.mkdtemp(dir=tp.parent,prefix=f'tp{mp}-'))
    run([sys.executable,REF/'convert.py','--hf-ckpt-path',raw,'--save-path',work,
         '--model-parallel',mp,'--expert-dtype','fp4','--tokenizer-path',raw],cwd=REF)
    for i in range(mp):
        if not (work/f'model{i}-mp{mp}.safetensors').stat().st_size:raise RuntimeError('empty rank')
    (work/'revision.txt').write_text(REV+'\n')
    work.rename(tp)

def gpu_command(args,tp,input_file=None):
    cmd=[sys.executable,'-m','torch.distributed.run','--standalone',
         '--nproc-per-node',str(args.mp),str(REF/'generate.py'),'--ckpt-path',str(tp),
         '--config',str(REF/'config.json'),'--max-new-tokens',str(args.new),
         '--temperature',str(args.temperature),'--thinking-mode',args.mode]
    return cmd+(['--input-file',str(input_file)] if input_file else ['--interactive'])

def gpu(args,raw,tp):
    if args.plan:
        print(' '.join(gpu_command(args,tp,'<case.json>' if args.prompt else None)))
        return
    import torch
    if torch.cuda.device_count()<args.mp:
        raise RuntimeError(f'need {args.mp} CUDA devices, found {torch.cuda.device_count()}')
    if not tp.exists():
        if not args.prepare:raise RuntimeError('no converted checkpoint, use --prepare on the GPU machine')
        if space(raw)<rest(raw)+TOTAL: raise RuntimeError('need space for raw + converted weights')
        fetch(raw);convert(raw,tp,args.mp)
    if (tp/'revision.txt').read_text().strip()!=REV:raise RuntimeError('wrong revision')
    for i in range(args.mp):
        if not (tp/f'model{i}-mp{args.mp}.safetensors').is_file():raise RuntimeError('missing rank file')
    if not args.prompt:return run(gpu_command(args,tp),cwd=REF)
    with tempfile.TemporaryDirectory() as tmp:
        case=Path(tmp)/'case.json'
        case.write_text(json.dumps(dict(messages=[dict(role='user',content=args.prompt)]),ensure_ascii=False))
        run(gpu_command(args,tp,case),cwd=REF)

def generate_rtl(binary, image, budget, vocab, *, axi, env=None):
    from completion import EOS, require_halt, token_ids
    # Drain stderr live even on long runs. Tokens are provisional until
    # the processor halts and the bus model finishes its own checks.
    summaries=[]
    with tempfile.TemporaryFile(mode='w+t') as tokens:
        with subprocess.Popen([binary,image],cwd=ROOT.parent,env=env,
                              stdout=tokens,stderr=subprocess.PIPE,text=True) as proc:
            for line in proc.stderr:
                sys.stderr.write(line)
                if line.startswith(('cycles=', 'AXI cycles=')):
                    summaries.append(line)
            if proc.wait():
                raise RuntimeError(f'RTL simulation failed (exit {proc.returncode})')
        tokens.seek(0)
        result=token_ids(tokens,budget,vocab)
    require_halt(summaries,len(result),axi=axi)
    if result[-1]==EOS:result.pop()
    return result

def rtl(args,raw):
    from tokenizers import Tokenizer
    destination=raw.parent/'image'
    if args.action=='image' and destination.exists():
        raise RuntimeError(f'refusing to overwrite {destination}')
    if args.prepare:fetch(raw)
    else:check_raw(raw)
    is_axi=args.action in ('axi','burst')
    binary='build/axi/Vds_soc_axi' if is_axi else 'build/obj/Vds_soc'
    if args.action=='burst':
        top='stack' if args.stack else 'prefill' if args.prefill else 'burst'
        binary=f'build/{top}/Vds_soc_burst'
    firmware='build/prefill.elf' if args.prefill else 'build/release.elf'
    build=['make','PYTHON='+sys.executable,firmware]
    run(build+([] if args.action=='image' else [binary]))
    def pack(directory):
        run([sys.executable,HERE/'image.py','--raw',raw,'--out',directory,
             '--prompt',args.prompt,'--new',args.new]+(['--prefill'] if args.prefill else []))
    if args.action=='image':
        pack(destination)
        print('AXI load manifest:',destination/'axi.json')
        return
    tok=Tokenizer.from_file(str(raw/'tokenizer.json'))
    with tempfile.TemporaryDirectory() as tmp:
        pack(tmp)
        result=generate_rtl(ROOT/binary,tmp,args.new,tok.get_vocab_size(),axi=is_axi)
        print(tok.decode(result,skip_special_tokens=False))

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action',choices=['doctor','audit','fetch','verify','convert','gpu','rtl','axi','burst','image'])
    parser.add_argument('--root',type=Path,default=ROOT/'build/data')
    parser.add_argument('--mp',type=int,choices=[1,2,4,8],default=8)
    parser.add_argument('--prompt',default='')
    parser.add_argument('--new',type=int,default=64)
    parser.add_argument('--mode',choices=['chat','thinking'],default='chat')
    parser.add_argument('--temperature',type=float,default=0)
    parser.add_argument('--prepare',action='store_true',help='fetch missing raw weights, convert for GPU if needed')
    parser.add_argument('--plan',action='store_true',help='only print GPU command')
    parser.add_argument('--prefill',action='store_true',help='four-position firmware for Prefill=1 burst hardware')
    parser.add_argument('--stack',action='store_true',help='experimental private stack on the prefill burst top')
    a=parser.parse_args()
    if a.stack and (a.action!='burst' or not a.prefill):parser.error('--stack requires burst --prefill')
    if a.prefill and a.action not in ('burst','image'):parser.error('--prefill requires burst or image')
    root=a.root.expanduser().resolve();raw=root/'raw';tp=root/f'tp{a.mp}'
    if a.plan and a.action!='gpu':parser.error('--plan is GPU only')
    if a.new<=0 or a.temperature<0:parser.error('invalid generation settings')
    if a.action=='doctor':
        print(REPO,REV)
        print('raw bytes',TOTAL,'remaining',rest(raw),'free',space(root))
        print('raw + converted estimate',2*TOTAL,'bytes, plus cache/headroom')
        try:
            import torch
            print('Torch',torch.__version__,'CUDA devices',torch.cuda.device_count())
            for i in range(torch.cuda.device_count()):print(torch.cuda.get_device_properties(i))
        except ImportError:print('PyTorch not installed in this environment')
        print('GPU preflight', 'BLOCKED: raw checkpoint storage' if rest(raw)>space(root)
              else 'check CUDA, dependencies, RAM and conversion space separately')
    elif a.action=='fetch':fetch(raw)
    elif a.action=='verify':check_raw(raw)
    elif a.action=='convert':check_raw(raw);convert(raw,tp,a.mp)
    elif a.action=='audit':
        sample=root/'metadata'
        fetch(sample,True);headers(root/'headers')
        run(['make','PYTHON='+sys.executable,'build/release.elf'])
        run([sys.executable,HERE/'image.py','--raw',sample,'--headers',root/'headers',
             '--out',root/'audit','--prompt',a.prompt or '你好，请介绍自己。','--new',a.new])
    elif a.action=='gpu':gpu(a,raw,tp)
    else:
        if not a.prompt or a.mode!='chat' or a.temperature:parser.error('RTL requires --prompt, chat and greedy')
        rtl(a,raw)
if __name__=='__main__':
    try:main()
    except (RuntimeError,ValueError,subprocess.CalledProcessError,OSError,ImportError) as error:sys.exit(str(error))
