#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/check-invariants.sh
swift format lint --strict --recursive Sources Tests Package.swift

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
export RECALLD_HOME
RECALLD_HOME=$(mktemp -d "$scratch/normal.XXXXXX")
swift test
# Keep the sanitizer runtime loaded when Swift Testing re-execs its host for
# exit tests. Otherwise the child aborts before it reaches the test body.
RECALLD_HOME=$(mktemp -d "$scratch/asan.XXXXXX")
ASAN_OPTIONS="${ASAN_OPTIONS:+$ASAN_OPTIONS:}strip_env=0:halt_on_error=1" \
    swift test --sanitize=address --filter 'RecalldCoreTests|RecalldSearchTests|RecalldMCPContractTests'
RECALLD_HOME=$(mktemp -d "$scratch/tsan.XXXXXX")
TSAN_OPTIONS="${TSAN_OPTIONS:+$TSAN_OPTIONS:}strip_env=0:halt_on_error=1" \
    swift test --sanitize=thread --filter 'RecalldCoreTests|RecalldSearchTests|RecalldMediaTests|RecalldCaptureTests|RecalldMCPContractTests'

./scripts/link-bundle.sh
ci_app="$scratch/Recalld.app"
./scripts/bundle.sh --unsigned-ci --out "$ci_app"
./scripts/verify-bundle.sh --unsigned-ci --objects .build/out/Intermediates.noindex/recalld.build "$ci_app"
RECALLD_HOME=$(mktemp -d "$scratch/e2e.XXXXXX") RECALLD_E2E_BUNDLE="$ci_app" \
    swift test --filter RecalldBlackBoxE2ETests
