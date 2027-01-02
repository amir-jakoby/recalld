#!/bin/bash
set -euo pipefail
usage() {
    echo "Usage: $0 [--unsigned-ci] [--objects <build-dir>] [path/to/Recalld.app]" >&2
    exit 2
}
fail() { echo "$*" >&2; exit 1; }
unsigned=false
objects=
app=
while (($#)); do
    case $1 in
        --unsigned-ci) unsigned=true ;;
        --objects) [[ $# -ge 2 && -d $2 ]] || usage; objects=$2; shift ;;
        -*) usage ;;
        *) [[ -z $app ]] || usage; app=$1 ;;
    esac
    shift
done
app=${app:-"$(dirname "$0")/../build/Recalld.app"}
helper="$app/Contents/Helpers/recalld"
runtime=libonnxruntime.1.dylib
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

digits="$app/Contents/Resources/hebrew-digits.f16"
[[ -f $digits && ! -L $digits ]] || fail "Missing Hebrew digit model or unexpected symlink"
cmp -s "$digits" "$(dirname "$0")/../assets/hebrew-digits.f16" || fail "Unexpected Hebrew digit model"

for binary in "$app/Contents/MacOS/Recalld" "$helper" "$app/Contents/Frameworks/$runtime"; do
    [[ -f $binary ]] || fail "Missing $binary"
    otool -L "$binary" | tail -n +2 > "$work/loads"
    if grep -E 'PrivateCloudCompute|WebKit|/opt/homebrew|/usr/local|/Users/' "$work/loads"; then
        fail "Forbidden dependency in $binary"
    fi
    awk -v lib="$runtime" '
        $1 == "@rpath/" lib { found++ }
        index($1, lib) && $1 != "@rpath/" lib { bad++ }
        END { exit (found != 1 || bad) }
    ' "$work/loads" || fail "Expected @rpath/$runtime in $binary"

    otool -l "$binary" | awk '
        $1 == "cmd" { rpath = ($2 == "LC_RPATH") }
        rpath && $1 == "path" {
            sub(/^[[:space:]]*path /, "")
            sub(/ \(offset [0-9]+\)$/, "")
            if (seen[$0]++ || /^\//) { print "Duplicate or absolute LC_RPATH", $0; bad=1 }
            rpath = 0
        }
        END { exit bad }
    ' || fail "Invalid load commands in $binary"
done

check_symbols() {
    if grep -E 'NSURLSession|nw_connection|nw_listener|CFNetwork|CFHTTP|PrivateCloudCompute' "$work/undefined"; then
        fail "Forbidden undefined symbols in $1"
    fi
}
nm -u "$helper" > "$work/undefined"
check_symbols "$helper"
if [[ -n $objects ]]; then
    # Both Swift Build (RecalldCore-t.build) and native SwiftPM (RecalldCore.build).
    find -H "$objects" -type f -name '*.o' \
        \( -ipath '*/recalld*.build/*' -o -iname 'recalld*.o' \) -print0 > "$work/objects"
    [[ -s $work/objects ]] || fail "No recalld object files in $objects"
    xargs -0 nm -u < "$work/objects" > "$work/undefined"
    check_symbols "$objects"
fi
for guide in README.md ZOOM_SPEAKER_CUES.md; do
    [[ -s "$app/Contents/Resources/meeting-followup/$guide" ]] || fail "Missing meeting guide $guide"
done
for file in recalld-followup.py recalld-recap.py; do
    script="$app/Contents/Resources/meeting-followup/$file"
    [[ -s $script ]] || fail "Missing $file"
    /usr/bin/python3 -B "$script" --help >/dev/null || fail "Cannot run $file"
done
/usr/bin/python3 -I -B -c 'import runpy, sys; sys.exit(not callable(runpy.run_path(sys.argv[1])["section"]))' \
    "$app/Contents/Resources/meeting-followup/recalld_speakers.py" || fail "Cannot load speaker review"
if ! "$unsigned"; then
    codesign --verify --deep --strict "$app"
fi
echo "Bundle checks passed for $app"
