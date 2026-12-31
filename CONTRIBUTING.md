# Contributing to recalld

Thank you for your interest in contributing to `recalld`!

## Prerequisites

- **Hardware:** Apple Silicon Mac (`arm64`)
- **OS:** macOS 27.0+
- **Toolchain:** Xcode 27.0+ (Swift 6.4+)
- **Media verification tools:** `ffmpeg` and `ffprobe` (`brew install ffmpeg`)
- **Shell linting:** `shellcheck` (`brew install shellcheck`)
- **Optional (formal TLA+ checks):** Java 21+ and `tla2tools.jar` (`v1.8.0`+)

## Getting Started

1. Clone the repository and bootstrap the vendored arm64 ONNX Runtime framework:

   ```bash
   git clone https://github.com/amir-jakoby/recalld.git
   cd recalld
   ./scripts/setup-vendor.sh
   swift package resolve
   ```

2. Always use an isolated scratch home when developing or running tests so you never touch a live archive:

   ```bash
   export RECALLD_HOME="$(mktemp -d)"
   swift test
   ```

3. Try the HUD without granting any macOS permissions using the synthetic demo archive:

   ```bash
   RECALLD_HOME="$(mktemp -d)" .build/debug/Recalld --hud-fixture demo
   ```

4. To build a signed local `Recalld.app` bundle for interactive testing:

   ```bash
   ./scripts/dev-sign-setup.sh
   ./scripts/bundle.sh && ./scripts/verify-bundle.sh
   ```

   Forks and custom builds can override the bundle identifier via `RECALLD_BUNDLE_ID` and signing identity via `RECALLD_SIGN_IDENTITY`.

## Engineering Invariants

Before opening a pull request, make sure your changes uphold every invariant enforced in CI:

- **Zero network egress in `Sources/`:** Never import or use `URLSession`, `Network`, or `PrivateCloudComputeLanguageModel` (`./scripts/check-no-network.sh`).
- **Strict compiler warnings:** `Package.swift` enforces `.treatAllWarnings(as: .error)`, `.treatWarning("DeprecatedDeclaration", as: .error)`, and `.strictMemorySafety()` on core targets.
- **Explicit concurrency safety comments:** Any `@unchecked Sendable` or `nonisolated(unsafe)` in `Sources/` requires an adjacent `// SAFETY: ...` comment.
- **No raw SQL `MATCH` outside `RecalldCore`:** All FTS5 queries go through `SearchService`.
- **No arbitrary `Task.sleep` in `Tests/`:** Prefer deterministic synchronization (`./scripts/check-invariants.sh`).
- **Schema parity:** After editing `Sources/RecalldCore/Schema.swift`, regenerate `docs/SCHEMA.sql` with `./scripts/schema.sh`.
- **Zero personal or real-capture fixtures:** Never commit real screenshots, transcripts, personal emails, or real names to Git. Every bug fix should include a deterministic, TCC-free test or synthetic fixture.

## Verification Before Submitting a PR

Run the full local verification suite:

```bash
./scripts/ci-verify.sh
shellcheck scripts/*.sh
```

If you changed concurrency, maintenance journal, or capture lifecycle state machines, also run formal model checking:

```bash
./scripts/check-formal.sh
```

## Pull Request Process

- Keep pull requests focused and include a clear summary of why the change is needed and how it was verified.
- All required CI checks (`Fast Checks`, `Verify macOS (Xcode 27)`, `Formal TLA+ & DST`, `Workflow Security (zizmor)`, `Secret Scan (gitleaks)`, and `Dependency Review`) must pass before merging into `main`.
- Contributions are licensed under the [Apache License 2.0](LICENSE).

## Publishing a release

Start from the reviewed commit on `main`. Update the example tag and run these commands
with Git, GPG, Python 3, and `gh` authenticated as the signer.

```bash
TAG=v1.2.3
git tag -s "$TAG" -m "Recalld $TAG" HEAD &&
  oid=$(python3 -B scripts/verify_release_tag.py local "$TAG") &&
  git push --no-follow-tags origin "${oid}:refs/tags/${TAG}"
```

The local check verifies the signed tag, then checks its tagger email and signing
subkey against the public GPG key registered on GitHub. If the repo uses a GitHub
noreply address, [add that identity to the signing key](https://docs.github.com/en/authentication/managing-commit-signature-verification/associating-an-email-with-your-gpg-key)
and refresh the public key on GitHub. Keep the private address out of the tag.
Recheck the existing tag before pushing. Never replace a published tag.

For tag pushes, Release requires GitHub to verify the annotated tag on the exact
build commit before the signing job starts. It checks the same tag object again
before creating the draft and before publishing. After fixing an identity or
transient API failure, rerun the failed job. Review any existing draft before
retrying. Manual dry runs stay unsigned and never publish.

To catch accidental direct tag pushes in this clone, optionally install the same
check as a Git pre-push hook. The copy stays independent of the checked-out branch.
It skips branches, non-release tags and deletions. Keep any existing hook in place.

```bash
hook=$(git rev-parse --git-path hooks/pre-push)
if ! git config --get core.hooksPath >/dev/null && [ ! -e "$hook" ] && [ ! -L "$hook" ]; then
  install -m 755 scripts/verify_release_tag.py "$hook"
fi
```
