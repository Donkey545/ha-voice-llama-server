# MTP speculative decoding — measured results

**Status: validated on this host, deployed configuration.** This document records
the MTP (multi-token prediction) result for Qwen3.5-2B on the Vega 7 (`gfx90c`)
iGPU: what MTP needs from the model file, the one flag that decides whether the
gain exists at all, the draft-length sweep, and the real effect on Home Assistant
tool-call latency.

Headline: **1.34x decode (greedy), ~1.17x at temperature 0.7**, median tool-call
latency **1,500 ms → 966 ms**, with no change in tool-call accuracy.

---

## 1. Mechanism: a single trained MTP head

`qwen35` (like DeepSeek-style MTP) can carry one trained MTP head beyond the
main transformer stack. In GGUF that head appears as:

- `qwen35.nextn_predict_layers` (a.k.a. `n_layer_nextn`) — usually `1`;
- a 25th block whose tensors are named `blk.N.nextn.*`.

The four tensors in the head are:

```
blk.24.nextn.eh_proj.weight
blk.24.nextn.enorm.weight
blk.24.nextn.hnorm.weight
blk.24.nextn.shared_head_norm.weight
```

The head shares the target model's embedding and output head (`shared_head`), so
it costs a small fraction of a full extra layer.

### The previously deployed GGUF cannot do MTP

Verified by reading the GGUF metadata directly:

| Metric | `Qwen3.5-2B-Q4_K_M.gguf` (old) | `Qwen3.5-2B-MTP-Q4_K_M.gguf` (new) |
|---|---:|---:|
| blocks with tensors | **24** (0–23) | **25** (0–24) |
| `nextn_predict_layers` | absent | **1** |
| `blk.*.nextn.*` tensors | **0** | **4** |

The old file has **zero nextn tensors**, so `--spec-type draft-mtp` has no head
to draft with. MTP is not a flag you can add to the deployed model — the **MTP
build is required**, and that means a model swap.

## 2. Tokenizer compatibility

Speculative decoding verifies drafts against the target vocabulary, so the draft
must share the tokenizer exactly. The three Qwen3.5 GGUF files on this host
(`0.8B`, `2B`, `2B-MTP`) were compared field by field:

| Field | Value (identical in all three) |
|---|---|
| `tokenizer.ggml.tokens` | **248,320** |
| `tokenizer.ggml.merges` | **247,587 entries, byte-identical** |
| `tokenizer.ggml.model` | `gpt2` |
| `tokenizer.ggml.pre` | `qwen35` |
| `tokenizer.ggml.eos_token_id` | **248,046** |

The merges list matching byte-for-byte is stronger than matching token counts: it
means token IDs cannot drift between the files. No retokenisation or vocabulary
remap is needed when swapping in the MTP build.

## 3. The critical flag: `--no-spec-draft-backend-sampling`

This is the single most important finding, and it is easy to get wrong because
the default is the slow path.

| Sampling for draft tokens | tg32 at `n_max=3` |
|---|---:|
| default (`--spec-draft-backend-sampling`) | **25.71 t/s** |
| `--no-spec-draft-backend-sampling` | **41.35 t/s** |

**~17% slower than no speculation at all** with the default, versus **+34%** with
it disabled. `--spec-draft-sampling greedy` is equivalent.

Why: with backend sampling the server samples draft candidates on the host
between draft and verification passes. On a 7-CU part the draft forward pass is
cheap; **host-side sampling is the bottleneck**, not the GPU. Every extra round
trip through the sampler can cost more than the tokens it saves.

For these `n_max=3` tg32 measurements, `--no-spec-draft-backend-sampling` was
required. The deployed service later switched to `n_max=2` with backend
sampling enabled after eval_ha.py validation (8/8, ~980 ms average warm).

The measurements above were taken at `n_max=3` with backend sampling disabled.
The service unit currently runs `n_max=2` with backend sampling enabled:

```
--spec-type draft-mtp \
-md /opt/models/Qwen3.5-2B-MTP-Q4_K_M.gguf \
--spec-draft-n-max 2 \
--spec-draft-backend-sampling
```

## 4. Draft-length sweep

`llama-bench`-style `tg32`, Vulkan, `-fa on`, q8_0 KV, `-t 6 -ngl 99`,
backend sampling disabled. Baseline (no speculation) is **30.92 t/s**.

| `--spec-draft-n-max` | t/s | vs baseline | Acceptance |
|---:|---:|---:|---:|
| — (baseline) | 30.92 | 1.00x | — |
| 1 | 39.54 | **1.28x** | 0.875 |
| 2 | 39.04 | 1.26x | 0.720 |
| **3** | **41.35** | **1.34x** | **0.778** |
| 4 | 35.25 | 1.14x | 0.719 |
| 6 | 26.09 | 0.84x | 0.500 |
| 8 | 21.45 | 0.69x | 0.462 |

Two things to read from this table:

- **The peak is flat and wide, 1–3.** `n_max=1` already captures 1.28x, which
  means the win comes from *any* verified parallel token, not from long drafts.
