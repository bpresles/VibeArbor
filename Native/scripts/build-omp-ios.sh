#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
VENDOR_ROOT="$REPO_ROOT/Native/vendor/oh-my-pi"
WASM_OUT="$VENDOR_ROOT/packages/natives/native/pi_natives.wasm32-wasip1.wasm"

if [[ ! -f "$WASM_OUT" ]]; then
  echo "Building pi_natives.wasm32-wasip1.wasm..."
  (cd "$VENDOR_ROOT" && bun --cwd=packages/natives run build:wasm --no-opt)
fi

echo "Bundling omp-ios runtime..."
bun "$REPO_ROOT/Native/omp-ios/build-omp-ios.ts"
