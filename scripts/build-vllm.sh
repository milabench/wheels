#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(dirname "${BASH_SOURCE[0]}")"
source "${SCRIPT_DIR}/common.sh"

# For CUDA and XPU the vLLM version is driven by the torch version: a newer vLLM
# cannot compile against an older torch (stable-ABI mismatch), so resolve the
# highest compatible vLLM from vllm-matrix.toml. ROCm keeps its backend-specific
# pin from the environment/.env.
if [ "$GPU_BACKEND" = "cuda" ] || [ "$GPU_BACKEND" = "xpu" ]; then
    VLLM_VERSION="$(python3 "${SCRIPT_DIR}/resolve-vllm-version.py" \
        --torch "$PYTORCH_VERSION" --fallback "${VLLM_VERSION:-}")"
    export VLLM_VERSION
fi

echo "==> Building vLLM ${VLLM_VERSION} (${ACCEL_SHORT})"

export MAX_JOBS="${MAX_JOBS:-2}"
# Force an explicit local version so CUDA/ROCm is not left implicit in the
# wheel tag (vLLM only appends +cuXXX when CUDA != VLLM_MAIN_CUDA_VERSION).
export VLLM_VERSION_OVERRIDE="${VLLM_VERSION}+${ACCEL_SHORT}"

# Build-system packages only. Do NOT install vLLM's requirements/*.txt here:
# those pull runtime deps (and often a CUDA torch from PyPI) which breaks
# ROCm detection (setup.py requires torch.version.hip for the HIP path).
pip install \
    "cmake>=3.26.1" \
    ninja \
    "packaging>=24.2" \
    "setuptools>=77.0.3,<81.0.0" \
    "setuptools-scm>=8" \
    "setuptools-rust>=1.9.0" \
    wheel \
    "jinja2>=3.1.6" \
    regex \
    build

# Re-assert the backend torch CI already installed (guards against any
# transitive upgrade to a wrong build).
reinstall_torch() {
    echo "==> Ensuring torch==${PYTORCH_VERSION} for ${ACCEL_SHORT}"
    pip install --no-cache-dir --force-reinstall --no-deps \
        "torch==${PYTORCH_VERSION}" \
        --index-url "https://download.pytorch.org/whl/${ACCEL_SHORT}"
    python3 - <<'PY'
import torch, sys
print(f"  torch {torch.__version__} cuda={torch.version.cuda} hip={torch.version.hip}")
backend = __import__("os").environ.get("GPU_BACKEND", "cuda")
if backend == "rocm" and torch.version.hip is None:
    sys.exit("ERROR: expected ROCm torch (torch.version.hip), got a non-HIP build")
if backend == "cuda" and torch.version.cuda is None:
    sys.exit("ERROR: expected CUDA torch (torch.version.cuda), got a non-CUDA build")
PY
}

# vLLM 0.32+ CUDA builds require GCC >= 13 (DeepGEMM/DeepSelect use C++20
# <format> in host code; vllm-project/vllm#58158). Ubuntu 22.04 ships GCC 11,
# so install gcc-13 from the ubuntu-toolchain-r PPA and use it for both the
# host C++ compiler and nvcc's host compiler (CUDA 13.x supports GCC 13).
ensure_gcc13() {
    local major
    major="$(${CXX:-g++} -dumpversion 2>/dev/null | cut -d. -f1 || echo 0)"
    if [ "${major:-0}" -ge 13 ]; then
        return
    fi
    if ! command -v g++-13 >/dev/null 2>&1; then
        echo "==> Installing gcc-13 (found GCC ${major})"
        local SUDO=""
        [ "$(id -u)" -eq 0 ] || SUDO="sudo"
        $SUDO apt-get update
        $SUDO apt-get install -y --no-install-recommends software-properties-common gpg-agent
        $SUDO add-apt-repository -y ppa:ubuntu-toolchain-r/test
        $SUDO apt-get update
        $SUDO apt-get install -y --no-install-recommends gcc-13 g++-13
    fi
    export CC=gcc-13 CXX=g++-13 CUDAHOSTCXX=g++-13
    echo "==> Using $(g++-13 --version | head -1)"
}

# System headers vLLM's own builder image installs (docker/Dockerfile:
# elfutils-devel, rdma-core-devel). DeepGEMM's deep_jit includes
# <elfutils/libdwfl.h> (vLLM 0.32+).
install_cuda_build_deps() {
    local pkgs=(libdw-dev libibverbs-dev librdmacm-dev) missing=() p
    for p in "${pkgs[@]}"; do
        dpkg -s "$p" >/dev/null 2>&1 || missing+=("$p")
    done
    [ "${#missing[@]}" -eq 0 ] && return
    echo "==> Installing vLLM CUDA build deps: ${missing[*]}"
    local SUDO=""
    [ "$(id -u)" -eq 0 ] || SUDO="sudo"
    $SUDO apt-get update
    $SUDO apt-get install -y --no-install-recommends "${missing[@]}"
}

