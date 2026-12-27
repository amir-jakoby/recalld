# Security Policy

## Architectural Privacy & Security Guarantees

`recalld` records a verbatim local archive of your screen and audio (system audio while capture is active; microphone during detected calls or manual recording). Because that archive is inherently sensitive, the codebase enforces explicit structural boundaries:

1. **No first-party network code & verified helper isolation.** Recalld's own Swift source uses no networking APIs (`URLSession`, `Network`, or `PrivateCloudComputeLanguageModel`), enforced in CI by [`scripts/check-no-network.sh`](scripts/check-no-network.sh) and across Recalld's object files and the CLI/MCP helper binary (`Contents/Helpers/recalld`) by [`scripts/verify-bundle.sh`](scripts/verify-bundle.sh). The helper is additionally tested under macOS `sandbox-exec` with all IP networking denied. The `Recalld.app` executable links third-party libraries that contain networking symbols: WhisperKit is invoked with downloads disabled, and ONNX Runtime telemetry is disabled before environment initialization and covered by regression tests (`OrtRuntimeTests`).
2. **Optional model downloads run out-of-process.** Clicking **Install** in Setup/Settings runs `scripts/fetch-models.sh` as a separate shell subprocess strictly for downloading SHA-256-verified local weights.
3. **Explicit capture consent & exclusion scope.** Capture defaults to off and starts only after the user explicitly chooses **Start Capture**. Bundle-ID exclusions apply to both visual capture and Core Audio system-audio taps; window-title regex exclusions apply to visual capture only.
4. **Private browsing exclusion & verbatim capture (zero automatic redaction).** `recalld` excludes itself, explicit user rules in `capture_exclusions`, and—enabled by default, configurable in **Settings › Exclusions**—private/incognito windows of supported browsers (Dia, Chrome, Safari, Arc, Brave, Edge, Firefox, Comet, and more) via window titles, native Accessibility chrome, fail-closed browser checks when Accessibility is trusted, and `SCContentFilter` masking for visible background private windows. Outside excluded apps and windows, `recalld` captures verbatim and does **not** claim to automatically detect or redact passwords, tokens, or Secure Input fields.
5. **Local-only storage protections.** Archive files live under a `.noindex/` directory with `0700`/`0600` permissions, marked excluded from Time Machine (`isExcludedFromBackup = true`) and Spotlight, relying on macOS FileVault (verified by `recalld doctor`).
6. **Scoped, audited MCP disclosure.** Configuring a stdio MCP client (Claude Code, Codex, Cursor) explicitly authorizes returning verbatim local history to that client within its launch-time `--since` and `--apps` flags. Tool-call metadata is logged to a separate `audit.db` (raw query logging is opt-in). Every MCP tool-call result is tagged `"untrusted_evidence": true` to help defend agents against indirect prompt injection from captured web pages, emails, or terminals.

## Supported Versions

Only the latest release on `main` receives security updates.

## Reporting a Vulnerability

**Please do not report security vulnerabilities via public GitHub issues.**

Instead, report vulnerabilities privately through [GitHub Private Vulnerability Reporting](https://github.com/amir-jakoby/recalld/security/advisories/new).

Please include:
- A clear description of the vulnerability and affected component (`RecalldCore`, `RecalldCapture`, `RecalldMedia`, `RecalldTool`, `RecalldUI`, or scripts/workflows)
- Minimal reproduction steps or a deterministic test case
- Potential impact (e.g., unintended network egress, scope bypass on `--since`/`--apps`, stdout injection in `recalld mcp`, symlink/path traversal, or archive corruption)

We aim to acknowledge reports within 72 hours and coordinate disclosure once a fix and regression test are ready.
