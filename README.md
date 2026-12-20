# ha-voice-llama-server

Disaster-recovery package for the llama.cpp inference server that backs a
remote **Home Assistant Assist** voice pipeline on this host. Everything needed
to rebuild the server from a bare machine is here: the build script, the
systemd unit, benchmark and thermal scripts, the Home Assistant tool-call
fixture, and the measured tuning rationale.

**Start with [`docs/TUNING.md`](docs/TUNING.md)** — it explains every flag and
records the numbers behind it.

## Target hardware

| Component | Detail |
|---|---|
| CPU / APU | AMD Ryzen 5 PRO 5650GE (Cezanne, 6C/12T Zen 3) |
| iGPU | Radeon RX Vega 7, `gfx90c` (GCN5, 7 CUs) |
| Memory | 64 GB dual-channel DDR4-3200 |
| Model | Qwen3.5-2B-MTP Q4_K_M |
| Backend | Vulkan (`-ngl 99`), CPU kernels `-march=znver3` |

The server listens on `0.0.0.0:8090`; Home Assistant on a separate LAN host
connects over HTTP.

## Service flags

```
llama-server
  -m /opt/models/Qwen3.5-2B-MTP-Q4_K_M.gguf
  --alias home-assistant
  --host 0.0.0.0 --port 8090
  --ctx-size 16384 --parallel 1
  --slot-save-path /var/cache/llama/slots
  -fa on -ctk q8_0 -ctv q8_0
  --jinja --metrics --reasoning off
  --spec-type draft-mtp
  -md /opt/models/Qwen3.5-2B-MTP-Q4_K_M.gguf
  --spec-draft-n-max 2
  --spec-draft-backend-sampling
  -t 6 -ngl 99
```

Why these exact values (Vulkan over CPU, `-t 6` not `-t 12`, q8_0 KV requiring
flash attention, and why `--cache-reuse` is deliberately absent) is documented
in [`docs/TUNING.md`](docs/TUNING.md).

### MTP speculative decoding

Decode runs through the model's trained MTP head: **1.34x** greedy, **~1.17x** at
Home Assistant's temperature 0.7, and median tool-call latency **1,500 ms →
966 ms** with unchanged accuracy.

Two parts are mandatory and neither is optional machinery you can skip:

- **The MTP GGUF** (`Qwen3.5-2B-MTP-Q4_K_M.gguf`, 25 blocks, 4 `nextn` tensors).
  The plain `Qwen3.5-2B-Q4_K_M.gguf` has **0 nextn tensors**, so `draft-mtp` has
  nothing to draft with.
- **MTP flags.** Early `llama-cli` tg32 measurements at `n_max=3` showed
  backend sampling costing ~17% (25.71 vs 41.35 t/s). The deployed unit now
  uses `--spec-draft-n-max 2` with `--spec-draft-backend-sampling`; see
  [`docs/MTP.md`](docs/MTP.md) for the original measurements.

Do not raise `--spec-draft-n-max` above 3: 6 measures **0.84x** (slower than
baseline). Full sweep, the losing classic 0.8B draft result, and the
transfer/eval evidence are in [`docs/MTP.md`](docs/MTP.md).

## Build

Prerequisites: `cmake`, `ninja`, `glslc` (from `glslang-tools`), `git`, and a
llama.cpp checkout.

```bash
git clone https://github.com/ggml-org/llama.cpp /opt/llama.cpp
cd /opt/llama.cpp && git checkout 9c003a9

# Build with defaults (SRC=/opt/llama.cpp, BUILD=/opt/llama.cpp/build-vk)
./scripts/build-llama.sh
```

The script pins commit `9c003a9`, configures Release + `GGML_NATIVE=OFF` +
`GGML_VULKAN=ON` + `-march=znver3`, builds `llama-bench llama-server
llama-cli`, then **fails loudly** unless `build.ninja` contains `-march=znver3`
and `ldd` shows `libvulkan`.

Override with environment variables if your paths differ:

```bash
SRC=~/src/llama.cpp BUILD=~/build/llama-vk JOBS=6 ./scripts/build-llama.sh
```

## Install the systemd unit

