#!/bin/bash
# Install ROCm toolkit packages for CI wheel builds.
# Usage: bash scripts/ci-install-rocm.sh <rocm-version> [--with-amdsmi]
#
# Prefers AMD's apt packages over Ubuntu's stale hipcc (5.7.x) and exports
# ROCM/HIP paths for subsequent steps when running under GitHub Actions.
set -euo pipefail

ROCM_VERSION="${1:?Usage: $0 <rocm-version> [--with-amdsmi]}"
shift || true

WITH_AMDSMI=0
for arg in "$@"; do
    case "$arg" in
        --with-amdsmi) WITH_AMDSMI=1 ;;
        *)
            echo "Unknown argument: $arg" >&2
            exit 1
            ;;
    esac
done

# Job containers usually run as root — sudo is unnecessary / may be missing.
if [ "$(id -u)" -eq 0 ]; then
    SUDO=""
else
    SUDO="sudo"
fi

$SUDO mkdir -p --mode=0755 /etc/apt/keyrings
curl -fsSL https://repo.radeon.com/rocm/rocm.gpg.key \
    | $SUDO gpg --dearmor -o /etc/apt/keyrings/rocm.gpg

CODENAME="$(lsb_release -cs)"
# ROCm 10+ has no apt repo (it ships as rocm-sdk pip wheels): fail now rather
# than after apt-get update with an opaque 404.
if ! curl -fsSI "https://repo.radeon.com/rocm/apt/${ROCM_VERSION}/dists/${CODENAME}/Release" >/dev/null; then
    echo "ERROR: no ROCm ${ROCM_VERSION} apt repo for ${CODENAME} on repo.radeon.com." >&2
    echo "       ROCm 10+ ships as rocm-sdk wheels; build those locally (AGENTS.md, 'ROCm 10+')." >&2
    exit 1
fi
echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/rocm.gpg] https://repo.radeon.com/rocm/apt/${ROCM_VERSION} ${CODENAME} main" \
    | $SUDO tee /etc/apt/sources.list.d/rocm.list

# Prefer AMD packages when Ubuntu ships overlapping names (hipcc, etc.).
$SUDO tee /etc/apt/preferences.d/rocm-pin-600 >/dev/null <<'EOF'
Package: *
Pin: release o=repo.radeon.com
Pin-Priority: 600
EOF

$SUDO apt-get update

# Free more space — rocm-hip-sdk is large on GitHub-hosted runners.
$SUDO rm -rf \
    /usr/share/dotnet \
    /usr/local/lib/android \
    /opt/ghc \
    /opt/hostedtoolcache/CodeQL \
    /usr/local/.ghcup \
    /usr/share/swift \
    /usr/local/share/powershell \
    || true

# ROCm's bundled lld (amdgcn-link) is dynamically linked against libxml2.so.2
# but the AMD packages do not always pull it in on minimal containers, which
# then fail every hipcc device compile with:
#   lld: error while loading shared libraries: libxml2.so.2
$SUDO apt-get install -y --no-install-recommends libxml2

# Full HIP + ML development stacks. rocm-hip-sdk alone omits MIOpen, which
# torch's LoadHIP.cmake and packages like vllm/mslk require at configure time.
PKGS=(rocm-hip-sdk rocm-ml-sdk rocm-cmake)

if [ "$WITH_AMDSMI" -eq 1 ]; then
    PKGS+=(rocm-smi-lib amd-smi-lib)
fi

$SUDO apt-get install -y "${PKGS[@]}"

# Make the toolkit visible to later workflow steps.
if [ -n "${GITHUB_PATH:-}" ]; then
    echo "/opt/rocm/bin" >> "$GITHUB_PATH"
fi
if [ -n "${GITHUB_ENV:-}" ]; then
    {
        echo "ROCM_PATH=/opt/rocm"
        echo "ROCM_HOME=/opt/rocm"
        echo "HIP_PATH=/opt/rocm"
        echo "CUDA_HOME=/opt/rocm"
    } >> "$GITHUB_ENV"
fi

echo "==> ROCm ${ROCM_VERSION} installed (rocm-hip-sdk + rocm-ml-sdk)"
command -v hipcc
hipcc --version || true

# Fail fast if the linker is still missing runtime deps (e.g. libxml2).
LLD="$(readlink -f /opt/rocm/lib/llvm/bin/lld 2>/dev/null || true)"
if [ -n "$LLD" ] && [ -x "$LLD" ]; then
    if ldd "$LLD" 2>/dev/null | grep -q "not found"; then
        echo "ERROR: ROCm lld has unresolved shared libraries:" >&2
        ldd "$LLD" >&2 || true
        exit 1
    fi
fi

# Minimal device compile smoke test (no GPU needed). Exercises hipcc + the
# amdgcn linker path that previously failed without libxml2.
SMOKE="$(mktemp -d)"
cat > "$SMOKE/smoke.hip" <<'EOF'
#include <hip/hip_runtime.h>
__global__ void k(int *x) { *x = 1; }
EOF
# MI355X → gfx950 (matches workflow / trigger-rocm-ci defaults)
OFFLOAD_ARCH="${PYTORCH_ROCM_ARCH:-gfx950}"
OFFLOAD_ARCH="${OFFLOAD_ARCH%%;*}"
OFFLOAD_ARCH="${OFFLOAD_ARCH:-gfx950}"
hipcc --offload-arch="$OFFLOAD_ARCH" -c "$SMOKE/smoke.hip" -o "$SMOKE/smoke.o"
rm -rf "$SMOKE"
echo "==> hipcc smoke compile ok (--offload-arch=${OFFLOAD_ARCH})"

df -h / | tail -1
ls /opt/rocm/include/hipsolver/hipsolver.h \
    /opt/rocm/include/hipsparse/hipsparse.h \
    /opt/rocm/include/hipblaslt/hipblaslt-ext.hpp \
    /opt/rocm/include/thrust/complex.h \
    /opt/rocm/include/miopen/miopen.h \
    2>/dev/null || true
