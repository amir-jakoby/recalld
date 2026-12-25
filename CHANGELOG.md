# Changelog

All notable changes to `recalld` will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.1.0] - 2026-12-25

### Added
- **Pure Swift 6.4 local visual & audio memory engine** for macOS 27+ on Apple Silicon with no first-party network code, verified zero-network CLI/MCP helper, disabled ONNX telemetry, and local-only `.noindex` storage.
- **Instant AppKit Recall HUD (`⌥⇧Space`)** with 120 Hz trackpad scrubbing, cursor-anchored image zoom (`1×–6×`), full-screen mode, Preview-style bidirectional English + Hebrew ("Hebrish") Live Text selection, and click-to-switch dual-window call view (`Both` / `My Screen` / `Call Window` + floating PiP).
- **Hardware HEVC capture & 3-tier bilingual extraction:** Active-display `SCStream` + background meeting window capture (`Zoom`, `Microsoft Teams`, `Slack`, `Google Meet`, `FaceTime`), fragmented `.mov` GOP-30 recording, `thumbs.db` preview cache, read-only AX-lite, Apple Vision `.accurate` OCR, and local ONNX `Rivok/paddleocr-hebrew` OCR emitting `RCL1` line boxes.
- **Bilingual meeting recording & transcription:** Core Audio Process Taps + meeting-triggered or manual mic capture into separate AAC tracks, auto-transcribe during calls, dual-checkpoint `WhisperKit` (`ivrit-ai` Hebrew/Hebrish + stock `whisper-large-v3-turbo` English), offline speaker diarization, voiceprint learning, and synchronized HUD audio playback.
- **13-tool read-only stdio MCP server & CLI (`recalld-cli` / `Contents/Helpers/recalld`):** `get_status`, `activity_summary`, `search_memory`, `get_timeline`, `get_frame_context`, `get_screenshot`, `list_meetings`, `get_meeting_transcript`, `get_recent_context`, `get_meeting_brief`, `find_errors_seen`, `person_timeline`, and `semantic_search`, with `--since`/`--apps` scoping and separate `audit.db`.
- **Verification & formal specs:** Deterministic replay harness (`--hud-fixture demo`), ASan/TSan CI verification, TLA+ formal models & Swift DST trace checks (`specs/`), GitHub Actions CI/CD, security hardening (`zizmor`, `gitleaks`, dependency review), and Apache-2.0 licensing.
