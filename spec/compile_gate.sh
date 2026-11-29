#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

run_crystal() {
  if [[ -n "${OTEL_COMPILE_CPUS:-}" ]]; then
    taskset -c "$OTEL_COMPILE_CPUS" nice -n 19 ionice -c3 "${CRYSTAL:-crystal}" "$@"
  else
    "${CRYSTAL:-crystal}" "$@"
  fi
}

export CRYSTAL_WORKERS=2
unset CRYSTAL_PATH
stdlib_path=$(run_crystal env CRYSTAL_PATH)
stdlib_path=${stdlib_path#lib:}
gate_dir=$(mktemp -d)
trap 'rm -rf -- "$gate_dir"' EXIT
mkdir "$gate_dir/runtime" "$gate_dir/sdk"
ln -s "$PWD" "$gate_dir/runtime/opentelemetry-instrumentation"
for shard in defined opentelemetry-api tracer db sqlite3 pool; do
  ln -s "$PWD/lib/$shard" "$gate_dir/runtime/$shard"
done
ln -s "${OTEL_COMPILE_REDIS:-$PWD/lib/redis}" "$gate_dir/runtime/redis"
for shard in opentelemetry-sdk csuuid nbchannel protobuf time-ext; do
  ln -s "$PWD/lib/$shard" "$gate_dir/sdk/$shard"
done

runtime_path="$gate_dir/runtime:$stdlib_path"
if [[ -n "${OTEL_COMPILE_EXTRA_PATH:-}" ]]; then
  runtime_path="$runtime_path:$OTEL_COMPILE_EXTRA_PATH"
fi

CRYSTAL_PATH="$runtime_path" run_crystal build --threads 2 --no-codegen --error-trace "$@" spec/compile_gate.cr
CRYSTAL_PATH="$runtime_path:$gate_dir/sdk" run_crystal build --threads 2 --no-codegen --error-trace -D otel_compile_with_sdk "$@" spec/compile_gate.cr
CRYSTAL_PATH="$runtime_path" run_crystal build --threads 2 --no-codegen --error-trace "$@" spec/compile_gate_http_request_only.cr
