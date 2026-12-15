# Standalone mixture of experts

[ds_chip](rtl/ds_chip.sv) accepts a hidden vector, selects six routed experts and executes those experts plus one shared expert. The standalone regression covers compact and wide datapaths. See the [SoC hardware contract](full/hardware.md) for the integrated schedule, memory widths and cold-start sequence.

## Shared Linux worker

Use the [simhost work order](https://github.com/Arcadia-1/deepseek-rtl/issues/22) and [tool requirements](full/flow/README.md). Start from a clean checkout and record the revision. Run the following from the repository root.

```sh
make -C full env
make PYTHON="$PWD/full/build/venv/bin/python" all
make PYTHON="$PWD/full/build/venv/bin/python" checkpoint
```

The [checkpoint reader](tests/checkpoint.py) fetches selected ranges from the pinned layer-0 shard. The [fixture manifest](tests/fixtures/checkpoint-sha256.json) pins their hashes. The [numerical reference](tests/vectors.py) builds the bit model and continuous model. The two standalone datapaths must agree on every Q24 and BF16 row. [Metrics](tests/metrics.py) checks the bit model before the AXI tests consume the new result and its digest.

Results belong under the ignored build directory. Retain logs with the tested SHA in the work order. [Archived results](https://github.com/Arcadia-1/deepseek-rtl/tree/8bd8193f26f3e21f31e2cdb7b509890cf6ed1662/reports) document older RTL. A single layer and input cannot establish end-to-end throughput or generation quality.
