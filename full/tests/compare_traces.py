"""Compare private GPU and AXI traces up to the first divergent prediction."""
import argparse
import json
from pathlib import Path
import sys

import numpy as np
from quality import compare

sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'deploy'))
from traces import read


def differences(ref, actual):
    different = ref.view('<u4')!=actual.view('<u4')
    if different.any():
        return [int(i) for i in np.unravel_index(different.argmax(),different.shape)]
    return None


def reports(reference, actual, exact):
    if reference.commit!=actual.commit:
        raise ValueError('paired traces must use one source revision')
    if exact:
        if (reference.source,actual.source)!=('rtl-serial','rtl-tiled'):
            raise ValueError('exact comparison needs serial and tiled RTL, in that order')
    elif reference.source!='gpu' or actual.source not in ('rtl-serial','rtl-tiled'):
        raise ValueError('use the official GPU trace as reference or specify --exact')
    if (reference.budget!=actual.budget or reference.width!=actual.width or
            not np.array_equal(reference.ids,actual.ids)):
        raise ValueError('prompt IDs, generation budget or model dimensions differ')

    for i,(a,b) in enumerate(zip(reference.tokens,actual.tokens)):
        # Only earlier predictions enter this row's prefix. Include the
        # mismatch itself and never compare a later, differently conditioned row.
        r = reference.states[i].astype(np.float64)
        d = actual.states[i].astype(np.float64)-r
        norms = np.linalg.norm(r,axis=(1,2))
        if (norms==0).any():
            raise ValueError('empty reference residual layer')
        stats = compare(reference.logits[i:i+1],actual.logits[i:i+1])
        state = differences(reference.states[i],actual.states[i])
        logit = differences(reference.logits[i],actual.logits[i])
        yield dict(reference_commit=reference.commit, actual_commit=actual.commit,
                   prediction=i, input_position=len(reference.ids)+i-1,
                   reference_token=a, actual_token=b, top1_match=a==b,
                   logit_relative_l2=stats['relative_l2'][0],
                   kl_ref_to_rtl_nats=stats['kl_ref_to_rtl_nats'][0],
                   first_logit_mismatch=None if logit is None else logit[0],
                   first_residual_mismatch=state,
                   layer_relative_l2=(np.linalg.norm(d,axis=(1,2))/norms).tolist())
        if a!=b:
            return
    if len(reference.tokens)!=len(actual.tokens):
        raise ValueError('unequal trace lengths without a divergent prediction')
    if exact and reference.prefix_digest!=actual.prefix_digest:
        raise ValueError('serial and tiled compressed KV records differ')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('reference',type=Path)
    parser.add_argument('actual',type=Path)
    parser.add_argument('--exact',action='store_true',help='require bitwise serial/tiled equality')
    args = parser.parse_args()
    failed = False
    for row in reports(read(args.reference),read(args.actual),args.exact):
        print(json.dumps(row,allow_nan=False),flush=True)
        if not row['top1_match'] or (args.exact and any(row[k] is not None for k in
                ('first_logit_mismatch','first_residual_mismatch'))):
            failed = True
    if failed:
        raise SystemExit('trace comparison failed, inspect the aligned rows')


if __name__=='__main__':
    main()
