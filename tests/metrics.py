"""Validate the RTL stream capture, then compare it with the mathematical model."""
import json
import hashlib
from pathlib import Path
import numpy as np
from vectors import as_bf, bf_codes

a=np.load('build/reference.npz')
fixed=np.fromfile('build/rtl-output.i64','<i8')
words=np.fromfile('build/rtl-output.bf16','<u2')
y=(words.astype('<u4')<<16).view('<f4').astype(np.float64)
m=a['math']
np.testing.assert_array_equal(fixed,a['exact'])
np.testing.assert_array_equal(words,bf_codes(as_bf(fixed/2**24)))
ids=np.argsort(-(a['s']+a['b']),kind='stable')[:6]
np.testing.assert_array_equal(ids,a['ids'][:6])

def stats(x):
    d=x-m
    return dict(cosine=float(x@m/(np.linalg.norm(x)*np.linalg.norm(m))),
                rel_l2=float(np.linalg.norm(d)/np.linalg.norm(m)),
                rmse=float(np.sqrt(np.mean(d*d))),max_abs=float(np.max(np.abs(d))),
                equal=int(np.count_nonzero(d==0)))

def digest(x):
    return hashlib.sha256(x.tobytes()).hexdigest()

report=dict(model='deepseek-ai/DeepSeek-V4.1-Flash-1214',revision=str(a['revision']),
            layer=0,input='BF16, numpy.random.default_rng(1214).standard_normal(5120)',
            ids=a['ids'].tolist(),coefficients_q15=a['alpha'].tolist(),
            max_score_abs_error=float(np.max(abs(a['s']-a['chip_s']))),
            rows=int(len(y)),mismatches_to_bit_model=int(np.count_nonzero(fixed!=a['exact'])),
            q24_vs_math=stats(fixed/2**24),bf16_vs_math=stats(y),
            bf16_sha256=digest(words),reference_sha256=digest(bf_codes(m)))
print(json.dumps(report,indent=2))
assert len(y)==5120 and np.all(np.isfinite(y))
assert report['bf16_vs_math']['rel_l2']<0.02, "sample regression guard (not a model accuracy claim)"
Path('build/metrics.json').write_text(json.dumps(report,indent=2)+'\n')
np.savetxt('build/comparison.csv',np.column_stack((np.arange(len(y)),fixed,y,m,y-m)),
           delimiter=',',fmt=['%d','%d','%.12g','%.12g','%.12g'],comments='',
           header='row,rtl_q24_integer,rtl_bf16,reference_bf16,difference')
