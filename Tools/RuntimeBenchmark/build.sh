#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$ROOT"
if ! xcrun metal --version >/dev/null 2>&1; then
  echo 'Metal Toolchain is required. Install it through Xcode before building this research tool.' >&2
  exit 1
fi
swift build --package-path Tools/RuntimeBenchmark --scratch-path .build/runtime-study/mlx-build \
  -c release --product MLXRuntime -j 2
BIN=$(swift build --package-path Tools/RuntimeBenchmark --scratch-path .build/runtime-study/mlx-build -c release --show-bin-path)
[ -x "$BIN/MLXRuntime" ] || exit 1
swiftc Tools/RuntimeBenchmark/ThermalState.swift -o .build/runtime-study/thermal-state
find "$BIN" -name '*.metallib' -print | head -1 | grep -q . || {
  echo 'The MLX Metal library is missing from the build products.' >&2
  exit 1
}
printf '%s\n' "$BIN/MLXRuntime"
