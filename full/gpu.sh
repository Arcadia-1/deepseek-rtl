#!/usr/bin/env bash
# Run on the CUDA server from any directory. Model files are only fetched with --prepare.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
python=${PYTHON:-python3}
for arg in "$@"; do
  if [[ "$arg" == --plan || "$arg" == --help ]]; then
    exec "$python" "$here/deploy/run.py" gpu "$@"
  fi
done
envdir="${V41_GPU_ENV:-$here/build/gpu}"
if [[ ! -x "$envdir/bin/python" ]]; then
  "$python" -c 'import torch,sys; sys.exit(0 if torch.cuda.is_available() else "CUDA PyTorch required. Run on the target GPU server.")'
  "$python" -m venv --system-site-packages "$envdir"
fi
python="$envdir/bin/python"
req="$here/vendor/deepseek/inference/requirements.txt"
if ! cmp -s "$req" "$envdir/installed-v41.txt"; then
  "$python" -m pip install -r "$req"
  cp "$req" "$envdir/installed-v41.txt"
fi
"$python" -c 'import torch, tilelang, tokenizers, transformers, safetensors; assert torch.cuda.is_available() and hasattr(torch,"float4_e2m1fn_x2")'
exec "$python" "$here/deploy/run.py" gpu "$@"
