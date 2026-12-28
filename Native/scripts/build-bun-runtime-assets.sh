#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ASSETS_DIR="$REPO_ROOT/Native/bun-runtime-assets"
OUT_DIR="$REPO_ROOT/Native/build/BunRuntime"

if ! command -v bun >/dev/null 2>&1; then
  echo "error: bun is required to build BunRuntime assets" >&2
  exit 1
fi

echo "Installing build-time dependencies in Native/bun-runtime-assets..."
(cd "$ASSETS_DIR" && bun install --frozen-lockfile 2>/dev/null || bun install)

echo "Building pure-JS BunRuntime assets..."
bun "$ASSETS_DIR/build-assets.ts"

for asset in tailwind-v4-compiler.js tailwind-v3-compiler.js vite-client.js; do
  asset_path="$OUT_DIR/$asset"
  if [[ ! -s "$asset_path" ]]; then
    echo "error: missing or empty runtime asset: $asset_path" >&2
    exit 1
  fi
  if grep -qE '@tailwindcss/oxide|\.wasm["'\'']|\.node["'\'']|require\(["'\''](node:)?(fs|child_process)["'\'']\)' "$asset_path"; then
    echo "error: forbidden native or Node runtime reference found in $asset" >&2
    exit 1
  fi
done

echo "Verified BunRuntime assets in $OUT_DIR:"
ls -lh "$OUT_DIR/tailwind-v4-compiler.js" "$OUT_DIR/tailwind-v3-compiler.js" "$OUT_DIR/vite-client.js"
