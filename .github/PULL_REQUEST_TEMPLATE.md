## Summary

<!-- Describe what changed and why. Link related issues (`Closes #123`). -->

## Verification

- [ ] `./scripts/check-invariants.sh` passes
- [ ] `shellcheck scripts/*.sh` passes
- [ ] `RECALLD_HOME="$(mktemp -d)" swift test` passes (TCC-free)
- [ ] `./scripts/ci-verify.sh` passes locally (or covered by CI)
- [ ] Added/updated deterministic test or replay fixture for the change
- [ ] Verified zero personal data, credentials, or real captures in diff
