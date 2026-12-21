#!/bin/bash
# Build vllm-xpu-kernels (the SYCL kernel library vLLM's XPU backend imports)
# against the target torch+xpu.
#
# Upstream only publishes it for one torch at a time (0.1.18 -> torch 2.15),
# and its extensions link libtorch, so a vLLM XPU wheel built for another torch
# needs this rebuilt. The version is the one the matching vLLM release pins in
# requirements/xpu.txt (vllm-matrix.toml [vllm_xpu_kernels]); the wheel gets a
# +ptXYxpu local tag, which still satisfies vLLM's `vllm_xpu_kernels==X.Y.Z`.
set -euo pipefail
SCRIPT_DIR="$(dirname "${BASH_SOURCE[0]}")"
GPU_BACKEND=xpu
source "${SCRIPT_DIR}/common.sh"

VLLM_XPU_KERNELS_VERSION="$(python3 "${SCRIPT_DIR}/resolve-vllm-version.py" \
    --table vllm_xpu_kernels --torch "$PYTORCH_VERSION")"
LOCAL_VERSION="${VLLM_XPU_KERNELS_VERSION}+${PT_VER}xpu"
echo "==> Building vllm-xpu-kernels ${LOCAL_VERSION}"

check_oneapi_matches_torch

export MAX_JOBS="${MAX_JOBS:-2}"
export VLLM_TARGET_DEVICE=xpu
# setup.py forwards this to SETUPTOOLS_SCM_PRETEND_VERSION.
export VLLM_VERSION_OVERRIDE="${LOCAL_VERSION}"
# AOT targets: upstream defaults (pvc + BMG for Xe2, CRI for Xe3p) unless set.
# VLLM_XPU_AOT_DEVICES="" builds SPIR-V only (JIT at first run, much faster).
if [ -n "${VLLM_XPU_AOT_DEVICES+x}" ]; then
    echo "==> VLLM_XPU_AOT_DEVICES=${VLLM_XPU_AOT_DEVICES}"
fi

# --no-build-isolation: pyproject [build-system] pins the torch the release
# was built for; build against the torch already installed instead.
pip install \
    "cmake>=3.26" \
    ninja \
    "packaging>=24.2" \
    "setuptools>=77.0.3,<80.0.0" \
    "setuptools-scm>=8" \
    wheel regex jinja2 psutil build

git clone --branch "v${VLLM_XPU_KERNELS_VERSION}" --depth 1 \
    https://github.com/vllm-project/vllm-xpu-kernels.git
(
    cd vllm-xpu-kernels
    # CMake FetchContent clones intel/sycl-tla in full, then checks out the
    # pinned CUTLASS_REVISION. Commits from rewritten branches are no longer
    # reachable from any ref (0.1.18's 7b56b936: "reference is not a tree"),
    # but GitHub still serves them by SHA. Fetch that commit directly and pass
    # it in through the kernels' VLLM_CUTLASS_SRC_DIR hook.
    rev="$(grep -A1 'set(CUTLASS_REVISION' CMakeLists.txt | grep -oE '[0-9a-f]{40}' | head -1 || true)"
    if [ -n "$rev" ] && [ -z "${VLLM_CUTLASS_SRC_DIR:-}" ]; then
        echo "==> Fetching intel/sycl-tla ${rev}"
        git init -q .deps-sycl-tla
        git -C .deps-sycl-tla fetch -q --depth 1 https://github.com/intel/sycl-tla.git "$rev"
        git -C .deps-sycl-tla checkout -q FETCH_HEAD
        export VLLM_CUTLASS_SRC_DIR="$PWD/.deps-sycl-tla"
    fi
    pip wheel . -v --no-cache-dir --no-deps --no-build-isolation -w "$WHEELS_DIR/"
)
rm -rf vllm-xpu-kernels

for whl in "$WHEELS_DIR"/vllm_xpu_kernels-*.whl; do
    [ -f "$whl" ] || continue
    echo "==> $(basename "$whl")"
    python3 -m zipfile -l "$whl" | awk '/\.so/ {print "    " $1}'
done
