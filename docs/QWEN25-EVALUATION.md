# Qwen2.5 (7B, 1.5B) and Qwen3-4B-Instruct-2507 for Proofread: evaluated, not adopted

On 2026-09-29 Lint measured whether Qwen2.5-7B-Instruct and Qwen2.5-1.5B-Instruct (and, for comparison,
Qwen3-4B-Instruct-2507, already an optional catalog entry) could replace Gemma 4 E4B for **Proofread with
the tone kept**. The question came from a suggested stack: Qwen2.5 at 7B, 3B or 1.5B, no Qwen3, on the
argument that models of 7B and below are saturated for grammar correction.
**Result: not adopted.** No candidate met the gate for replacing the default or for a lightweight tier.
Gemma 4 E4B stays the default, and nothing was added to the app or the model catalog.

Qwen2.5-7B was Lint's first default (Q4_K_M, 4.68 GB) and was replaced on 2026-09-21 by Gemma 4 12B after
a manual 8-case A/B; this page is the first measurement of it on the current fixtures.

## Setup

Fixtures: `WritingEvalFixtures.json` version 6, 108 cases (the 86 `mustFix` pieces are in the
proofread/preserve cases; 19 texts are already correct; 5 are mixed Chinese-English; 14 are
English-to-Chinese translations). Every model was served by the app's own `llama-server` (bundled b11046) with the app's
arguments (`LlamaServerLaunchPlan.tuningArguments`, default `ModelRuntimeProfile`), the app's English
prompts (`english-11`, the local-model variant, written for Gemma), temperature 0.3, no guard. Two runs
each. Hardware: MacBook Pro M1 Pro, 16 GB, macOS 27.

Models, from the Hugging Face API at the pinned revision (sizes and SHA-256 checked after download):

| Model | File | Bytes | License |
|---|---|---|---|
| Qwen2.5-7B-Instruct | `Qwen/Qwen2.5-7B-Instruct-GGUF` @ `bb5d59e`, `qwen2.5-7b-instruct-q4_k_m-0000{1,2}-of-00002.gguf` | 3,993,201,344 + 689,872,288 | Apache-2.0 |
| Qwen2.5-1.5B-Instruct | `Qwen/Qwen2.5-1.5B-Instruct-GGUF` @ `91cad51`, `qwen2.5-1.5b-instruct-q4_k_m.gguf` | 1,117,320,736 | Apache-2.0 |
| Qwen3-4B-Instruct-2507 | `unsloth/Qwen3-4B-Instruct-2507-GGUF` @ `a06e946`, `Qwen3-4B-Instruct-2507-Q4_K_M.gguf` | 2,497,281,120 | Apache-2.0 |

Qwen2.5-3B-Instruct was **not measured**: its license is `qwen-research`, not Apache-2.0, so it could not be
added to the catalog as it is.

## Results

| | Gemma 4 E4B | Qwen3-4B-Instruct-2507 | Qwen2.5-7B | Qwen2.5-1.5B |
|---|---|---|---|---|
| Errors left, proofread/preserve (of 86 pieces), 2 runs | **3, 3** | 9, 9 | 6, 8 | 15, 17 |
| Already-correct texts changed (of 19) | 3, 3 | 3, 3 | **1, 1** | 3, 2 |
| Protected literals lost | **4, 4** | 7, 8 | 8, 7 | 7, 8 |
| Mixed Chinese-English cases that fail the language check (of 5) | **1, 1** | 5, 5 | 5, 5 | 5, 5 |
| Simplified characters / mainland terms | 0 / 0 | 0 / 0 | 0 / 1–2 | 1 / 2–3 |
| Warm latency, median / p90 | 0.88–0.95 / 1.75–2.01 s | 0.55 / 1.1 s | 0.92 / 1.7–1.9 s | 0.27 / 0.48 s |
| File on disk | 5.15 GB | 2.50 GB | 4.68 GB | 1.12 GB |
| System wired memory added while loaded | +4.9 GiB | +2.6 GiB | +4.2 GiB | +1.1 GiB |
| Process RSS | 2.86 GB | 2.86 GB | 4.34 GB | 1.23 GB |

The E4B rows are in line with the 3–4 errors left recorded in APPLE-INTELLIGENCE.md and
GEC-T5-EVALUATION.md, so the setup is comparable. Memory is the system-wide "Pages wired down" delta
before and after a 30-case run, one measurement per model; `phys_footprint` does not include the
GPU-resident weights, so it is not used. These wired figures are not comparable with the earlier 3.3 GB
one for E4B (different method and tuning); compare the columns of this table with each other only.

