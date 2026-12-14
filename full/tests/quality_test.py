"""Analytical metrics, shape errors and nonfinite input rejection."""
import numpy as np
from quality import compare

ref = np.array([[0., np.log(3)], [np.log(3), 0.]])
same = compare(ref, ref, [1, 0])
np.testing.assert_allclose(same['kl_ref_to_rtl_nats'], 0)
np.testing.assert_allclose(same['rtl_ppl'], 4/3)
assert same['top1_agreement'] == 1 and same['first_top1_mismatch'] is None
swap = compare(ref, ref[::-1], [1, 0])
np.testing.assert_allclose(swap['kl_ref_to_rtl_nats'], np.log(3)/2)
np.testing.assert_allclose(swap['rtl_ppl'], 4)
assert swap['first_top1_mismatch'] == 0 and swap['top1_agreement'] == 0
for actual, y in ((ref[:1], None), (ref*np.nan, None), (ref, [2, 0]), (ref, [0])):
    with np.testing.assert_raises(ValueError):
        compare(ref, actual, y)
print('PASS quality: known KL, PPL, Top-1, bad shape, labels and NaNs')
