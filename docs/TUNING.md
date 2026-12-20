# Tuning notes — llama.cpp on Ryzen 5 PRO 5650GE + Vega 7 (gfx90c)

This document records the measured findings and the reasoning behind the final
configuration. It is written for disaster recovery: every choice below was
tested on this exact hardware, and the numbers are real measurements, not
estimates. If you rebuild this server from scratch, read this before changing a
single flag.

## Hardware under test

| Component | Detail |
|---|---|
| CPU / APU | AMD Ryzen 5 PRO 5650GE (Cezanne, 6 Zen 3 cores / 12 threads) |
| iGPU | Radeon RX Vega 7, `gfx90c` (GCN5, 7 CUs, no WMMA/MFMA) |
| Memory | 64 GB dual-channel DDR4-3200 (2x32 GB) |
| OS storage | root filesystem at `/opt/llama.cpp`, models at `/opt/models` |
| Workload | Home Assistant Assist: 2–3.5k token static prefix, ~16 token user turn, JSON tool call out |

All throughput units are **tokens/second** unless stated otherwise. `pp2048` is
prefill of a 2048-token prompt, `pp16` is a short prompt, `tg32` is generation
of 32 tokens.

---

## 1. Backend choice: Vulkan, not CPU

Measured on **Qwen3.5-2B Q4_K_M**:

| Backend | pp2048 | pp16 | tg32 |
|---|---:|---:|---:|
| Vulkan (`-ngl 99`) | **411.66** | **152.89** | **31.27** |
| CPU (`-t 6`) | 187.99 | 142.78 | 29.34 |

On the earlier 4B model the Vulkan advantage on prefill was **2.34x**. On the
2B final model it is 2.19x on pp2048. Decode is close (31.3 vs 29.3) because
decode is bandwidth-bound and both paths are reading the same DDR4, but prefill
is decisively faster on the iGPU.

**Conclusion:** use Vulkan. It is a large win on prefill, which is what the long
Home Assistant system prefix exercises, and neutral-to-positive on decode.

This is also why we do not chase CUDA or full ROCm/HIP: `gfx90c` has no matrix
cores, and the Vulkan backend already saturates what the APU can do. Do not
waste time compiling HIP kernels.

---

## 2. Thread count: `-t 6`, never `-t 12`

The CPU has 6 physical cores and 12 SMT threads. Use **`-t 6`** (physical
cores only).

- On the 4B model, `-t 12` measured **~15% worse** than `-t 6`.
- For the STT workload, 12 threads was **2.2x worse** than 6.

SMT threads share the same execution resources; for a memory/FP-bound GGML
workload they add contention and cache pressure without adding throughput.
`-t 12` is a trap. Keep 6.

---

## 3. Flash attention and quantized KV cache

Final service flags: `-fa on -ctk q8_0 -ctv q8_0`.

- Flash attention (`-fa`) is roughly **neutral on speed** here.
- It is **required** for a quantized V cache. Without FA, `-ctv q8_0` aborts
  with:

  ```
  quantized V cache requires flash_attn to be enabled
  ```

- `q8_0` KV halves KV memory versus f16. At `--ctx-size 16384` this is what
  keeps the context affordable on a shared-memory APU, where the KV cache and
  the model weights compete for the same DDR4.

So: enable FA not for throughput but because it unlocks q8_0 V-cache, and the
memory saving is the real win at 16k context.

Note: the unit uses `-fa on` because that is the form accepted by the pinned
build; `-fa 1` is the equivalent used in `llama-bench`.

---

## 4. `--cache-reuse` is unsupported for Qwen3.5 (and `--np` is not a flag)

An earlier assumption — recorded in `AGENTS.md` — was that the static system
prefix should be kept resident with `--cache-reuse 256`. **That assumption was
wrong for Qwen3.5 and the flag must not be added.**

Mechanism, end to end:

1. Qwen3.5 uses **MROPE** (multi-resolution rotary position embedding), so
   `n_pos_per_embd()` returns **4**, not 1.
2. llama.cpp’s KV-cache shifting is only valid when
   `llama_memory_can_shift()` is true.
3. With `n_pos_per_embd() > 1`, `llama_memory_can_shift()` returns **false**.
4. `llama-server` then logs:

   ```
   cache_reuse is not supported by this context, it will be disabled
   ```

Passing `--cache-reuse 256` therefore does nothing except emit a warning. The
default prefix caching that llama-server does for a stable system prompt still
works; it just cannot use the shifting/`cache-reuse` mechanism.

Also note: **`--np` is not a valid long option.** The long flag is
`--parallel`. A typo of `--np 1` crashed the server during startup. Use
`--parallel 1` (or the short `-np 1`, which is valid).

`AGENTS.md` was stale on both points; this file is the corrected record.

---

## 5. `--reasoning off`

The deprecated incantation was:

```
--chat-template-kwargs '{"enable_thinking": false}'
```

The current, supported form is simply:

```
--reasoning off
```

The unit uses `--reasoning off`. This matters for latency: a reasoning model
that emits a thinking block burns tokens before the JSON tool call, and the
Home Assistant voice loop cannot afford that.

---

## 6. Model selection: Qwen3.5-2B wins on real latency

Three candidates, all Q4_K_M, same Vulkan backend and flags:

| Model | pp2048 | tg32 | HA eval latency | Notes |
|---|---:|---:|---:|---|
| Qwen3.5-4B | 162 | 67 | 14.4 t/s decode / **3237 ms** eval | slower, larger |
| Nemotron-3-Nano-4B | 170 | 73.6 | 14.8 t/s / **3727 ms** eval | 3x worse cold prefix |
| **Qwen3.5-2B** | **411** | **31.3** | **1399 ms** eval | final choice |

