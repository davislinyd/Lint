# Local runtime study

Research tools only: the app has no MLX dependency, setting, model migration, or new API.
The runtime candidate is llama.cpp v1.0.0's binary tag b12359; b11046 remains the control.
All downloads, model data, logs, measurements and packages belong in `.build/runtime-study/`.
Do not publish raw machine diagnostics or evaluation outputs.

## Build and models

Requires Apple silicon, Swift 6.3 or later, Xcode's Metal Toolchain, and Python 3.
The MLX package pins mlx-swift-lm 3.32.3 and mlx-swift 0.32.3; `Package.resolved` fixes transitive dependencies.
`build.sh` checks the compiler and builds the Metal resources. It never installs system components.

```sh
sh Tools/RuntimeBenchmark/build.sh
python3 Tools/RuntimeBenchmark/fetch-models.py all
LINT_BENCH_EXPORT="$PWD/.build/runtime-study/requests.json" swift test --filter RuntimeBenchmarkExportTests
LINT_LLAMA_MANIFEST="$PWD/Tools/RuntimeBenchmark/llama-b12359.json" \
  Scripts/fetch-llama-runtime.sh --arch arm64 --out "$PWD/.build/runtime-study/b12359/arm64"
```

The frozen `llama-b11046.json` manifest stages the control the same way, into its own directory.
Do not rely on the app packager's shared staging directory for future benchmark controls.

`models.json` pins revisions, sizes and SHA-256 for every required GGUF/MLX file, including tokenizers
and templates. The MLX executable loads local files only. GGUF and MLX weights are separate;
the Gemma GGUF is QAT Q4_0 and the MLX conversion is affine 4-bit, so this compares deployment
configurations, not engine performance in isolation. E4B uses `VLMModelFactory` with text-only input.
The harness re-verifies model files before each run. Loading measurements therefore mean a fresh
process with an uncontrolled, usually warm filesystem cache; they are not cold-disk benchmarks.

## Run

Use an independently staged runtime and one model process at a time. Do not compile or download
while taking timing or memory measurements. Close competing model servers first.

```sh
python3 Tools/RuntimeBenchmark/benchmark.py --backend llama \
  --runtime .build/runtime-study/b12359/arm64/llama-server \
  --model .build/runtime-study/models/gguf-e4b/gemma-4-E4B_q4_0-it.gguf \
  --model-kind vlm --label b12359-e4b --phase latency \
  --output .build/runtime-study/results/b12359-e4b-latency
```

For MLX, set `--backend mlx`, point `--runtime` at the built `MLXRuntime`, and `--model` at a
verified MLX directory. Use `--model-kind llm` for Qwen and `vlm` for E4B.

- `latency`: first request, then 20 interleaved repetitions each of short/paragraph/long input;
  p50/p95 first content and complete answer. Prompts come from LintCore, not copies in Python.
- `quality`: all writing fixtures at temperature 0, then three runs at 0.3, with the actual
  `WritingPipeline` and output checks. Non-empty stream content is timed by the existing eval runner.
- `soak`: 100 consecutive requests after warmup; retain the memory time series.
- `compat`: authentication/CORS/model alias, non-streaming completion (llama), cancellation followed
  by another request, idle sleep without waking on `/props`, and reload. Use `--idle 8` for this phase.
  MLX exercises explicit unload/reload instead of claiming to implement llama-server's idle policy.
- `stop-loading`: send SIGTERM 150 ms after starting its own process; require it to be alive before
  readiness and to exit within five seconds. This tests startup termination, not a full App source switch.

For batch tuning, use `--batch 256 --ubatch 128`, the control `512/256`, and `512/512`.
Keep context 8192, q8_0/8-bit KV, single generation, lazy mode and the 128 MiB prompt-cache cap fixed.
MLX uses fresh sessions and a 128 MiB allocator cache cap; this is not equivalent to llama's prompt cache.
This PoC clears session state and the allocator cache after each answer. It does not implement
cross-request prefix caching; results must not be presented as MLX's maximum attainable performance.
Temperature/top-k/top-p/min-p match llama's defaults. No speculative decoding is enabled.

The harness creates a random llama key through stdin, binds only to `127.0.0.1`, removes inherited
llama option variables, and only stops the process it launched. Keys are not arguments or results.
It holds an idle-sleep assertion only for the benchmark process's lifetime. Timing runs with a
wall-clock/monotonic gap of 2 seconds or more are invalid; explicit system sleep is not blocked.
MLX has no listening socket; its JSON-lines protocol supports generate/cancel/stats/unload/load,
rejects concurrent generation, and checks the 8192-token context before generation.

Memory sampling records Darwin `phys_footprint`, system wired/compressed memory, reclaimable pages
and swap separately, plus the accelerator's in-use/allocated/driver memory counters. Only numeric
memory counters are retained from IORegistry. MLX also reports its allocator. Do not sum these overlapping counters or use
RSS alone. Background activity and an already-swapping machine limit causal attribution.
Dedicated runs capture the system/GPU baseline before starting the model process.
The small Foundation sampler built by `build.sh` also records thermal state. Compare runs in
matching thermal states; do not interpret thermal throttling as an engine regression.
The monitor terminates its own model if its footprint exceeds 8 GiB, or reclaimable pages fall
below 512 MiB while swap grows by more than 512 MiB. A stopped/incomplete run fails acceptance.

## Acceptance

- b12359: no new major functional/quality failures; p95 completion and peak memory each within
  10% of the matched b11046 control. Report process footprint and incremental system wired memory.
- MLX: at least 20% lower p95 completion latency **or** 25% lower peak memory than the tuned b12359
  configuration; the other metric must stay within 10%, with no additional major meaning/grammar errors.
- Check automated failures by case and read changed answers. Fewer failed checks alone is not proof
  of preserved meaning. Keep statistical/runtime uncertainty explicit and do not promote inconclusive results.
- Source-switching and owned-process lifecycle tests remain required. The PoC does not
  replace those application features. Formal MLX integration is a separate milestone.

Normal `swift test` stays offline and model-free. No app version bump or DMG is part of this study.
Generate `.build/runtime-study/REPORT.md` with `python3 Tools/RuntimeBenchmark/summarize.py`.
Keep the final adoption decision in `.build/runtime-study/DECISION.md` and manual quality review in
`QUALITY_REVIEW.md`; the summarizer preserves those files.

The managed provider sends `Connection: close` to llama-server. Upstream
[#29680](https://github.com/ggml-org/llama.cpp/issues/29680) and the pinned server source show that
the SSE handler advertises keep-alive, then returns cancellation after the final chunk and closes
the socket. Pooled clients can reuse it before that close arrives. The workaround opens a fresh
loopback connection for each request.
