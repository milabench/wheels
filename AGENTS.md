# Wheels Build System

Builds GPU extension wheels for milabench. Each wheel is built from source against a specific PyTorch + CUDA, ROCm, or XPU (Intel oneAPI) version.

## File Layout

- `.env` — Single source of truth for package/infrastructure versions (except torchao CI matrix). Edit this to update versions.
- `torchao-matrix.toml` — Maps PyTorch minor → list of torchao versions to build in CI. First entry is preferred; extras are optional older builds.
- `vllm-matrix.toml` — Maps PyTorch minor → highest compatible vLLM version (CUDA and XPU), plus `[vllm_xpu_kernels]` (XPU kernel version per torch minor). A newer vLLM will not compile against an older torch. Unmapped minors fall back to `VLLM_VERSION` from `.env`.
- `scripts/resolve-vllm-version.py` — Reads `vllm-matrix.toml` for a torch version; used by `build-vllm.sh` and the CUDA skip check.
- `scripts/common.sh` — Loads `.env`, detects `GPU_BACKEND` (cuda/rocm/xpu), computes derived vars (`ACCEL_SHORT`, `PT_VER`, etc.), creates `wheels/` dir.
- `scripts/build-*.sh` — One script per package. Standalone: `bash scripts/build-xformers.sh`. Set `GPU_BACKEND=rocm` for ROCm or `GPU_BACKEND=xpu` for Intel XPU builds.
- `scripts/resolve-torchao-versions.py` — Reads `torchao-matrix.toml` for a torch version; used by CI and `make torchao-matrix`.
- `Makefile` — Runs scripts with `.env` exported. `make all` builds everything, `make GPU_BACKEND=rocm <target>` builds for ROCm, `make GPU_BACKEND=xpu vllm` builds for XPU.
- `.github/workflows/build-cuda.yml` — CUDA CI workflow. Builds all wheels in parallel (x86_64 + aarch64), uploads to a GitHub release.
- `.github/workflows/build-rocm.yml` — ROCm CI workflow. Builds GPU wheels for ROCm (x86_64 only), uploads to a separate release.
- `.github/workflows/build-xpu.yml` — XPU (Intel GPU) CI workflow. Builds vLLM and vllm-xpu-kernels for XPU (x86_64 only), uploads to a separate release (`torch{X.Y}-xpu`).
- `.github/workflows/build-llamacpp.yml` — llama.cpp binaries (not wheels, no torch): CUDA + Vulkan tarballs (x86_64 + aarch64) into their own release `llamacpp-<ref>`. See **llama.cpp** below.
- `scripts/ci-install-oneapi.sh` — Install Intel oneAPI toolkit (DPC++ compiler + oneMKL) from Intel's apt repo. Used by `build-xpu.yml`.
- `scripts/trigger-rocm-ci.py` — Discover torch+ROCm combos on the official PyTorch index and dispatch `build-rocm.yml` (dry-run by default; `--trigger` to run).
- `scripts/trigger-cuda-ci.py` — Same for CUDA / `build-cuda.yml` (`cu130` ↔ toolkit `13.0.0`).
- `scripts/ci-assert-build-os.sh` — Fail CI if not Ubuntu 22.04, or after 22.04 standard-support EOL (2027-05-31).

## GPU Backend

Set `GPU_BACKEND` to switch between CUDA, ROCm, and XPU:

| Variable | CUDA (default) | ROCm | XPU (Intel) |
|---|---|---|---|
| `GPU_BACKEND` | `cuda` | `rocm` | `xpu` |
| `ACCEL_SHORT` | `cu130` | `rocm7.0` | `xpu` |
| PyTorch index | `whl/cu130` | `whl/rocm7.0` | `whl/xpu` |
| Release tag | `torch2.10-cu130` | `torch2.10-rocm7.0` | `torch2.12-xpu` |
| Arch list env | `TORCH_CUDA_ARCH_LIST` | `PYTORCH_ROCM_ARCH` | `XPU_AOT_DEVLIST` |
| Toolkit installer | (bundled with runner) | `ci-install-rocm.sh` | `ci-install-oneapi.sh` |

