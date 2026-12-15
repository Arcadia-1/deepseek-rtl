"""Validate one greedy answer before decoding it or accepting a trace."""
import re

EOS = 1


def token_ids(lines, budget, vocab):
    tokens = []
    for line in lines:
        if not line.startswith('TOKEN'):
            continue
        match = re.fullmatch(r'TOKEN ([0-9]+)', line.rstrip('\r\n'))
        if not match:
            raise ValueError('invalid token line')
        token = int(match[1])
        if token >= vocab:
            raise ValueError('output ID outside vocabulary')
        if len(tokens) >= budget or (tokens and tokens[-1] == EOS):
            raise ValueError('token beyond budget or after EOS')
        tokens.append(token)
    if not tokens or (len(tokens) < budget and tokens[-1] != EOS):
        raise ValueError('incomplete generation')
    return tokens


def require_halt(lines, count, *, axi):
    # Check the independent pin counter as well as the simulator exit code.
    prefix = 'AXI cycles=' if axi else 'cycles='
    summaries = [line.strip() for line in lines if line.startswith(prefix)]
    if len(summaries) != 1:
        raise ValueError('expected exactly one simulator completion record')
    field, flag = ('writes', 'halted') if axi else ('layers', 'halt')
    pattern = (rf'{prefix}[0-9]+ reads=[0-9]+ {field}=[0-9]+ '
               rf'tokens={count} {flag}=1 status=0 trap=0')
    if not re.fullmatch(pattern, summaries[0]):
        raise ValueError('token count mismatch or missing clean halt')
