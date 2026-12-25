#!/bin/bash
# Builds the driver and the app bundle, checks the bundle, then drives the real app on this Mac.
# See docs/E2E.md.
set -euo pipefail
cd "$(dirname "$0")/.."
usage() {
    echo "Usage: $0 [--l1 | --l2 | --all] [--unsigned-ci]" >&2
    exit 2
}
tier=l1
unsigned=false
for arg in "$@"; do
    case $arg in
        --l1) tier=l1 ;;
        --l2) tier=l2 ;;
        --all) tier=all ;;
        --unsigned-ci) unsigned=true ;;
        *) usage ;;
    esac
done
signer=${RECALLD_SIGN_IDENTITY:-Recalld Dev Signer}
if ! "$unsigned" && ! security find-identity -v -p codesigning | grep -F "\"$signer\"" >/dev/null; then
    echo "No signing identity \"$signer\". Building an unsigned bundle." >&2
    unsigned=true
fi
flags=()
if "$unsigned"; then flags+=(--unsigned-ci); fi
if [[ $tier != l1 ]]; then
    if [[ ${RECALLD_LIVE_E2E:-} != 1 ]]; then
        echo "RECALLD_LIVE_E2E is not 1. The live tests will be reported as skipped." >&2
    elif "$unsigned"; then
        # macOS ties a permission to the signature. An unsigned build loses it with every rebuild.
        echo "Unsigned bundle. The live tests need Screen Recording allowed for this exact build." >&2
    fi
fi

# Bash 3.2 treats an empty array as unset under `set -u`.
./scripts/link-bundle.sh
./scripts/bundle.sh ${flags[@]+"${flags[@]}"}
./scripts/verify-bundle.sh ${flags[@]+"${flags[@]}"} \
    --objects .build/out/Intermediates.noindex/recalld.build build/Recalld.app

bin=$(swift build -c release --manifest-cache local -Xswiftc -no-whole-module-optimization --show-bin-path)
report=build/e2e-report.json
# A display that goes to sleep locks the screen, and nothing can drive a window behind a lock.
# This holds the display awake for as long as this script lives.
caffeinate -d -w $$ &
# A report from an earlier run must not be read as the result of this one.
rm -f build/e2e-report.json
status=0
"$bin/recalld-e2e" --app build/Recalld.app --tier "$tier" --report "$report" || status=$?
if [[ -f $report ]]; then
    echo "JSON report: $report"
else
    echo "The driver stopped before it wrote a report." >&2
fi
exit "$status"
