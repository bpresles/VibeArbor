#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ASSETS_DIR="$REPO_ROOT/Native/tooling-assets"
OUT_DIR="$REPO_ROOT/Native/build/ToolingRuntime"
OUT_FILE="$OUT_DIR/node26-polyfills.js"

if ! command -v bun >/dev/null 2>&1; then
  echo "error: bun is required to build ToolingRuntime assets" >&2
  exit 1
fi

if [[ ! -d "$ASSETS_DIR/node_modules" ]]; then
  echo "Installing build-time dependencies in Native/tooling-assets..."
  (cd "$ASSETS_DIR" && bun install --frozen-lockfile 2>/dev/null || bun install)
fi

echo "Building Node 26 polyfill assets..."
(cd "$ASSETS_DIR" && bun run build)

if [[ ! -s "$OUT_FILE" ]]; then
  echo "error: missing or empty tooling asset: $OUT_FILE" >&2
  exit 1
fi

chmod 0644 "$OUT_FILE"
if [[ -x "$OUT_FILE" ]]; then
  echo "error: tooling asset must NOT be executable: $OUT_FILE" >&2
  exit 1
fi

if grep -qE 'require\(["'\'']node:|\.wasm["'\'']|\.node["'\'']' "$OUT_FILE"; then
  echo "error: forbidden native or node:* reference found in $OUT_FILE" >&2
  exit 1
fi

echo "Verified ToolingRuntime asset in $OUT_DIR:"
ls -l "$OUT_FILE"
stat -f "size=%z mode=%Lp path=%N" "$OUT_FILE"
