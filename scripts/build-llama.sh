#!/usr/bin/env bash
# build-llama.sh -- reproducible build of llama.cpp for the Ryzen 5 PRO 5650GE
# (Cezanne / Zen 3) + Radeon RX Vega 7 (gfx90c) Home Assistant voice server.
#
# Strategy: CPU kernels compiled for znver3, Vulkan backend enabled, no CUDA and
# no ROCm/HIP. gfx90c has no matrix cores and full HIP is a dead end on this APU.
#
# Usage:
#   ./build-llama.sh
#   SRC=~/src/llama.cpp BUILD=~/build/llama-vk JOBS=6 ./build-llama.sh
#
# Environment:
#   SRC            llama.cpp source checkout      (default /opt/llama.cpp)
#   BUILD          CMake build directory          (default $SRC/build-vk)
#   LLAMA_COMMIT   pinned upstream commit         (default 9c003a9)
#   JOBS           parallel build jobs            (default 6, i.e. physical cores)
#
# The build is intentionally single-configuration Release and uses Ninja so the
# post-build assertions can inspect build.ninja directly.

set -euo pipefail

SRC="${SRC:-/opt/llama.cpp}"
BUILD="${BUILD:-${SRC}/build-vk}"
LLAMA_COMMIT="${LLAMA_COMMIT:-9c003a9}"
JOBS="${JOBS:-6}"

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
note() { printf '==> %s\n' "$*" >&2; }

# ---------------------------------------------------------------- prerequisites
for tool in cmake ninja glslc git; do
  command -v "$tool" >/dev/null 2>&1 \
    || die "missing prerequisite '$tool' (apt install cmake ninja-build glslc git)"
done

[ -d "$SRC/.git" ] || die "SRC='$SRC' is not a llama.cpp git checkout"
[ -f "$SRC/CMakeLists.txt" ] || die "SRC='$SRC' does not look like llama.cpp (no CMakeLists.txt)"

# ------------------------------------------------------------------ pin the commit
actual_commit="$(git -C "$SRC" rev-parse --short=7 HEAD)"
if [ "$actual_commit" != "$LLAMA_COMMIT" ]; then
  note "HEAD is ${actual_commit}, pinned commit is ${LLAMA_COMMIT}; checking it out"
  git -C "$SRC" fetch --all --tags
  git -C "$SRC" checkout --detach "$LLAMA_COMMIT" \
    || die "cannot check out pinned commit ${LLAMA_COMMIT} in ${SRC}"
fi

# ------------------------------------------------------------------------ configure
note "configuring ${BUILD} from ${SRC}"
cmake -S "$SRC" -B "$BUILD" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DGGML_NATIVE=OFF \
  -DGGML_VULKAN=ON \
  -DCMAKE_C_FLAGS="-march=znver3" \
  -DCMAKE_CXX_FLAGS="-march=znver3" \
  -DLLAMA_CURL=OFF -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=ON

# ---------------------------------------------------------------------------- build
note "building llama-bench llama-server llama-cli with -j${JOBS}"
cmake --build "$BUILD" -j"$JOBS" --target llama-bench llama-server llama-cli

# ------------------------------------------------------------------------ verification
note "verifying build flags and Vulkan linkage"

grep -q -- '-march=znver3' "$BUILD/build.ninja" \
  || die "build.ninja does not contain -march=znver3; CPU was not built for Zen 3"

llama_server="$BUILD/bin/llama-server"
[ -x "$llama_server" ] || die "missing executable: $llama_server"

ldd "$llama_server" 2>/dev/null | grep -qi 'libvulkan' \
  || die "llama-server is not linked against libvulkan; Vulkan backend missing"

if ! ldd "$llama_server" 2>/dev/null | grep -qi 'libggml-vulkan'; then
  note "warning: libggml-vulkan is loaded dynamically, not present in ldd output"
fi

note "OK: $(readlink -f "$llama_server")"
note "binaries: llama-bench llama-server llama-cli in ${BUILD}/bin"
