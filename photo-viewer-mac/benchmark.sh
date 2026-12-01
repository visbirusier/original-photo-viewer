#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
project_dir="$PWD"
build_dir="$project_dir/.build"
mkdir -p "$build_dir"
export CLANG_MODULE_CACHE_PATH="$build_dir/clang-cache"
scratch="$(mktemp -d "$build_dir/benchmark.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
workspace="$(dirname "$project_dir")"
if [[ "${1:-}" == --portraits || "${1:-}" == --browsing || "${1:-}" == --culling || "${1:-}" == --compare || "${1:-}" == --workflow ]]; then
    if [[ "$1" == --portraits ]]; then default_report=portrait; else default_report="${1#--}"; fi
    output="${3:-$build_dir/$default_report-benchmark-results.json}"
    arguments=("$1" "${2:-$build_dir/validation-raw}" "$project_dir/dist/原片快览.app/Contents/Resources/PortraitLUTs" "$scratch" "$output")
elif [[ "${1:-}" == --camera ]]; then
    python3 Tools/fixtures.py "$workspace" "$scratch/cache" "${2:-$build_dir/validation-raw}" > "$scratch/input.json"
    output="${3:-$build_dir/camera-benchmark-results.json}"
    arguments=("$scratch/input.json" "$output")
else
    python3 Tools/fixtures.py "$workspace" "$scratch/cache" > "$scratch/input.json"
    output="${1:-$build_dir/benchmark-results.json}"
    arguments=("$scratch/input.json" "$output")
fi
source_files=()
for file in Sources/*.swift; do
    if [[ "$file" != Sources/App.swift ]]; then source_files+=("$file"); fi
done
xcrun swiftc -swift-version 5 -O -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$build_dir/swift-cache" \
    "${source_files[@]}" Tools/*Benchmark.swift -o "$scratch/benchmark"
"$scratch/benchmark" "${arguments[@]}"
printf '%s\n' "$output"
