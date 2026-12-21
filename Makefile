.EXPORT_ALL_VARIABLES:
include .env

GPU_BACKEND ?= cuda
PYTHON      ?= python3.12

CUDA_MAJOR  := $(word 1,$(subst ., ,$(CUDA_VERSION)))
CUDA_MINOR  := $(word 2,$(subst ., ,$(CUDA_VERSION)))
ROCM_MAJOR  := $(word 1,$(subst ., ,$(ROCM_VERSION)))
ROCM_MINOR  := $(word 2,$(subst ., ,$(ROCM_VERSION)))
TORCH_MAJOR := $(word 1,$(subst ., ,$(PYTORCH_VERSION)))
TORCH_MINOR := $(word 2,$(subst ., ,$(PYTORCH_VERSION)))

CUDA_SHORT       := cu$(CUDA_MAJOR)$(CUDA_MINOR)
ROCM_SHORT       := rocm$(ROCM_MAJOR).$(ROCM_MINOR)
PT_VER           := pt$(TORCH_MAJOR)$(TORCH_MINOR)
TORCH_SHORT      := $(TORCH_MAJOR).$(TORCH_MINOR)
WHEEL_CUDA_VERSION := $(CUDA_MAJOR)
WHEELS_DIR       ?= $(CURDIR)/wheels

ifeq ($(GPU_BACKEND),rocm)
  ACCEL_SHORT := $(ROCM_SHORT)
else ifeq ($(GPU_BACKEND),xpu)
  ACCEL_SHORT := xpu
else
  ACCEL_SHORT := $(CUDA_SHORT)
endif

VENV_DIR     := .venv-$(ACCEL_SHORT)
VENV_SENTINEL := $(VENV_DIR)/.torch-$(PYTORCH_VERSION)

# Activate the venv for every recipe
export VIRTUAL_ENV := $(CURDIR)/$(VENV_DIR)
export PATH := $(CURDIR)/$(VENV_DIR)/bin:$(PATH)

MATRIX_PYTORCH_VERSIONS ?= 2.10.0 2.11.0 2.12.0 2.13.0 2.14.0 2.15.0 2.16.0
MATRIX_CUDA_VERSIONS    ?= 13.0.0 13.2.0

.PHONY: all matrix xformers pyg pytorch-cluster pytorch-sparse pytorch-scatter pyg-lib \
        torchao torchao-matrix flash-attention flash-attention-4 mslk \
        transformer-engine torch-memory-saver torchtitan aiter mori amdsmi atom vllm vllm-xpu-kernels llamacpp clean

all: xformers pyg torchao flash-attention flash-attention-4 mslk transformer-engine torch-memory-saver torchtitan

pyg: pytorch-cluster pytorch-sparse pytorch-scatter pyg-lib

matrix:
	@for pt in $(MATRIX_PYTORCH_VERSIONS); do \
		for cuda in $(MATRIX_CUDA_VERSIONS); do \
			echo "===== Dispatching: PyTorch $$pt + CUDA $$cuda ====="; \
			gh workflow run build-cuda.yml \
				-f torch-version=$$pt \
				-f cuda-version=$$cuda; \
		done; \
	done

# ---------- environment setup (automatic) ----------

$(VENV_DIR):
	uv venv $(VENV_DIR) --python $(PYTHON) --seed

$(VENV_SENTINEL): | $(VENV_DIR)
	uv pip install --python $(VENV_DIR)/bin/python \
		torch==$(PYTORCH_VERSION) \
		--index-url https://download.pytorch.org/whl/$(ACCEL_SHORT)
	@touch $@

# ---------- build targets ----------

xformers: $(VENV_SENTINEL)
	bash scripts/build-xformers.sh

pytorch-cluster: $(VENV_SENTINEL)
	bash scripts/build-pyg.sh pytorch_cluster

pytorch-sparse: $(VENV_SENTINEL)
	bash scripts/build-pyg.sh pytorch_sparse

pytorch-scatter: $(VENV_SENTINEL)
	bash scripts/build-pyg.sh pytorch_scatter

pyg-lib: $(VENV_SENTINEL)
	bash scripts/build-pyg.sh pyg_lib

torchao: $(VENV_SENTINEL)
	bash scripts/build-torchao.sh

# Build every torchao version listed for PYTORCH_VERSION in torchao-matrix.toml
torchao-matrix: $(VENV_SENTINEL)
	@vers=$$(python3 scripts/resolve-torchao-versions.py --torch "$(PYTORCH_VERSION)" --versions-only); \
	python3 -c "import json,os,subprocess,sys; \
versions=json.loads(sys.argv[1]); \
[subprocess.check_call(['bash','scripts/build-torchao.sh'], env={**os.environ, 'TORCHAO_VERSION': v}) for v in versions]" "$$vers"

flash-attention: $(VENV_SENTINEL)
	bash scripts/build-flash-attention.sh

flash-attention-4: $(VENV_SENTINEL)
	bash scripts/build-flash-attention-4.sh

torchtitan: $(VENV_SENTINEL)
	bash scripts/build-torchtitan.sh

mslk: $(VENV_SENTINEL)
	bash scripts/build-mslk.sh

transformer-engine: $(VENV_SENTINEL)
	bash scripts/build-transformer-engine.sh

torch-memory-saver: $(VENV_SENTINEL)
	bash scripts/build-torch-memory-saver.sh

aiter: $(VENV_SENTINEL)
	bash scripts/build-aiter.sh

mori: $(VENV_SENTINEL)
	bash scripts/build-mori.sh

amdsmi: $(VENV_SENTINEL)
	bash scripts/build-amdsmi.sh

atom: aiter
	bash scripts/build-atom.sh

ifeq ($(GPU_BACKEND),rocm)
vllm: flash-attention aiter mori amdsmi
else
vllm: $(VENV_SENTINEL)
endif
# XPU: only vllm and vllm-xpu-kernels need source compilation; all other packages come from download.pytorch.org/whl/xpu
	bash scripts/build-vllm.sh

# XPU only: SYCL kernels vLLM's XPU backend imports, rebuilt for PYTORCH_VERSION
vllm-xpu-kernels: $(VENV_SENTINEL)
	GPU_BACKEND=xpu bash scripts/build-vllm-xpu-kernels.sh

# llama.cpp binaries (not a wheel, no torch): LLAMACPP_BACKEND=cuda|vulkan|cpu -> llamacpp-dist/*.tar.gz
LLAMACPP_BACKEND ?= cuda
llamacpp:
	bash scripts/build-llamacpp.sh $(LLAMACPP_BACKEND)

clean:
	rm -rf wheels/ llamacpp-dist/ .venv-*/