Gate, fixed before the run: replacing the default needs at most about 5 errors left, at most 3 of 19
correct texts changed, no more literals lost than E4B and no language drift; a lightweight tier needs at
most 10 left (the T5 page's gate), the same language and literal rules, and at most 2.5 GB of memory.

- **Replace the default:** none. Qwen2.5-7B leaves 6–8, every Qwen fails the language check on all five
  mixed cases and loses about twice as many literals.
- **Lightweight tier:** none. Qwen2.5-1.5B leaves 15–17. Qwen3-4B-Instruct-2507 leaves 9 but fails the language
  check and needs 2.6 GiB. Apple Intelligence (19 of 92 left, no download) remains the low-memory option.

## Where the Qwen models lose

- **Mixed Chinese-English text is translated.** Lint edits English only and leaves the Chinese as written.
  All three Qwen models turned the whole sentence into English:
  `這個 bug 會讓 app crashed，我明天在 fix 它。` → `This bug will cause the app to crash, and I will fix it tomorrow.`
  Qwen2.5-1.5B answered another one in Simplified Chinese (`客户说报告缺失两页…`). E4B fails the language
  check on 1 of the 5 (`mix-02`, where it translated the Chinese tail into English), and it is not clean
  either: in `mix-01` it turned the English `fix` into 修復. Mixed text is unsolved for every model tested.
- **Literals are rewritten.** `10/10` became `October 10` in all three (`email-02`). Qwen2.5-7B changed
  `macOS 27` to `macOS 13` in one of two runs (`keep-product-02`).
- **Pure English is close to E4B for the two larger models.** On the 24 `english-natural` and
  `english-holdout` cases Qwen2.5-7B and Qwen3-4B differ from E4B in only a few: 7B fixed
  `server is normal` (E4B did not), and left `I am agree`, `feedbacks` and `The build is failing`; Qwen3 left
  `was very busy these days`. Qwen2.5-7B also dropped `you` from `explain you the details`.
  One checker false positive: 7B's `in last Friday's meeting` is a good fix that the `in last Friday`
  substring counts as left, so its real count is 5–7, not 6–8.

## What is not known

- **Prompt.** All models got the prompt written and tuned for Gemma. A prompt written for Qwen might fix the
  mixed-text failures; that was not tried, and it would need a per-model prompt in `EnglishPromptReader`.
- **Reminders and the app path.** `LINT_EVAL_REMINDERS=en` and an in-app run were skipped, because no
  candidate passed the gate.
- **Two runs, one reviewer.** Temperature 0.3 makes runs differ by a piece or two; the manual reading was
  done by one reviewer (Claude, the assistant that ran the evaluation).
- **`--reasoning off`.** Qwen2.5 has no thinking mode. With the flag and without it, temperature 0, 7 of 7
  answers were identical on 1.5B; the flag is harmless there, and it is what the advanced `-hf` setting
  (`ModelRuntimeProfile.unknownModel`) would pass.

## Decision

1. Not the default: 6–8 errors left against 3, more literals lost, and mixed text translated.
2. Not an optional catalog entry. Qwen3-4B-Instruct-2507 is already one; this run does not change that.
3. The one lever that could change this is a Qwen-specific prompt for mixed text. Try it before proposing a
   Qwen model again.

## Reproducing

```sh
# a candidate server with the app's arguments, port 8099 (bundled runtime from a built Lint.app)
llama-server -m <model.gguf> --host 127.0.0.1 --port 8099 --jinja --no-skip-chat-parsing -ngl 99 -fa on \
  -c 3072 -np 1 -t 6 -ctk q8_0 -ctv q8_0 -b 512 -ub 256 --lazy-mode on --cache-ram 128 --reasoning off
LINT_EVAL=1 LINT_EVAL_ENGINE=llama LINT_EVAL_LABEL=<name>-r1 LINT_EVAL_URL=http://127.0.0.1:8099/v1 \
  swift test --filter WritingEvalRunTests
LINT_EVAL_COMPARE=1 swift test --filter WritingEvalReportTests   # .build/eval/comparison.md
```

Find the server's process with `lsof -nP -iTCP:8099 -sTCP:LISTEN -t`, not `pgrep -f "--port 8099"`: the
latter also matches a shell whose command line contains the text, and gave a wrong memory figure once.
With 16 GB and swap near full, watch `memory_pressure -Q` and stop the candidate below 10% free.