```bash
sudo cp systemd/llama-server.service /etc/systemd/system/llama-server.service
sudo systemctl daemon-reload
sudo systemctl enable --now llama-server.service
sudo systemctl status llama-server.service
```

This unit is the **target MTP configuration** (`Qwen3.5-2B-MTP-Q4_K_M.gguf` plus
the spec flags). The unit currently installed in `/etc` still points at the
non-MTP model until this copy is applied; see [`docs/MTP.md`](docs/MTP.md) for
what changes and how to verify it afterwards.

The slot save directory must exist before the service starts (llama-server
throws if `--slot-save-path` is missing). It lives under the unit's
`CacheDirectory=llama` (`/var/cache/llama`, writable despite
`ProtectSystem=strict`; ~168 MiB per 10k-token slot):

```bash
sudo install -d -o llama -g llama -m 0750 /var/cache/llama/slots
```

The unit runs as a dedicated system user `llama`. Create it if missing:

```bash
sudo useradd --system --no-create-home --shell /usr/sbin/nologin llama
```

**The `render` group is mandatory.** `/dev/dri/renderD128` is `root:render`
mode `0660`, so the service cannot use the Vulkan device without it
(`SupplementaryGroups=render` is already in the unit):

```bash
sudo usermod -aG render llama
```

Do **not** add `PrivateDevices=yes`; it hides `/dev/dri` and breaks Vulkan. The
unit intentionally sets `CacheDirectory=llama` with `HOME` and
`MESA_SHADER_CACHE_DIR` pointing at it — removing those makes Mesa startup
41% slower.

A rootless per-user variant is in
[`systemd/llama-server.service.user.example`](systemd/llama-server.service.user.example)
(`systemctl --user`).

## Benchmark

```bash
MODEL=/opt/models/Qwen3.5-2B-Q4_K_M.gguf ./scripts/bench.sh
```

Runs the exact sweep: Vulkan `pp2048` (q8_0 KV, FA), Vulkan `pp16/tg32`, and
CPU `-ngl 0 -t 6` baselines. Stop `llama-server` first for comparable numbers.

Thermal/power sampling:

```bash
./scripts/thermal_sampler.sh 120 1 /tmp/thermal.csv
```

## Run the eval

With the server running on `127.0.0.1:8090`:

```bash
python3 fixtures/eval_ha.py
```

It warms the static prefix, then checks 8 Home Assistant utterances against
expected tool calls and reports accuracy and average warm latency.
`fixtures/ha_prompt.json` is the full base payload (system prompt, entity list,
and tool schemas).

**The eval scores 7/8 on its own.** The remaining case is reachable only with
the recommended instruction prompt, documented (with the verbatim text) in
[`docs/HA-INSTRUCTIONS.md`](docs/HA-INSTRUCTIONS.md).

## Home Assistant instructions (required for 8/8)

The conversation agent must have the instruction block from
[`docs/HA-INSTRUCTIONS.md`](docs/HA-INSTRUCTIONS.md) pasted into Home
Assistant's **LLM instructions** field. Without it the model emits
`HassLightSet` with a single entity name for area commands — the behaviour that
caused the original 8-call tool loop — and the eval scores **7/8**. With the
prompt it scores **8/8**, stable across two runs.

Note that `fixtures/ha_prompt.json` snapshots HA's *default* prompt and does not
contain this block, so a passing eval without it is not evidence of production
quality.

## Layout

```
.
├── README.md
├── .gitignore
├── systemd/
│   ├── llama-server.service              # system unit (target MTP config)
│   └── llama-server.service.user.example # rootless user unit
├── scripts/
│   ├── build-llama.sh                    # reproducible znver3 + Vulkan build
│   ├── thermal_sampler.sh                # APU temp/clock/power CSV sampler
│   └── bench.sh                          # exact llama-bench sweep
├── fixtures/
│   ├── ha_prompt.json                    # HA system prompt + tool schemas
│   └── eval_ha.py                        # tool-call accuracy + latency eval
├── docs/
│   ├── HA-INSTRUCTIONS.md                # required HA LLM instruction prompt
│   ├── MTP.md                            # speculative decoding results and flags
│   └── TUNING.md                         # measured findings and reasoning
```
