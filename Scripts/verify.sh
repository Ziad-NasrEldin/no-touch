#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "==> [1/3] Agent invariant, retirement, doc-drift & hook checks"
"$ROOT_DIR/Scripts/check-agent-invariants.sh"

echo "==> [2/3] SwiftLint architectural & safety checks"
if command -v swiftlint >/dev/null 2>&1; then
  swiftlint lint --strict --config "$ROOT_DIR/.swiftlint.yml"
else
  echo "ERROR: swiftlint not found on PATH (install via: brew install swiftlint)" >&2
  exit 1
fi

echo "==> [3/3] Swift test suite (contracts, capture, transfer, storage, AI, lint & hook contracts)"
swift test

echo "==> All verification checks passed."
