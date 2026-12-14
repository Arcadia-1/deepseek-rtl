import re
from pathlib import Path
import numpy as np
from reference import expected

work=Path('build/small')
ref=expected(work)
actual=np.fromfile(work/'logits.f32','<f4').reshape(-1,64)
tokens=[int(line.split()[1]) for line in Path('build/tokens.log').read_text().splitlines()]
log=Path('build/small.log').read_text()
assert ref.shape==actual.shape==(2,64)
assert np.isfinite(actual).all()
err=np.linalg.norm(actual-ref,axis=1)/np.linalg.norm(ref,axis=1)
math=expected(work,hardware=False)
# Keep the independently evaluated math baseline in the same F32 format
# as the passive RAM trace. All prefixes must agree before comparing rows.
math.astype('<f4').tofile(work/'math.f32')
print('Mathematical MoE, greedy',math.argmax(1).tolist(),'relative L2',np.linalg.norm(actual-math,axis=1)/np.linalg.norm(math,axis=1))
print('Hardware MoE spec, greedy',ref.argmax(1).tolist(),'RTL',tokens,'relative L2',err)
assert (err<1e-6).all(),err
np.testing.assert_allclose(actual,ref,rtol=1e-6,atol=1e-7)
assert tokens==math.argmax(1).tolist()
assert tokens==ref.argmax(1).tolist()==actual.argmax(1).tolist()
assert 'layers=120 tokens=2 halt=1 status=0 trap=0' in log,log[-500:]
assert re.findall(r'pos=(\d+) layer=39 ',log)==['0','1','2']
print('PASS 40 layers x 3 positions, stalled buses, random reduced weights, 128 logits')
