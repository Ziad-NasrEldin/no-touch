#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

python3 - "$ROOT_DIR" <<'PY'
import os
import plistlib
import re
import stat
import sys
from pathlib import Path

root = Path(sys.argv[1])
errors: list[str] = []

def check(cond: bool, msg: str) -> None:
    if not cond:
        errors.append(msg)

# 1. Retirement guards: deleted legacy unstructured prose / noise must not return
retired_paths = [
    ".agents/teamwork/orchestrator_swe2max_plan",
    "docs/spec.md",
    "docs/spec-content.json",
    "docs/spec.typ",
    "docs/spec.pdf",
    "docs/spec.pdf.png",
    "docs/page-4.png",
    "docs/page-7.png",
    "docs/crash-audit.html",
]
for rel in retired_paths:
    check(not (root / rel).exists(), f"Retired artifact returned: {rel}")

# 2. Doc-vs-code drift guard on AGENTS.md
agents_path = root / "AGENTS.md"
check(agents_path.exists(), "Missing AGENTS.md")
if agents_path.exists():
    agents_bytes = agents_path.read_bytes()
    agents_text = agents_bytes.decode("utf-8")
    max_agents_bytes = 2500
    check(
        len(agents_bytes) <= max_agents_bytes,
        f"AGENTS.md byte budget exceeded: {len(agents_bytes)} B > {max_agents_bytes} B",
    )

    # No duplicate H2 headings
    h2s = [m.group(1).strip().lower() for m in re.finditer(r"^##\s+(.+)$", agents_text, re.M)]
    seen: set[str] = set()
    for h in h2s:
        if h in seen:
            errors.append(f"Duplicate H2 heading in AGENTS.md: ## {h}")
        seen.add(h)

    # Negative assertions: retired docs / harmful stale directives must never reappear
    banned_doc_patterns = [
        (r"docs/spec\.md", "retired docs/spec.md reference"),
        (r"docs/crash-audit\.html", "retired docs/crash-audit.html reference"),
        (r"\.agents/teamwork", "retired .agents/teamwork reference"),
        (r"never write or run unit", "stale anti-test directive"),
        (r"prohibits writing or running unit", "stale anti-test directive"),
    ]
    for doc_rel in ["AGENTS.md", "README.md"]:
        doc_path = root / doc_rel
        if not doc_path.exists():
            continue
        doc_text = doc_path.read_text(encoding="utf-8")
        for pat, desc in banned_doc_patterns:
            if re.search(pat, doc_text, re.I):
                errors.append(f"{doc_rel} contains banned stale pattern ({desc}): {pat}")

        # Verify concrete backticked repo paths exist on disk
        for token in re.findall(r"`([^`\n]+)`", doc_text):
            cleaned = token.strip()
            if cleaned.startswith("./"):
                cleaned = cleaned[2:]
            # Only check tokens that look like concrete repo paths (contain '/' and no spaces/globs/flags)
            if "/" not in cleaned or any(ch in cleaned for ch in (" ", "*", "<", ">", "{", "}", "|", ":")):
                continue
            if cleaned.startswith(("http://", "https://", "/")):
                continue
            # Ignore language/slash pairs like Saudi/Gulf or Arabic/English or Calendar/Reminders/Messages
            candidate = cleaned.rstrip("/")
            first_seg = candidate.split("/", 1)[0]
            known_roots = {"Sources", "Apps", "Tests", "Scripts", "docs", ".githooks", "WatchRecorder.xcodeproj"}
            if first_seg in known_roots or candidate in {".swiftlint.yml", "Package.swift", "AGENTS.md", "README.md"}:
                check((root / candidate).exists(), f"{doc_rel} cites nonexistent repo path: `{token}`")

# 3. Hook presence & executable permissions
for hook in [".githooks/pre-commit", ".githooks/commit-msg", "Scripts/install-hooks.sh", "Scripts/verify.sh", "Scripts/check-agent-invariants.sh"]:
    p = root / hook
    check(p.exists(), f"Missing required executable script/hook: {hook}")
    if p.exists():
        mode = p.stat().st_mode
        check(bool(mode & stat.S_IXUSR), f"Not executable (+x required): {hook}")

# 4. Architecture & Xcode sync fast checks (runs in <0.1s for pre-commit)
pbxproj = (root / "WatchRecorder.xcodeproj/project.pbxproj").read_text(encoding="utf-8")
for app_dir in ["Apps/PhoneRecorderApp", "Apps/WatchRecorderApp", "Apps/RecorderWidgets", "Apps/Shared"]:
    for swift_file in sorted((root / app_dir).glob("*.swift")):
        check(
            swift_file.name in pbxproj,
            f"Unregistered App Swift file missing from project.pbxproj: {app_dir}/{swift_file.name}",
        )

entitlements = plistlib.loads((root / "Apps/PhoneRecorderApp/PhoneRecorderApp.entitlements").read_bytes())
check(
    entitlements.get("com.apple.developer.kernel.increased-memory-limit") is True,
    "PhoneRecorderApp.entitlements missing com.apple.developer.kernel.increased-memory-limit = true",
)

watch_plist = plistlib.loads((root / "Apps/WatchRecorderApp/Info.plist").read_bytes())
watch_bg = watch_plist.get("UIBackgroundModes", [])
check("audio" in watch_bg, "WatchRecorderApp/Info.plist missing audio background mode")
check("workout-processing" not in watch_bg, "WatchRecorderApp/Info.plist must not enable workout-processing")

privacy = plistlib.loads((root / "Apps/Shared/PrivacyInfo.xcprivacy").read_bytes())
check(privacy.get("NSPrivacyTracking") is not True, "PrivacyInfo.xcprivacy must never set NSPrivacyTracking = true")

if errors:
    print("FAIL: Agent invariant check failed:", file=sys.stderr)
    for err in errors:
        print(f"  - {err}", file=sys.stderr)
    sys.exit(1)

print("OK: All retirement, doc-drift, hook, entitlement, and Xcode-sync invariants passed.")
PY
