#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Run Scripts/people-e2e.sh on Apple Silicon with Majed, Samantha, and Daniel installed.
# First run downloads the multilingual Whisper and SpeakerKit models to the user cache.
# Subsequent runs reuse them. All generated audio and the test archive stay local.
# Includes background policy, missing models, cancellation and atomic retry checks.
PEOPLE_E2E=1 swift test --filter PeoplePipelineTests.testRealModels
