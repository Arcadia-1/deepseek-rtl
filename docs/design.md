# Mixture of experts datapath

The [model](model-research.md) supplies one BF16 hidden vector per MoE command. The controller selects the layer and provides the gate bias and matrix addresses. The engine returns the sum of six routed experts and one shared expert. One command is active at a time. The [integration contract](../full/hardware.md) defines the burst schedule and the [standalone interface](interface.md) describes the compact protocol.

## Routing and activation

[ds_chip](../rtl/ds_chip.sv) converts finite inputs and gate weights of magnitude below 32 to signed Q6.24. Its 74-bit accumulator retains 48 fractional bits. Inputs below the fixed-point resolution can round to zero. The compact gate consumes one pair per cycle and the wide gate consumes four. A 4,096-segment lookup interpolates sqrt(softplus(logit)) over [−24,40). Scores below range become zero. An upper-range fault permits the firmware to retry through its alternate gate path.

[ds_moe](../rtl/ds_moe.sv) ranks 384 scores corrected with Q16.16 biases, breaking ties in favor of the lower ID. The comparison uses 34 bits. It keeps the six original scores for normalization and sums them in 35 bits. A zero sum is an error. The 16-step divider computes Q1.15 coefficients from 1.5 times each original score divided by that sum. The shared expert has ID 384 and coefficient one.

[ds_swiglu](../rtl/ds_swiglu.sv) limits the gate to at most 10 and the up projection to ±10. It approximates SiLU as ReLU(x) − abs(x)/(1+exp(abs(x))) with a 1,024-segment table at spacing 1/64. The correction becomes zero for absolute values of at least 16. Both interpolation tables use Q20 nodes. The result multiplies the up projection and routing coefficient before conversion back to Q24. [ds_quant](../rtl/ds_quant.sv) rounds to BF16 precision, derives a UE8M0 scale for each group of 32 and emits four packed 64-bit words. Two alternating banks separate collection and drain.

## Reduction and memory

[ds_dot8](../rtl/ds_dot8.sv) decodes E4M3FN activations and E2M1 or E4M3FN weights into multiples of 2⁻⁹. Four beats form one group. The wide [dot product](../rtl/ds_dot32.sv) processes a full 32-element group. For scale bytes a and b and integer product sum S, the Q24 contribution is round(S × 2^(a+b−248)), with right-shift ties rounded away from zero. Eight products fit a signed 40-bit beat sum and 32 fit 42 bits. The limit a+b ≤ 259 bounds a 5,120-term row and seven 2,304-term expert outputs below 2⁶¹ in Q24, including rounding margin. Contributions below resolution may vanish.

[ds_bf_round](../rtl/ds_bf_round.sv) rounds each projection to eight significant bits with ties to even. The W2 results for individual experts round before fixed-point addition. The first expert initializes the output array and each later expert reads and updates it. All seven results are accumulated before final BF16 output. The wide configuration uses masked vector banks, synchronous coefficient ROMs and a 5,120 × 64 accumulator. See the [instance inventory](../full/flow/memories.csv) for depths, masks and ports.

## Measurement boundary

The gate needs 1,966,080 MACs and the seven experts need 247,726,080 MACs per full-width command. Measure compute clocks, useful weight bytes, accepted beats and wall time separately. A standalone run with continuously available data excludes external stalls, DMA, firmware and attention. Use the [throughput model](throughput.md) for the wider system and the [worker report](https://github.com/Arcadia-1/deepseek-rtl/issues/22#issuecomment-7715245115) for dated measurements. Quantization, nonlinear approximations and reduction order can change expert selection. A single checkpoint replay cannot establish full-model quality.
