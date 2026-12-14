"""Compare raw little-endian FP32 logits evaluated on identical prefixes.

Reference and RTL must use the same token order and vocabulary. For different
greedy continuations, stop at the first differing prediction or replay each
prefix separately. Supply ground-truth labels only for teacher-forced inputs.
"""
import argparse
import json
import math
import numpy as np
from pathlib import Path


def compare(reference, actual, labels=None):
    ref = np.asarray(reference, dtype=np.float64)
    rtl = np.asarray(actual, dtype=np.float64)
    if ref.shape != rtl.shape or ref.ndim != 2 or not ref.size:
        raise ValueError('expected equal, nonempty (positions, vocabulary) arrays')
    if not np.isfinite(ref).all() or not np.isfinite(rtl).all():
        raise ValueError('non-finite logits')

    def log_softmax(values):
        centered = values - values.max(axis=1, keepdims=True)
        return centered - np.log(np.exp(centered).sum(axis=1, keepdims=True))

    p, q = log_softmax(ref), log_softmax(rtl)
    kl = (np.exp(p)*(p-q)).sum(axis=1)
    scale = np.linalg.norm(ref, axis=1)
    if (scale == 0).any():
        raise ValueError('relative error undefined for a zero reference row')
    error = np.linalg.norm(rtl-ref, axis=1)/scale
    a, b = ref.argmax(axis=1), rtl.argmax(axis=1)
    different = np.flatnonzero(a != b)
    result = dict(positions=len(a), vocabulary=ref.shape[1], relative_l2=error.tolist(),
                  kl_ref_to_rtl_nats=kl.tolist(), top1_agreement=float(np.mean(a == b)),
                  first_top1_mismatch=int(different[0]) if len(different) else None)
    if labels is not None:
        y = np.asarray(labels)
        if (y.shape != a.shape or y.dtype.kind not in 'ui' or
                (y < 0).any() or (y >= ref.shape[1]).any()):
            raise ValueError('need one valid next-token ID per position')
        for name, log_probs in [('reference', p), ('rtl', q)]:
            nll = -float(log_probs[np.arange(len(y)), y].mean())
            result[name+'_mean_nll'] = nll
            result[name+'_ppl'] = math.exp(nll)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('reference', type=Path)
    parser.add_argument('actual', type=Path)
    parser.add_argument('--vocab', type=int, default=129280)
    parser.add_argument('--labels', type=Path, help='JSON array of teacher-forced targets')
    args = parser.parse_args()

    def read(path):
        if args.vocab <= 0 or path.stat().st_size % (4*args.vocab):
            raise ValueError(f'{path}: incomplete row or invalid vocabulary')
        return np.fromfile(path, '<f4').reshape(-1, args.vocab)

    labels = json.loads(args.labels.read_text()) if args.labels else None
    print(json.dumps(compare(read(args.reference), read(args.actual), labels),
                     indent=2, allow_nan=False))


if __name__ == '__main__':
    main()
