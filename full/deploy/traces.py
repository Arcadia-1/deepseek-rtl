"""Private, completion-checked traces for one greedy text sequence."""
import json
import re
from pathlib import Path
import subprocess
import struct

import numpy as np
from run import REV, sha

LAYERS = 40
STREAMS = 4
EOS = 1


def prompt(path):
    raw = path.read_bytes()
    if len(raw)<16 or len(raw)%4:
        raise ValueError('truncated prompt')
    n,new,width = struct.unpack_from('<III',raw)
    if width not in (32,5120) or not n or not new or len(raw)!=12+4*n or n+new>1048576:
        raise ValueError('invalid prompt size, budget or hidden width')
    vocab = 129280 if width==5120 else 64
    ids = np.frombuffer(raw, '<u4', offset=12)
    if (ids>=vocab).any():
        raise ValueError('prompt ID outside vocabulary')
    return ids,new,width,vocab


def payloads(source):
    if source not in ('rtl-serial','rtl-tiled','gpu'):
        raise ValueError('invalid trace source')
    return ['prompt.bin','tokens.log','logits.f32','residuals.f32'] + (
        [] if source=='gpu' else ['axi.log'])


class Trace:
    def __init__(self, directory, source):
        self.source = source
        self.ids,self.budget,self.width,self.vocab = prompt(directory/'prompt.bin')
        rows = (directory/'tokens.log').read_text().splitlines()
        self.tokens = []
        for line in rows:
            if line.startswith('TOKEN'):
                match = re.fullmatch(r'TOKEN (\d+)',line)
                if not match:
                    raise ValueError('invalid token line')
                self.tokens.append(int(match[1]))
        n = len(self.tokens)
        if (not n or n>self.budget or EOS in self.tokens[:-1] or
                (n<self.budget and self.tokens[-1]!=EOS)):
            raise ValueError('incomplete generation or misplaced EOS')
        if source!='gpu':
            with (directory/'axi.log').open() as log:
                summary, = [line.strip() for line in log if line.startswith('AXI cycles=')]
            if not summary.endswith(f' tokens={n} halted=1 status=0 trap=0'):
                raise ValueError('missing clean AXI completion')

        def array(name, shape):
            path = directory/name
            if path.stat().st_size!=4*int(np.prod(shape)):
                raise ValueError(f'wrong trace size for {path}')
            return np.memmap(path,dtype='<f4',mode='r',shape=shape)

        self.logits = array('logits.f32',(n,self.vocab))
        self.states = array('residuals.f32',(n,LAYERS,STREAMS,self.width))
        for i,token in enumerate(self.tokens):
            if not np.isfinite(self.logits[i]).all() or not np.isfinite(self.states[i]).all():
                raise ValueError(f'nonfinite trace at prediction {i}')
            if token!=int(self.logits[i].argmax()):
                raise ValueError(f'token and greedy logit differ at prediction {i}')
            if source!='gpu' and (self.states[i].view('<u4') & 65535).any():
                raise ValueError(f'non-BF16 residual at prediction {i}')


def finish(directory, source):
    trace = Trace(directory,source)
    commit = subprocess.check_output(['git','rev-parse','HEAD'],cwd=Path(__file__).parent,text=True).strip()
    metadata = dict(source=source, commit=commit, target_revision=REV if trace.width==5120 else 'fixture',
                    files={name:sha(directory/name) for name in payloads(source)})
    with (directory/'trace.json').open('x') as out:
        json.dump(metadata,out,indent=2)
        out.write('\n')
    trace.commit = commit
    return trace


def read(directory):
    metadata = json.loads((directory/'trace.json').read_text())
    source = metadata['source']
    if metadata['files']!={name:sha(directory/name) for name in payloads(source)}:
        raise ValueError(f'trace files changed in {directory}')
    trace = Trace(directory,source)
    trace.commit = metadata['commit']
    if not re.fullmatch(r'[0-9a-f]{40}',trace.commit):
        raise ValueError('invalid source revision')
    if metadata['target_revision']!=(REV if trace.width==5120 else 'fixture'):
        raise ValueError('unexpected trace revision')
    return trace
