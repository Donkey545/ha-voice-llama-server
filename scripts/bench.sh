#!/usr/bin/env bash
# bench.sh -- the exact llama-bench sweep used to pick the final configuration.
#
# Run this on an idle machine (no llama-server running) so the numbers are
# comparable. Output is Markdown so it can be pasted into docs/TUNING.md.
#
# Usage:
#   ./bench.sh
#   MODEL=/opt/models/Qwen3.5-2B-Q4_K_M.gguf BUILD_DIR=/opt/llama.cpp/build-vk ./bench.sh
#
# Environment:
#   MODEL      path to the GGUF file (default Qwen3.5-2B-Q4_K_M)
#   BUILD_DIR  directory containing bin/llama-bench (default /opt/llama.cpp/build-vk)
#   THREADS    CPU thread count for the baseline (default 6 = physical cores)

set -euo pipefail

MODEL="${MODEL:-/opt/models/Qwen3.5-2B-Q4_K_M.gguf}"
BUILD_DIR="${BUILD_DIR:-/opt/llama.cpp/build-vk}"
THREADS="${THREADS:-6}"
BENCH="${BUILD_DIR}/bin/llama-bench"

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
note() { printf '\n==> %s\n' "$*" >&2; }

[ -x "$BENCH" ] || die "llama-bench not found or not executable: $BENCH"
[ -f "$MODEL" ] || die "model not found: $MODEL"

note "model: $MODEL"
note "build: $BUILD_DIR"

# 1. Vulkan prefill: 2048-token prompt, no generation. This is the number that
#    matters for the ~2-3.5k token Home Assistant system prefix.
note "Vulkan prefill (q8_0 KV, flash attention)"
"$BENCH" -m "$MODEL" -ngl 99 -fa 1 -ctk q8_0 -ctv q8_0 -p 2048 -n 0 -r 3 -o md

# 2. Vulkan interactive shape: 16-token prompt, 32-token generation, quantized KV.
note "Vulkan chat shape (pp16 / tg32, q8_0 KV)"
"$BENCH" -m "$MODEL" -ngl 99 -fa 1 -ck q8_0 -p 16 -n 32 -r 5 -o md

# 3. CPU baselines: same shapes, CPU only, pinned to physical cores.
note "CPU prefill baseline (-ngl 0 -t ${THREADS})"
"$BENCH" -m "$MODEL" -ngl 0 -t "$THREADS" -p 2048 -n 0 -r 3 -o md

note "CPU chat baseline (-ngl 0 -t ${THREADS})"
"$BENCH" -m "$MODEL" -ngl 0 -t "$THREADS" -p 16 -n 32 -r 5 -o md

note "done"