- **The cliff is at 6, not at some far end.** At `n_max=6` acceptance collapses
  to 0.500 and the result is *worse than no speculation* (0.84x). A rejected
  draft slot is not free — it is wasted verification work. Do not raise `n_max`
  "because it is a bigger number"; **6 and above lose**.

`n_max=3` was the best measured throughput in this sweep (backend sampling
disabled); the deployed unit uses `n_max=2` with `--spec-draft-backend-sampling`
(8/8 in `fixtures/eval_ha.py`, ~980 ms average warm latency).

## 5. Classic draft-model speculation loses

The natural alternative is a small draft model — Qwen3.5-0.8B shares the
tokenizer exactly (§2), so it is *technically* a valid speculative drafter.
Measured across every draft length, it **loses**:

- Best result: **26.54 t/s = 0.86x** — slower than plain decode.
- Acceptance was high throughout, **0.88–1.00**, so this is not a
  tokenizer/prediction problem. The draft model predicts well.

The problem is arithmetic on this hardware: a separate draft pass reads its own
weights and runs its own forward pass **for every drafted token**, and on 7 CUs
that costs nearly as much as verifying the target. Two models' worth of traffic
over the same DDR4 for a token the target has to verify anyway is a net loss.

MTP avoids this because the head shares the target's embedding and output
projection and runs inside the same pass structure — it adds computation, not a
second model's memory traffic. **Use `draft-mtp`; do not use a separate 0.8B
drafter.**

## 6. `ngram-*` speculation is not usable

`--spec-type ngram-simple`, `ngram-map-k`, `ngram-mod`, `ngram-cache` and
friends were swept and produced **bimodal, unstable** results — sometimes a large
apparent speedup, sometimes much slower, with no reproducible relation to draft
length. They are not a latency win for a workload whose output is a fresh JSON
tool call (little literal repetition to exploit), and the variance alone makes
them unusable for a voice assistant. **Do not use them.**

## 7. Temperature scaling: greedy gain is the ceiling

The 1.34x above is measured **greedily**. Home Assistant runs at temperature
**0.7**, where draft acceptance drops (a sampled draft disagrees with a sampled
target more often), so part of each draft window is thrown away:

- Greedy: **1.34x**.
- At temperature 0.7: **~1.17x**.

The gain scales with acceptance — it is not a fixed constant. Nothing about the
configuration changes; just expect roughly half the greedy number in production.

## 8. Real measured effect on Home Assistant

End-to-end through `fixtures/eval_ha.py`-style tool calls, warm prefix,
temperature 0.7:

- **Median tool-call latency: 1,500 ms → 966 ms.**
- Positional acceptance: **92.0% overall** — **95.7% / 91.8% / 88.5%** for
  positions 1 / 2 / 3.

Position 3 has the lowest acceptance, consistent with `n_max=3` being the right
cut-off: the fourth slot would be rejected more often than accepted, which is
exactly the `n_max=4` regression in §4.

## 9. Accuracy parity

The model swap is behaviour-neutral for the Home Assistant workload:

- **7/8** with the fixture's default prompt — the same single loft failure as the
  non-MTP model, i.e. no regression introduced by MTP.
- **8/8** with the recommended HA instruction prompt
  ([`HA-INSTRUCTIONS.md`](HA-INSTRUCTIONS.md)).
- Tool-call `arguments` strings are **byte-identical** to the non-MTP model.

Speculative decoding is lossless by construction (drafts are verified against the
target distribution), so this is confirmation rather than a surprise — but it was
measured, not assumed.

## 10. Memory cost

- **+~1.2 GB VRAM** versus the non-MTP model.
- **~3.5 GB resident total** with `-m` and `-md` pointing at the **same** file.

Because the draft model is the target file itself, the weight pages are shared;
only the extra MTP head block and its buffers are genuinely additional. This
matters on a shared-memory APU where VRAM is system RAM: a separate 0.8B drafter
would have added a second model's worth of duplicated weights.

---

## Reproducing the measurement

```bash
# Greedy sweep (stop llama-server first; llama-cli wants the GPU to itself)
# NOTE: llama-bench in this build has no --spec-* flags; use llama-cli, which
# prints eval time and t/s on exit.
for n in 1 2 3 4 6 8; do
  echo "n_max=$n"
  /opt/llama.cpp/build-vk/bin/llama-cli \
    -m /opt/models/Qwen3.5-2B-MTP-Q4_K_M.gguf \
    --spec-type draft-mtp \
    -md /opt/models/Qwen3.5-2B-MTP-Q4_K_M.gguf \
    --spec-draft-n-max "$n" \
    --no-spec-draft-backend-sampling \
    -fa on -ctk q8_0 -ctv q8_0 -ngl 99 -t 6 \
    -n 32 -st -p "Turn off the office lights." 2>&1 | tail -5
done
```

Compare against the same command without the spec flags for the baseline, and
against `--spec-type draft-simple -md /opt/models/Qwen3.5-0.8B-Q4_K_M.gguf` for
the losing classic-draft case.

For this `n_max=3` sweep, include `--no-spec-draft-backend-sampling`. Omitting
it produces numbers **below** the no-speculation baseline and makes MTP look
worthless. (The current deployed unit uses `n_max=2` with backend sampling
enabled — see §3.)
