#!/bin/bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

echo "==> Building xformers ${XFORMERS_VERSION} (${ACCEL_SHORT})"

export MAX_JOBS="${MAX_JOBS:-2}"

# Local version tag (0.0.35+cu132): PyPI publishes the same version built for another torch,
# without it the resolver picks the PyPI wheel (no C++/CUDA ops with our torch, no Blackwell).

pip install wheel setuptools cmake ninja packaging

git clone --recurse-submodules --branch "v${XFORMERS_VERSION}" --depth 1 \
    https://github.com/facebookresearch/xformers.git
(
    cd xformers
    force_torch_cxx_std setup.py

    if [ "$GPU_BACKEND" = "cuda" ]; then
        python3 -c "
import re, pathlib

p = pathlib.Path('xformers/ops/fmha/cutlass.py')
t = p.read_text()
t = re.sub(r'_?CUDA_MAXIMUM_COMPUTE_CAPABILITY\s*=\s*\([0-9]+,\s*[0-9]+\)',
           '_CUDA_MAXIMUM_COMPUTE_CAPABILITY = (10, 3)', t)
p.write_text(t)
print('  patched CUDA_MAXIMUM_COMPUTE_CAPABILITY -> (10, 3)')

p = pathlib.Path('xformers/ops/fmha/dispatch.py')
t = p.read_text()
_runtime_check = '''
def _fa3_supported():
    try:
        import torch
        if torch.cuda.is_available() and torch.cuda.get_device_capability()[0] >= 10:
            return False
    except Exception:
        pass
    return True

_USE_FLASH_ATTENTION_3 = _fa3_supported()
'''.strip()
t = re.sub(r'_?USE_FLASH_ATTENTION_3\s*=\s*True', _runtime_check, t)
p.write_text(t)
print('  patched USE_FLASH_ATTENTION_3 -> runtime Blackwell detection')
"

        BUILD_VERSION="${XFORMERS_VERSION}+${ACCEL_SHORT}" FORCE_CUDA=1 \
            pip wheel . -v --no-cache-dir --no-deps --no-build-isolation -w "$WHEELS_DIR/"
    else
        # ROCm: do not set FORCE_CUDA / TORCH_CUDA_ARCH_LIST — setup.py would
        # take the CUDA path and call nvcc. Use the HIP branch instead.
        unset TORCH_CUDA_ARCH_LIST || true
        # xformers expects space-separated arches; our env uses semicolons.
        export HIP_ARCHITECTURES="${PYTORCH_ROCM_ARCH//;/ }"
        echo "  HIP_ARCHITECTURES=${HIP_ARCHITECTURES}"

        BUILD_VERSION="${XFORMERS_VERSION}+${ACCEL_SHORT}" \
            pip wheel . -v --no-cache-dir --no-deps --no-build-isolation -w "$WHEELS_DIR/"
    fi
)
rm -rf xformers
