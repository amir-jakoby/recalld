#!/bin/bash
# Run from any directory. All TLC state, error traces, and Swift test data
# live in a fresh scratch directory. No CommunityModules or network fetches.
set -euo pipefail

jar=
for candidate in "${TLA2TOOLS_JAR:-}" "$HOME/.tla/tla2tools.jar" \
    /opt/homebrew/share/tla+/tla2tools.jar; do
    if [[ -f "$candidate" && -r "$candidate" ]]; then
        jar=$(cd "$(dirname "$candidate")" && pwd)/$(basename "$candidate")
        break
    fi
done
if [[ -z "$jar" ]]; then
    echo "Set TLA2TOOLS_JAR to a local tla2tools.jar with TLC postcondition support" >&2
    exit 1
fi
java -version
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp specs/*.tla specs/*.cfg "$work/"

check_model() {
    local name=$1 log="$work/$1.log"
    echo "== $name =="
    # Keep deadlock detection enabled, including for trace prefixes.
    if ! (cd "$work" && java -XX:+UseParallelGC -Xmx1g -cp "$jar" tlc2.TLC \
        -workers 1 -fp 0 -seed 1 -noGenerateSpecTE -config "$name.cfg" "$name") > "$log" 2>&1 ||
        ! grep -q 'No error has been found' "$log"; then
        cat "$log" >&2
        return 1
    fi
    if [[ $name != Trace* ]]; then
        grep 'Reachability witnesses' "$log"
    fi
    grep -E 'No error has been found|^[0-9]+ states generated, .*distinct states found' "$log"
}

for model in \
    MaintenanceJournal MutationGenResurrection CaptureCoordinatorLifecycle ForgetPlanAuth \
    MeetingGraceAndIndexing SearchPaginationSnapshot HUDNavigationAndScrub; do
    check_model "$model"
done

export RECALLD_HOME RECALLD_DST_TRACE_DIR
RECALLD_HOME=$(mktemp -d "$work/home.XXXXXX")
RECALLD_DST_TRACE_DIR="$work/traces"
swift test --disable-automatic-resolution \
    --filter 'export(Maintenance|Capture|MeetingGraceAndIndexing|SearchPagination|HUDNavigationAndScrub)Trace'
for model in \
    MaintenanceJournal CaptureCoordinatorLifecycle \
    MeetingGraceAndIndexing SearchPaginationSnapshot HUDNavigationAndScrub; do
    dir="$RECALLD_DST_TRACE_DIR/$model"
    count=$(awk 'END {print NR}' "$dir/trace.ndjson")
    [[ $count -gt 1 ]]
    cp "$dir/TraceData.tla" "$work/"
    check_model "Trace$model"
    grep -q ", $count distinct states found," "$work/Trace$model.log" || {
        echo "TLC did not consume all $count NDJSON records for $model" >&2
        exit 1
    }
done