# vLLM pins torch/torchvision/torchaudio exactly in requirements/<backend>.txt.
# When building against a different torch (e.g. 0.32.0, which pins 2.13, against
# 2.15), strip those pins with vLLM's own tool so the wheel does not declare
# Requires-Dist: torch==<other version>. milabench's [compat.*] tables pick the
# matching torchvision/torchaudio. Run from the vLLM checkout.
# XPU also pins vLLM's own triton build (triton==X+xpu), which would install a
# second `triton` package next to the triton-xpu the target torch requires
# (torch 2.16+xpu: triton-xpu~=3.9.1), so that pin goes too.
# vllm_xpu_kernels==X.Y.Z is kept: build-vllm-xpu-kernels.sh produces
# X.Y.Z+ptXYxpu for the target torch, which satisfies it.
strip_torch_pin_if_mismatched() {
    local req="requirements/${1:-cuda}.txt" pinned tool
    pinned="$(grep -oE '^torch==[0-9.]+' "$req" 2>/dev/null | head -1 | cut -d= -f3)"
    if [ -z "$pinned" ] || [ "$pinned" = "$PYTORCH_VERSION" ]; then
        return
    fi
    if [ "$GPU_BACKEND" = "xpu" ] && grep -qE '^triton==' "$req"; then
        echo "==> removed from ${req}: $(grep -E '^triton==' "$req")"
        sed -i '/^triton==/d' "$req"
    fi
    for tool in tools/use_existing_torch.py use_existing_torch.py; do
        if [ -f "$tool" ]; then
            echo "==> vLLM pins torch==${pinned} (${req}), building against ${PYTORCH_VERSION}: stripping torch pins"
            python3 "$tool" --prefix
            return
        fi
    done
    echo "ERROR: vLLM pins torch==${pinned} but use_existing_torch.py was not found" >&2
    exit 1
}

# Highest GLIBCXX symbol version the built .so files need: anything above
# 3.4.30 (GCC 12) needs a newer libstdc++ than stock Ubuntu 22.04 at runtime.
report_glibcxx() {
    local whl
    for whl in "$WHEELS_DIR"/vllm-*.whl; do
        [ -f "$whl" ] || continue
        local tmp
        tmp="$(mktemp -d)"
        python3 -m zipfile -e "$whl" "$tmp" >/dev/null
        echo "==> $(basename "$whl") max GLIBCXX: $(find "$tmp" -name '*.so' -exec objdump -T {} + 2>/dev/null \
            | grep -o 'GLIBCXX_[0-9.]*' | sort -uV | tail -1)"
        echo "==> $(basename "$whl") NEEDED system libs: $(find "$tmp" -name '*.so' -exec objdump -p {} + 2>/dev/null \
            | awk '/NEEDED/ {print $2}' | grep -vE '^(lib(c|m|dl|rt|pthread|gcc_s|stdc\+\+)\.so|ld-linux|libtorch|libc10|libcuda|libcudart|libnv|libcublas|lib_)' | sort -u | tr '\n' ' ')"
        rm -rf "$tmp"
    done
}

git clone --branch "v${VLLM_VERSION}" --depth 1 \
    https://github.com/vllm-project/vllm.git
(
    cd vllm

    if [ "$GPU_BACKEND" = "xpu" ]; then
        export VLLM_TARGET_DEVICE=xpu
        # triton-xpu is the Intel GPU backend for Triton; it replaces NVIDIA triton on XPU.
        # Install before building so vLLM's setup.py can detect it.
        pip uninstall -y triton 2>/dev/null || true
        pip install --no-cache-dir triton-xpu \
            --extra-index-url https://download.pytorch.org/whl/xpu

        # Optional: AOT-compile SYCL kernels for the target device list.
        if [ -n "${XPU_AOT_DEVLIST:-}" ]; then
            export USE_AOT_DEVLIST="${XPU_AOT_DEVLIST}"
        fi
        strip_torch_pin_if_mismatched xpu
    elif [ "$GPU_BACKEND" = "rocm" ]; then
        export VLLM_TARGET_DEVICE=rocm
        # Do not set FORCE_CUDA on ROCm — it is a CUDA-extension escape hatch.

        # Prefer amd_* wheel names produced by current ROCm package builds;
        # keep unprefixed names as fallbacks for older releases.
        install_rocm_dep() {
            local label=$1
            shift
            local whl="" pattern
            for pattern in "$@"; do
                whl=$(find "$WHEELS_DIR" -name "$pattern" 2>/dev/null | head -1 || true)
                if [ -n "$whl" ]; then
                    break
                fi
            done
            if [ -n "$whl" ]; then
                echo "==> Installing dependency (${label}): $whl"
                # --no-deps so flash_attn/etc. cannot pull a CUDA torch.
                pip install --no-deps "$whl"
            else
                echo "==> WARNING: no ${label} wheel in ${WHEELS_DIR}"
            fi
        }

        install_rocm_dep flash_attn "flash_attn-*.whl"
        install_rocm_dep aiter "amd_aiter-*.whl" "aiter-*.whl"
        install_rocm_dep mori "amd_mori-*.whl" "mori-*.whl"
        install_rocm_dep amdsmi "amdsmi-*.whl"
    else
        export VLLM_TARGET_DEVICE=cuda
        export FORCE_CUDA=1
        ensure_gcc13
        install_cuda_build_deps
        strip_torch_pin_if_mismatched
    fi

    reinstall_torch

    # vLLM 0.26+ ships a Rust frontend; prebuild before pip wheel (upstream Docker flow).
    if [ -f build_rust.sh ]; then
        if [ "$(id -u)" -eq 0 ]; then
            SUDO=""
        else
            SUDO="sudo"
        fi
        if ! command -v unzip >/dev/null 2>&1; then
            echo "==> Installing unzip for protoc install"
            $SUDO apt-get update
            $SUDO apt-get install -y --no-install-recommends unzip
        fi
        echo "==> Installing pinned protoc for vLLM Rust build"
        $SUDO bash tools/install_protoc.sh
        echo "==> Prebuilding vLLM Rust frontend"
        bash build_rust.sh
    fi

    pip wheel . -v --no-cache-dir --no-deps --no-build-isolation -w "$WHEELS_DIR/"
)
rm -rf vllm
report_glibcxx || true