The 2B model has **2.3x lower end-to-end eval latency** than the 4B
(3237 / 1399 = 2.31) while scoring the **same 5/5** on the Home Assistant tool-call
eval (`fixtures/eval_ha.py`). For a voice assistant the 2B is strictly better:
accuracy is equal and the user waits far less.

### The Nemotron trap

Nemotron-3-Nano-4B looks better in `llama-bench` on decode (73.6 vs 67 t/s on
the 4B, and above the 2B’s 31.3). Its **real** latency is nonetheless the worst
of the three (3727 ms):

- It emits **more tokens** — extra arguments and a reasoning-preserving
  preamble — so a fixed `-n 32` benchmark understates its cost. Benchmarks that
  pin generation length reward verbose models unfairly.
- It cannot cache SSM state, so its cold-prefix cost is **~3x worse**. Every
  new Home Assistant session pays that cost.

**Lesson:** measure end-to-end with the real prompt and real output, not a fixed
`-n` sweep. Token count is a first-class latency variable.

---

## 7. Thermal and power: sustainable, with no headroom to spend

Measured with `scripts/thermal_sampler.sh` during 10x consecutive `pp2048`
runs:

- iGPU clock was pinned at **1900 MHz** — its **top DPM state** — for **137 of
  140 samples**.
- Peak temperature **73 °C** against a ~**95 °C** throttle point.
- Package power peaked around **40 W** (FPPT).

**Conclusion:** the iGPU is already at its maximum clock and well below its
thermal limit. This is a sustainable, not bursty, configuration. There is no
thermal or power headroom to spend, because the clock is maxed — raising power
limits or cooling cannot make it faster.

Raising the UMA frame buffer also does not help. Decode is **bandwidth-bound**:
it reads at about **37 GB/s of the 51.2 GB/s** theoretical dual-channel ceiling.
More VRAM does not add bandwidth, and the model already fits.

---

## 8. Memory: dual-channel DDR4-3200 is already optimal

Confirmed via `dmidecode`:

- **2x 32 GB** DIMMs
- populated in **P0 CHANNEL A + P0 CHANNEL B** (one per channel)
- **configured speed 3200 MT/s**

This is the correct dual-channel population and the highest supported speed.
There is nothing to gain from memory changes. Combined with the
bandwidth-bound decode finding above, the memory subsystem is the wall, and it
is already at its wall.

---

## 9. Latency breakdown of the final voice turn

Final measured pipeline for one voice turn:

| Stage | Latency |
|---|---:|
| STT (Wyoming/faster-whisper) | 273 ms |
| LLM (llama-server) | 2171 ms |
| TTS (Kokoro) | 556 ms |
| **Total** | **3004 ms** |

The LLM dominates at 2171 ms. Within that, the model emits **63 completion
tokens for a JSON payload that needs only ~20 tokens** — the template
pretty-prints arrays with newlines and indentation. That output inflation is
the remaining optimisation target (e.g. a non-pretty tool-call template or a
grammar that forbids whitespace), not the backend, threads, or memory.

Those 2171 ms are **pre-MTP**. The decode stage now runs through the model's
trained MTP head: median tool-call latency **1500 ms → 966 ms**, 1.34x greedy and
~1.17x at temperature 0.7. The flags are in the unit and the measurements,
draft-length sweep and the backend-sampling measurements are documented in
[`MTP.md`](MTP.md). The deployed unit uses `--spec-draft-n-max 2` with
`--spec-draft-backend-sampling`.

---

## 10. Service design and hardening

The system unit (`systemd/llama-server.service`) runs as a dedicated system
user:

- **User `llama`, Group `llama`** — no login shell, no home directory needed
  for normal operation.
- **`SupplementaryGroups=render`** — required. `/dev/dri/renderD128` is
  `root:render 0660`, so the service cannot open the render node without the
  `render` group. Symptom if missing: Vulkan device enumeration fails.
- **`ProtectSystem=strict`, `ProtectHome=yes`, `PrivateTmp=yes`,
  `NoNewPrivileges=yes`** — the server is read-only at runtime.
- **Explicitly NOT `PrivateDevices=yes`** — it would hide `/dev/dri` (and
  `/dev/kfd`) and break the Vulkan backend entirely.
- **`CacheDirectory=llama` plus `HOME=/var/cache/llama` and
  `MESA_SHADER_CACHE_DIR=/var/cache/llama`** — this is the Mesa RADV shader
  cache. Without a writable cache dir, Mesa tries to `mkdir($HOME)` and fails
  under `ProtectHome`, which measured **41% slower startup**: model load went
  from **0.828 s to 1.398 s**. Keep all three settings together.
- **`--slot-save-path /var/cache/llama/slots`** — enables
  `POST /slots/{id}?action=save|restore` for base-prefill slot persistence.
  The directory must be pre-created (`llama:llama`, mode `0750`) or
  llama-server throws at startup; keep it under `CacheDirectory=llama` because
  `ProtectSystem=strict` makes the rest of the filesystem read-only. A saved
  slot is ~168 MiB for a 10k-token prompt; restore takes ~66–69 ms and skips
  the prefill, not the ~35 s model weight load.

`GGML_VK_VISIBLE_DEVICES=0` pins llama.cpp to the Vega 7 iGPU.

---

## Reproducing the result

```bash
# 1. Build (pins upstream commit 9c003a9, verifies -march=znver3 and libvulkan)
./scripts/build-llama.sh

# 2. Benchmark the exact sweep (Vulkan + CPU baselines)
MODEL=/opt/models/Qwen3.5-2B-Q4_K_M.gguf ./scripts/bench.sh

# 3. Start the server, then run the accuracy/latency eval
python3 fixtures/eval_ha.py
```

Expected: 5/5 tool calls, ~1.4 s warm eval latency, ~3004 ms full voice turn.
