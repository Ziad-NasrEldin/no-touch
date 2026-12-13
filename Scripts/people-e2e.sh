#!/bin/bash
set -euo pipefail
# Run Scripts/people-e2e.sh on Apple Silicon with Majed, Samantha, and Daniel installed.
# First run downloads the multilingual Whisper and SpeakerKit models to the user cache.
# Subsequent runs reuse them. All generated audio and the test archive stay local.
# Includes background policy, missing models, cancellation and atomic retry checks.
# Optional local M4A input. Only the opt-in run prints its transcript.
if [[ $# -gt 0 ]]; then
    PEOPLE_AUDIO="$(realpath "$1")"
    export PEOPLE_AUDIO
fi
cd "$(dirname "$0")/.."
PEOPLE_E2E=1 swift test --filter PeoplePipelineTests.testRealModels
