#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

chmod +x .githooks/pre-commit .githooks/commit-msg Scripts/verify.sh Scripts/check-agent-invariants.sh Scripts/install-hooks.sh
git config core.hooksPath .githooks
echo "Installed tracked Git hooks via core.hooksPath=.githooks"
