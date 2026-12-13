# AGENTS.md

## Target Hardware & Feasibility Honesty
- Target physical devices are the owner's **iPhone 14 Pro Max** (6 GB RAM, ineligible for Apple Intelligence) and **Apple Watch Series 6** (unverified battery health/OS); never require a hardware upgrade.
- macOS `swift test` and Simulator builds do not prove real-device Watch battery endurance or Saudi/Gulf Arabic transcription accuracy. Never claim "all-day" endurance or production WER before physical-device Gate A trials succeed.

## Language & Explicit Non-Goals
- Primary language is **Saudi/Gulf Arabic** with Arabic–English code-switching; transcribe as spoken, never translate to English.
- Out of scope: cloud AI/accounts/sync/telemetry; automatic capture restart after reboot or force quit; Phone/FaceTime internal call-audio recording; autonomous Calendar/Reminders/Messages actions.
- Named speaker recognition is allowed only fully on device, with no cloud processing.

## Open Product Decisions
- Do not silently invent defaults for unresolved owner decisions:
  - `F-01`: shared-chunk deletion (audio span redaction vs. deleting/retaining the shared file; other conversations' transcripts always stay intact).
  - `R1-11`: crash-relaunch auto-resume vs. manual resume.
  - Unspecified numeric daily-duration and WER shipping thresholds.