Build scripts use `ACCEL_SHORT` for version suffixes, making them backend-agnostic. `FORCE_CUDA=1` works for both CUDA and ROCm backends (ROCm's HIP layer emulates CUDA APIs). **Do not set `FORCE_CUDA` for XPU** — the Intel DPC++ path is selected via `VLLM_TARGET_DEVICE=xpu` and oneAPI environment variables.

## How to Update a Version

1. Edit `.env` — change the version variable.
2. Done. Scripts, Makefile, and CI all read from `.env`.

**torchao (CI):** edit `torchao-matrix.toml` instead — add/remove versions under the torch minor key. First entry is preferred (hard fail); extras are optional (`continue-on-error`). Local `make torchao` still uses `TORCHAO_VERSION` from `.env`; `make torchao-matrix` builds the full list for `PYTORCH_VERSION`.

**vllm (CUDA):** edit `vllm-matrix.toml` — set the torch minor → highest compatible vLLM version. `build-vllm.sh` and the CUDA skip check resolve `VLLM_VERSION` from `PYTORCH_VERSION`; unmapped minors fall back to `VLLM_VERSION` in `.env`. ROCm still uses the `(torch, rocm)` pin from the environment/`.env`.

CI infrastructure versions (Python, CUDA/ROCm, PyTorch) come from workflow inputs with defaults matching `.env`.

## Building vLLM against a newer torch than it pins (forward-looking vLLM)

vLLM releases lag PyTorch: when a torch minor has no vLLM release (e.g. torch 2.15, while vLLM 0.32.0 pins 2.13), build the newest vLLM against the newer torch. Each failure below costs about 1 h of self-hosted runner time to discover, so check all of them **before** dispatching. They are handled in `build-vllm.sh`; keep them working when touching it.

| # | Symptom | Cause | Handled by |
|---|---|---|---|
| 1 | Wheel installs but declares `Requires-Dist: torch==<old>` (and `torchvision`/`torchaudio`); pin/install can't resolve | vLLM pins torch exactly in `requirements/cuda.txt` | `strip_torch_pin_if_mismatched` runs vLLM's `tools/use_existing_torch.py --prefix` when the pin differs from `PYTORCH_VERSION` |
| 2 | `CMake Error: GCC >= 13 is required to build vLLM with CUDA (found 11.4.0)` (fails at ~5 min) | vLLM 0.32+ (DeepGEMM/DeepSelect use C++20 `<format>`); Ubuntu 22.04 has GCC 11 | `ensure_gcc13` (ubuntu-toolchain-r PPA, sets `CC`/`CXX`/`CUDAHOSTCXX`) |
| 3 | `fatal error: elfutils/libdwfl.h` at step ~589/591 (fails at ~1 h) | DeepGEMM `deep_jit` headers | `install_cuda_build_deps` (`libdw-dev libibverbs-dev librdmacm-dev`, Ubuntu names for vLLM's Dockerfile `elfutils-devel rdma-core-devel`) |
| 4 | Build crawls: `-DCMAKE_JOB_POOLS:STRING=compile=1` in the log | vLLM runs `MAX_JOBS / NVCC_THREADS` nvcc processes; `NVCC_THREADS == MAX_JOBS` meant one compile at a time | `ci-bootstrap-container.sh` defaults `NVCC_THREADS=2` (log shows `Using MAX_JOBS=32 NVCC_THREADS=2`). On the 32-core runner the full build takes ~1 h |

Related failures in **other** packages when torch moves (same release round):

- torch 2.14+ headers need C++20 (`std::strong_ordering` in `c10/util/intrusive_ptr.h`, `#error C++20 or later compatible compiler is required to use ATen`). Packages that hardcode `-std=c++17` (flash-attn `setup.py` + `hopper/setup.py`, xformers) are rewritten by `force_torch_cxx_std` (`common.sh`). The transformer-engine header preflight uses `TORCH_CXX_STD`. Packages that don't hardcode `-std` (PyG, torchao, mslk) pick up torch's own default.
- flash-attn runs `MAX_JOBS` nvcc processes, each with `--threads NVCC_THREADS`, so its script divides `MAX_JOBS` by `NVCC_THREADS`.

Toolkit / arch notes for torch 2.16 (check again on the next minor):

- torch 2.16 publishes cu132 (stable), cu134, cu135 and rocm10.1 (stable), rocm10.2, xpu. **No cu130 wheels**, so `.env` `CUDA_VERSION` moved to `13.2.0`. Source of truth: `.github/scripts/generate_binary_build_matrix.py` (`CUDA_ARCHES`, `CUDA_STABLE`, `ROCM_ARCHES`) and the compatibility table in `RELEASE.md` on pytorch/pytorch.
- `TORCH_CUDA_ARCH_LIST` includes `10.3` (B300/GB300; nvcc >= 12.9; accepted by torch's `cpp_extension` `supported_arches`). The torch wheels themselves only ship `10.0` SASS, which runs on 10.x devices.
- `10.7` (Rubin, VR NVL72) needs CUDA >= 13.4 (torch `cmake/.../select_compute_arch.cmake` only enables it for 13.4+). Don't add it while the build toolkit is 13.2.
- **ROCm 10+ cannot be built by CI.** AMD publishes no apt repo for it (`repo.radeon.com/rocm/apt/` stops at 7.2.x); it ships as `rocm-sdk` pip wheels. `ci-install-rocm.sh` fails fast and `trigger-rocm-ci.py` skips such combos. `torch2.15-rocm10.0` was built locally on Ubuntu 24.04 against `rocm-sdk-devel` (see its release notes); torch 2.16 (rocm10.1 / rocm10.2 only) needs the same. `build-rocm.yml` can only build apt-installable combos; the newest is torch 2.14 + rocm 7.2 (torch 2.15 ships rocm7.14 / rocm10.0, torch 2.16 rocm10.1 / rocm10.2).
- **XPU** (`build-xpu.yml`): torch 2.16+xpu is built with oneAPI **2026.2** (`intel-sycl-rt==2026.2.0`) and needs `triton-xpu~=3.9.1`. `.env` `ONEAPI_VERSION` / the workflow default follow it; `check_oneapi_matches_torch` (`common.sh`) fails the kernels build if they differ. vLLM 0.35.0 builds no C++ on XPU: the native code is in **vllm-xpu-kernels**, which upstream builds for one torch per release (0.1.18 → 2.15), so `build-vllm-xpu-kernels.sh` rebuilds the version vLLM pins (`vllm-matrix.toml` `[vllm_xpu_kernels]`) as `X.Y.Z+ptXYxpu`. vLLM's XPU `torch==` and `triton==X+xpu` pins are stripped when they differ from the target torch; its `vllm_xpu_kernels==X.Y.Z` pin is kept (the local build satisfies it).

### Checklist before dispatching a new (torch, vLLM) pair

1. Pick the vLLM version: newest release whose `requirements/cuda.txt` torch pin is ≤ the target torch:
   ```bash
   for t in $(gh release list --repo vllm-project/vllm --limit 10 --json tagName -q '.[].tagName'); do
     echo "$t $(gh api "repos/vllm-project/vllm/contents/requirements/cuda.txt?ref=$t" -q .content | base64 -d | grep -E '^torch==')"
   done
   ```
   Add it to `vllm-matrix.toml` (and `torchao-matrix.toml` for the new torch minor; both resolvers hard-fail on an unmapped minor).
2. Diff vLLM's build requirements against the previous build before spending runner time:
   - `docker/Dockerfile` system packages (`dnf install` / `apt-get install` in the build stage) → add Ubuntu equivalents to `install_cuda_build_deps`.
   - `CMakeLists.txt` `message(FATAL_ERROR ...)` compiler/toolkit checks (`grep -n "FATAL_ERROR\|VERSION_LESS" CMakeLists.txt`).
   - `requirements/build.txt` / `pyproject.toml` `[build-system]` Python build deps → add them to the `pip install` in `build-vllm.sh`.
3. Dispatch vLLM alone (`-f packages=vllm`) so a failure doesn't hold up the rest. Use `-f override-previous=true` only when replacing a bad wheel. There is one x86_64 self-hosted runner and long jobs run one at a time, so don't queue jobs you already know will fail.
4. After the job, check its log and the wheel (they're printed by `report_glibcxx`):
   - `max GLIBCXX`: anything above `GLIBCXX_3.4.30` needs a newer libstdc++ than stock Ubuntu 22.04/RHEL at runtime. With GCC 13, `GLIBCXX_3.4.31` is expected for `_deepselect_C` and `deep_gemm/_C_extension` only (`std::to_chars(_Float128)`); the core `_C` must stay ≤ 3.4.30.
   - Metadata: `unzip -p vllm-*.whl '*.dist-info/METADATA' | grep -E '^Requires-Dist: torch'` must not pin the old torch.
5. Add the `"<torch>,<cuda>"` entry to milabench `platforms.toml` `[vllm.cuda]`, then `milabench pin --set cuda=<NNN> torch=<X.Y.Z>`.

## How to Add a New Package

1. Add `NEW_PACKAGE_VERSION=X.Y.Z` to `.env`.
2. Create `scripts/build-new-package.sh`:
   - Start with `set -euo pipefail` and `source common.sh`.
   - Clone the repo, build with `pip wheel . -v --no-cache-dir --no-deps --no-build-isolation -w "$WHEELS_DIR/"`, clean up.
   - Set `MAX_JOBS="${MAX_JOBS:-2}"` to avoid OOM on CI runners.
   - Use `ACCEL_SHORT` (not `CUDA_SHORT`) for version suffixes to support both backends.
3. Add a target to `Makefile` and include it in `all`.
4. Add a job to `.github/workflows/build-cuda.yml` (CUDA) and/or `.github/workflows/build-rocm.yml` (ROCm):
   - Copy an existing build job (e.g., `build-torchao`).
   - Update the job name, check pattern (grep for wheel filename prefix), and script path.
   - The job must have `needs: [create-release]`, `if: ${{ !cancelled() }}`, and `permissions: contents: write`.
   - CUDA jobs include an arch matrix (x86_64 + aarch64). ROCm jobs are x86_64 only.

## Existing Packages

| Package | .env variable | Git tag format | Wheel prefix | Notes |
|---|---|---|---|---|
| xformers | `XFORMERS_VERSION` | `v{VERSION}` | `xformers-` | Uses `BUILD_VERSION`. CUDA: `FORCE_CUDA=1` + Blackwell patches. ROCm: sets `HIP_ARCHITECTURES` from `PYTORCH_ROCM_ARCH`; do **not** set `FORCE_CUDA` (that forces the nvcc path). |
| pytorch_cluster | `PYTORCH_CLUSTER_VERSION` | `{VERSION}` (no v) | `torch_cluster-` | Version patched via sed in setup.py |
| pytorch_sparse | `PYTORCH_SPARSE_VERSION` | `{VERSION}` (no v) | `torch_sparse-` | Same as cluster. ROCm: `patches/pytorch_sparse/csrc/cuda/utils.cuh` avoids 32-bit `__shfl_*_sync` masks (ROCm 7.2+). |
| pytorch_scatter | `PYTORCH_SCATTER_VERSION` | `{VERSION}` (no v) | `torch_scatter-` | Same as cluster. ROCm: `patches/pytorch_scatter/csrc/cuda/utils.cuh` (same warp-mask fix as sparse). |
| pyg_lib | `PYG_LIB_VERSION` | `{VERSION}` (no v) | `pyg_lib-` | CUDA only (no ROCm support upstream). From [pyg-team/pyg-lib](https://github.com/pyg-team/pyg-lib); repo dir is `pyg-lib` but cloned into `pyg_lib` to match the import name. Needs recursive + shallow submodules (cutlass, cuCollections, cccl, METIS). Builds a `py_limited_api`/abi3 wheel (tag `cp310-abi3`), so one wheel per arch covers all supported CPython versions. Version patched via sed in setup.py, same as cluster. |
| torchao | `TORCHAO_VERSION` (local) / `torchao-matrix.toml` (CI) | `v{VERSION}` | `torchao-` | Uses `VERSION_SUFFIX`. CI builds every version listed for the torch minor; non-primary rows are `continue-on-error`. Skip-existing matches the exact version. From 0.17+, CUDA kernels are ABI-stable on torch 2.11+ (only 0.16 stays locked to 2.10). Install pins stay in milabench `[compat.torchao]`. |
| flash-attn (FA2) | `FLASH_ATTN_VERSION` | `v{VERSION}` | `flash_attn-2` | FA2+FA3 combined |
| flash-attn-4 (FA4) | `FLASH_ATTN_4_TAG` | `fa4-v4.0.0.betaN` (full tag) | `flash_attn_4-` | Pure Python (py3-none-any), built from `flash_attn/cute/` via `python -m build`. CUDA workflow only (backend-agnostic). |
| torchtitan | `TORCHTITAN_REF` (git ref) | `{SHA}` or `v{VERSION}` | `torchtitan-` | Pure Python (py3-none-any) from [pytorch/torchtitan](https://github.com/pytorch/torchtitan) via `python -m build`. Version comes from the repo's `assets/version.txt` (not `.env`), so the wheel is `torchtitan-{VERSION}-py3-none-any`. Ref pin matches milabench `benchmarks/torchtitan/requirements.toml`. CUDA workflow only (backend-agnostic); skip-existing matches any `torchtitan-*` wheel, so bump via `--override-previous` when `TORCHTITAN_REF` moves. |
| aiter | `AITER_VERSION` | `v{VERSION}` (full tag) | `aiter-` / `amd_aiter-` | ROCm-only. GPU kernel library from ROCm/aiter. Built with `PREBUILD_KERNELS=1`. |
| mori | `MORI_VERSION` | `v{VERSION}` (full tag) | `amd_mori-` | ROCm-only. Modular RDMA Interface from [ROCm/mori](https://github.com/ROCm/mori). Needs recursive submodules + `libpci-dev` / `libibverbs-dev`. Archs via `MORI_GPU_ARCHS` (default `gfx942;gfx950`, else `PYTORCH_ROCM_ARCH`). |
| amdsmi | (none, from ROCm toolkit) | N/A | `amdsmi-` | ROCm-only. Python wrapper built from `/opt/rocm/share/amd_smi`. |
| atom | `ATOM_VERSION` | `v{VERSION}` | `atom-` | ROCm-only. [ROCm/ATOM](https://github.com/ROCm/ATOM) inference server for milabench `serving-*` benchmarks. Pure Python wheel (`py3-none-any`); runtime needs `amd_aiter` (and often `amd_mori` for MoE EP). Build after `aiter`. `ATOM_MESH_BUILD=0` by default (optional Rust mesh). |
| vllm | `VLLM_VERSION` (rocm/xpu/fallback) / `vllm-matrix.toml` (cuda) | `v{VERSION}` | `vllm-` | CUDA + ROCm + XPU. **CUDA version is resolved from the torch version** via `vllm-matrix.toml` (highest compatible build; unmapped minors fall back to `.env`) because a newer vLLM won't compile against an older torch (e.g. 0.26 targets the torch 2.11 stable ABI and fails on 2.10). ROCm and XPU keep their backend-specific pin from the environment/`.env`. Wheel version forced to `{VERSION}+{ACCEL_SHORT}` via `VLLM_VERSION_OVERRIDE` so the CUDA/ROCm/XPU tag is explicit. ROCm builds depend on flash-attn, aiter, mori, amdsmi. **XPU builds** use `VLLM_TARGET_DEVICE=xpu`, require Intel oneAPI toolkit (DPC++ + oneMKL), and install `triton-xpu` in place of NVIDIA triton. Optional AOT compilation via `XPU_AOT_DEVLIST` (e.g. `pvc` for Data Center GPU Max). vLLM 0.26+ needs `setuptools-rust` and a prebuilt Rust frontend via upstream `build_rust.sh`. |
| vllm-xpu-kernels | `vllm-matrix.toml` `[vllm_xpu_kernels]` | `v{VERSION}` | `vllm_xpu_kernels-` | XPU only. SYCL kernels from [vllm-project/vllm-xpu-kernels](https://github.com/vllm-project/vllm-xpu-kernels) that vLLM's XPU backend imports; the version is the one the matrix's vLLM pins in `requirements/xpu.txt`. Built `--no-build-isolation` against the target torch with local version `+ptXYxpu`. AOT targets: upstream defaults (pvc, BMG, CRI) unless `VLLM_XPU_AOT_DEVICES` / workflow `kernels-aot-devices` is set (empty = SPIR-V only, JIT at first run). Needs the oneAPI that matches torch. The script fetches the pinned `intel/sycl-tla` commit by SHA and passes it as `VLLM_CUTLASS_SRC_DIR`: 0.1.18's commit is no longer on any sycl-tla branch, so CMake's own clone fails with `reference is not a tree`. |
| mslk | `MSLK_VERSION` | `v{VERSION}` | `mslk-` | CUDA + ROCm. Built from [meta-pytorch/MSLK](https://github.com/meta-pytorch/MSLK) with `BUILD_FROM_NOVA=0` so the wheel is named `mslk` with `+cuXXX` / `+rocmM.m.PATCH` local version (ROCm patch comes from the toolkit, e.g. `+rocm7.2.26015`). Needs recursive git submodules. Match version to PyTorch via milabench `[compat.mslk]`. |
| transformer-engine | `TRANSFORMER_ENGINE_VERSION` | PyPI sdist | `transformer_engine_torch-` | CUDA only. Builds **only the PyTorch extension** (`transformer_engine_torch`) from its PyPI sdist, exactly like milabench's slime benchfile (`pip install transformer-engine[pytorch]==X`). The core library is the prebuilt, torch-independent `transformer_engine_cu12/cu13` wheel on PyPI and is **not** built here (building it from the git repo takes ~75 min and produces a conflicting single `transformer_engine` wheel). Pinned to 2.18.0 to match slime's Megatron-LM pin. `NVTE_PYTORCH_FORCE_BUILD=TRUE` skips the sdist's prebuilt-wheel download; `NVTE_WITH_NCCL_EP=0`. Headers (cuDNN/NCCL/NVTX) come from torch's `nvidia-*` wheels via `CPATH`; `nvml`/`nvtx` apt-installed if missing. A preflight syntax-compiles every extension source first so missing headers fail in minutes. |
| torch-memory-saver | `TORCH_MEMORY_SAVER_REPO` / `_REF` / `_VERSION` | commit SHA | `torch_memory_saver-` | CUDA. Built from the **zhuzilin fork** pinned to a commit, matching milabench `benchmarks/slime/benchfile.py` (not fzyzcjy/torch_memory_saver). Version is whatever its `setup.py` says (`0.0.9.post1+slime`); keep `_VERSION` in sync for skip-existing. Needs `TMS_CUDA_MAJOR` (set from `CUDA_VERSION`). abi3 ext, plain `pip wheel`. |

## llama.cpp (binaries, own release)

`scripts/build-llamacpp.sh <cuda|vulkan|cpu>` builds llama.cpp tag `LLAMACPP_REF` (`.env`) into `llamacpp-dist/llama.cpp-<ref>-<backend>-ubuntu22.04-<arch>.tar.gz` (backend `cuda13.0`, `vulkan`, `cpu`): one flat folder with `llama-server`, `llama-bench`, `llama-cli`, the `libggml-*.so` backend modules (`GGML_BACKEND_DL`, RPATH `$ORIGIN`), `LICENSE` and `BUILD-INFO`. Same layout as upstream's release tarballs.

- **Own release:** `llamacpp-<ref>` (`build-llamacpp.yml`), not the `torch{X.Y}-cu{NNN}` releases: the binaries don't link torch. A new llama.cpp tag is a new release; dispatch with `-f llamacpp-ref=bNNNNN` or bump `LLAMACPP_REF`.
- **Why not upstream's binaries:** they are built on Ubuntu 24.04 (glibc 2.39) against CUDA 13.5 (driver newer than 580) with a generic arch set. Here: Ubuntu 22.04, the CUDA of the torch wheels (13.0), SASS for the GPUs milabench runs (`LLAMACPP_CUDA_ARCHS`; Blackwell as `100a/120a/121a-real`, the variants with the FP4/MXFP4 tensor-core paths).
- **CUDA runtime not bundled** (`libcublasLt` alone is ~0.5 GB): `libcudart.so.13` / `libcublas.so.13` come from a CUDA toolkit or a torch cu13x venv (`site-packages/nvidia/cu13/lib`), which milabench puts on `LD_LIBRARY_PATH`.
- **CPU code:** x86_64 uses `GGML_CPU_ALL_VARIANTS` (one module per x86 level, picked at runtime). aarch64 builds one `armv8.2-a+fp16+dotprod` module: GCC 11 can't build upstream's armv9 `sme` variant.
- **Vulkan:** x86_64 uses the LunarG SDK (jammy's headers are too old), as upstream does. arm64 has no LunarG SDK, so it tries jammy's `libvulkan-dev glslc`; that CI leg is `continue-on-error`.
- **Runners:** CUDA legs (8 arch targets) on `runs-on-long` in `ubuntu:22.04`; Vulkan/CPU on GitHub-hosted `ubuntu-22.04(-arm)` in the same container.
- Local: `make llamacpp LLAMACPP_BACKEND=cuda` (`LLAMACPP_SKIP_DEPS=1` when cmake >= 3.28 / ninja / the toolkit are already installed).

## Key Env Vars in Build Scripts

- `GPU_BACKEND` — `cuda` (default) or `rocm`. Controls which derived vars are computed.
- `ACCEL_SHORT` — Unified accelerator suffix for version strings and PyTorch index URLs.
- `FORCE_CUDA=1` — Build CUDA extensions without a GPU present (CUDA builds). Do **not** set this for ROCm xformers — it selects the nvcc path.
- `HIP_ARCHITECTURES` — Space-separated AMD GPU architectures for xformers ROCm builds (derived from `PYTORCH_ROCM_ARCH`).
- `FLASH_ATTENTION_FORCE_BUILD=TRUE` — Skip prebuilt wheel download, build from source.
- `FLASH_ATTENTION_FORCE_CXX11_ABI=TRUE` — Use C++11 ABI (matches modern PyTorch).
- `MAX_JOBS=2` — Default parallel compilations on GitHub-hosted jobs (avoids OOM on ~7GB RAM). Long/self-hosted jobs set `max-jobs-long` (default `0` = `nproc`) via container bootstrap.
- `TORCH_CUDA_ARCH_LIST` — Semicolon-separated NVIDIA GPU architectures (CUDA builds).
- `PYTORCH_ROCM_ARCH` — Semicolon-separated AMD GPU architectures (ROCm builds, e.g., `gfx90a;gfx942`).
- `MORI_GPU_ARCHS` — Semicolon-separated AMD GPU architectures for MORI (defaults to `PYTORCH_ROCM_ARCH` if unset).
- `ONEAPI_ROOT` — Intel oneAPI install root (default `/opt/intel/oneapi`). `common.sh` sources `$ONEAPI_ROOT/setvars.sh` when `GPU_BACKEND=xpu`.
- `ONEAPI_VERSION` — Intel oneAPI Toolkit version used by `ci-install-oneapi.sh` (e.g., `2026.1`). XPU builds only.
- `XPU_AOT_DEVLIST` / `USE_AOT_DEVLIST` — Comma-separated SYCL AOT compilation targets (e.g., `pvc` for Data Center GPU Max, `acm-g10` for Arc A770). Empty = SPIR-V JIT at runtime on any Intel GPU. XPU builds only.

## CI Behavior

- Wheels are uploaded directly to a GitHub release.
  - CUDA tag: `torch{X.Y}-cu{MAJMIN}` (e.g., `torch2.10-cu130`)
  - ROCm tag: `torch{X.Y}-rocm{MAJ}.{MIN}` (e.g., `torch2.10-rocm7.0`)
- `scripts/ci-skip-if-wheel-exists.sh` — Central skip-existing check: matches the exact wheel name each build would produce (version from `.env`, local tags from `ACCEL_SHORT` / `PT_VER` / flash-attn local version). Used by both workflows when `override-previous: false`. **amdsmi** is the exception (toolkit version not pinned in `.env`): any `amdsmi-*-py3-none-any` on the release counts as present.
- CUDA: both x86_64 and aarch64 are built in parallel.
- ROCm: x86_64 only. Builds for multiple ROCm versions in parallel via `rocm-versions` JSON array input (default: `["7.2"]` with torch 2.12.0; 7.0 only has torch 2.10 wheels). Each version gets its own release. Toolkit install is centralized in `scripts/ci-install-rocm.sh` (AMD apt pin, `libxml2` for ROCm `lld`, HIP/ML SDKs, and a hipcc smoke compile).
- **Long vs short runners:** GitHub-hosted runners hard-cap at 6h, so packages that typically exceed that (`xformers`, `flash-attention`, `aiter`, `mori`, `atom`, `vllm`, `mslk`, `transformer-engine`) use `runs-on-long` (default `self-hosted,linux,cpu`; arch label `X64`/`ARM64` is appended from the matrix) inside `container-image` (default `ubuntu:22.04`). Short jobs use GitHub-hosted `ubuntu-22.04` / `ubuntu-22.04-arm`. CUDA long jobs (x86_64 + aarch64) and ROCm (x86_64-only) all run on self-hosted. Bootstrap via `scripts/ci-bootstrap-container.sh`. Long jobs set `MAX_JOBS` from `max-jobs-long` (default `0` → `nproc`) plus matching `CMAKE_BUILD_PARALLEL_LEVEL` / `NVCC_THREADS`.
- **Build OS:** Ubuntu **22.04** (glibc compatibility). `scripts/ci-assert-build-os.sh` fails CI if the runner/container is not 22.04, or after Ubuntu 22.04 standard-support EOL (**2027-05-31**). Wired from container bootstrap and `common.sh` under `GITHUB_ACTIONS`.
- **Container Python:** Long jobs install **uv** + CPython via `scripts/ci-bootstrap-container.sh` (`uv python install`, version from `PYTHON_VERSION` / workflow `python-version`). `actions/setup-python` is skipped in containers (`WHEELS_IN_CONTAINER=1`) because toolcache Pythons often need a newer glibc than 22.04 provides.

## Triggering CI from the PyTorch index

```bash
# ROCm: list torch+ROCm combos with cp312 linux wheels (dry-run)
python3 scripts/trigger-rocm-ci.py --min-torch 2.10 --min-rocm 7.0 --latest-patch

# ROCm: dispatch; skip releases that already have assets
python3 scripts/trigger-rocm-ci.py --min-torch 2.10 --min-rocm 7.0 \
  --latest-patch --skip-existing --trigger

# CUDA: list torch+CUDA combos (maps cu130 -> cuda-version 13.0.0)
python3 scripts/trigger-cuda-ci.py --min-torch 2.10 --min-cuda 12.6 --latest-patch

# CUDA: dispatch missing releases
python3 scripts/trigger-cuda-ci.py --min-torch 2.10 --min-cuda 12.6 \
  --latest-patch --skip-existing --trigger
```

ROCm dispatches one workflow run per torch version (all matching ROCm versions in `rocm-versions`). CUDA dispatches one run per `(torch, cuda)` pair (`cuda-version` is a single toolkit string).
