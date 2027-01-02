#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

mode=full
while [[ $# -gt 0 ]]; do
    case $1 in
        --fast) mode=fast; shift ;;
        --sanitizers) mode=sanitizers; shift ;;
        --full) mode=full; shift ;;
        *) echo "Usage: $0 [--fast | --sanitizers | --full]" >&2; exit 2 ;;
    esac
done

./scripts/check-invariants.sh
swift format lint --strict --recursive Sources Tests Package.swift

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
export RECALLD_HOME

if [[ $mode == fast || $mode == full ]]; then
    RECALLD_HOME=$(mktemp -d "$scratch/normal.XXXXXX")
    swift test
fi

if [[ $mode == sanitizers || $mode == full ]]; then
    # Keep the sanitizer runtime loaded when Swift Testing re-execs its host for
    # exit tests. Otherwise the child aborts before it reaches the test body.
    RECALLD_HOME=$(mktemp -d "$scratch/asan.XXXXXX")
    ASAN_OPTIONS="${ASAN_OPTIONS:+$ASAN_OPTIONS:}strip_env=0:halt_on_error=1" \
        swift test --sanitize=address --filter 'RecalldCoreTests|RecalldSearchTests|RecalldMCPContractTests|OrderedLayerNormTests|LiveDigitReaderTests'
    RECALLD_HOME=$(mktemp -d "$scratch/tsan.XXXXXX")
    TSAN_OPTIONS="${TSAN_OPTIONS:+$TSAN_OPTIONS:}strip_env=0:halt_on_error=1" \
        swift test --sanitize=thread --filter 'RecalldCoreTests|RecalldSearchTests|RecalldMediaTests|RecalldCaptureTests|RecalldMCPContractTests'
fi

ci_app="$scratch/Recalld.app"
if [[ $mode == fast ]]; then
    # Reuse already-compiled Debug objects from `swift test` so PR CI verifies bundle
    # structure, dead-strip linking, and black-box E2E in seconds instead of a 10m Release rebuild.
    ./scripts/bundle.sh --unsigned-ci --debug --out "$ci_app"
else
    ./scripts/bundle.sh --unsigned-ci --release --out "$ci_app"
fi
./scripts/verify-bundle.sh --unsigned-ci --objects .build/out/Intermediates.noindex/recalld.build "$ci_app"
RECALLD_HOME=$(mktemp -d "$scratch/e2e.XXXXXX") RECALLD_E2E_BUNDLE="$ci_app" \
    swift test --filter RecalldBlackBoxE2ETests
