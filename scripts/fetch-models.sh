#!/bin/bash
# Downloads the pinned offline models into $RECALLD_HOME/models. Recalld itself opens no
# connections, so it runs this script as a separate process, and only after a click on Install.
#
# Needs nothing beyond macOS: curl, shasum and awk. Every file is checked against the hash the
# pinned revision lists, and gets its real name only after that. A stopped download leaves a
# .tmp file and continues from there next time.
set -euo pipefail
export LC_ALL=C
umask 077

usage() {
    cat <<'EOF'
Usage: fetch-models.sh [--only rivok|hebrew_speech|english_speech|speaker_diarization|all] [--prod] [--json-progress]

  --only PACK       Install one pack. The default is all four (about 3.4 GB).
  --prod            Target the production archive (recalld.noindex) when RECALLD_HOME is unset.
  --json-progress   Write one JSON event per line to stdout instead of text.

Environment:
  RECALLD_HOME      Archive folder. Default: recalld-dev.noindex (or recalld.noindex with --prod).
  FORCE=1           Download files again even when they are present.
  HF_ENDPOINT       Mirror of https://huggingface.co (https:// or file://).
EOF
}

only=all
json=false
prod=false
while [[ $# -gt 0 ]]; do
    case $1 in
        --only)
            only=${2:-}
            shift
            ;;
        --only=*) only=${1#*=} ;;
        --prod) prod=true ;;
        --json-progress) json=true ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            usage >&2
            exit 2
            ;;
    esac
    [[ $# -eq 0 ]] || shift
done
case $only in
    all) packs="rivok hebrew_speech english_speech speaker_diarization" ;;
    rivok | hebrew_speech | english_speech | speaker_diarization) packs=$only ;;
    *)
        usage >&2
        exit 2
        ;;
esac

endpoint=${HF_ENDPOINT:-https://huggingface.co}
endpoint=${endpoint%/}
case $endpoint in
    https://*) protocol="=https" ;;
    file://*) protocol="=file" ;;
    *)
        echo "HF_ENDPOINT must start with https:// or file://" >&2
        exit 2
        ;;
esac
if [[ -n "${RECALLD_HOME:-}" ]]; then
    models="${RECALLD_HOME}/models"
elif $prod; then
    models="${HOME}/Library/Application Support/recalld.noindex/models"
else
    models="${HOME}/Library/Application Support/recalld-dev.noindex/models"
fi
# Smaller files finish before a progress bar could move.
small=4194304

pack=""
total=0
finished=0
speed=0
child=""
lock=""
work=""

# MARK: Output

# Events keep the real stdout, also inside a redirected function.
exec 3>&1
# Every value below is a number or comes from a fixed set of characters, so none needs escaping.
event() { if $json; then printf '{"type":"%s","pack":"%s"%s}\n' "$1" "$pack" "${2:-}" >&3; fi; }
say() { if ! $json; then printf '%s\n' "$*"; fi; }
megabytes() { printf '%s MB' "$((($1 + 500000) / 1000000))"; }

progress() { # bytes of the current file, its path
    local received=$((finished + $1))
    event progress ",\"downloaded_bytes\":$received,\"total_bytes\":$total,\"speed_bps\":$speed,\"file\":\"$2\""
    if ! $json && [[ -t 1 ]]; then
        printf '\r  %s of %s, %s/s   ' "$(megabytes "$received")" "$(megabytes "$total")" "$(megabytes "$speed")"
    fi
}

fail() { # code, message
    event error ",\"code\":\"$1\",\"message\":\"$2\""
    if ! $json; then printf '\n' >&2; fi
    echo "$2" >&2
    exit 1
}

cleanup() {
    if [[ -n $child ]]; then kill "$child" 2>/dev/null || true; fi
    if [[ -n $lock ]]; then rm -f "$lock"; fi
    if [[ -n $work ]]; then rm -rf "$work"; fi
}
trap cleanup EXIT
# A closed pipe means Recalld is gone. Nothing should keep downloading for it.
trap 'exit 130' INT
trap 'exit 143' TERM HUP PIPE

# MARK: The files of each pack

fetch() { /usr/bin/curl -fsSL --proto "$protocol" --proto-redir "$protocol" --connect-timeout 20 --speed-limit 512 --speed-time 45 "$@"; }

# Prints "size sha256 blob-id repository revision path destination" for every file below a pinned
# folder. The third argument is a folder inside the repository, the fourth where it goes.
list() {
    local url="$endpoint/api/models/$1/tree/$2${3:+/$3}?recursive=true" attempt status
    for attempt in 1 2 3; do
        status=0
        fetch -o "$work/tree" "$url" || status=$?
        case $status in
            0) break ;;
            37) fail unavailable "The model server does not have this file list." ;;
        esac
        if ((attempt == 3)); then
            fail network "The model server could not be reached. Check the connection and try again."
        fi
        sleep "$attempt"
    done
    # One entry per line, then the four fields that matter. Anything unexpected stops the install.
    awk '{ gsub(/\{"type":/, "\n&"); print }' "$work/tree" | awk -v source="$1 $2" -v into="$4" '
        function value(pattern, skip, end) {
            if (!match($0, pattern)) return ""
            return substr($0, RSTART + skip, RLENGTH - skip - end)
        }
        !/^\{"type":"file"/ { next }
        {
            sha = value("\"lfs\":\\{\"oid\":\"[0-9a-f]+\"", 14, 1)
            if (/"lfs"/ && length(sha) != 64) exit 1
            sub(/"lfs":\{[^}]*\}/, "")
            size = value("\"size\":[0-9]+", 7, 0)
            blob = value("\"oid\":\"[0-9a-f]+\"", 7, 1)
            path = value("\"path\":\"[^\"]*\"", 8, 1)
            # The path becomes a file name on this Mac.
            if (path !~ /^[A-Za-z0-9._\/-]+$/ || path ~ /^\/|\.\./ || size == "" || length(blob) != 40) exit 1
            print size, (sha == "" ? "-" : sha), blob, source, path, into "/" path
        }
    ' || fail listing "The file list of $1 could not be read."
}

# Keeps the named files of the last list, and fails when one of them is missing.
pick() {
    awk -v names="$*" '
        BEGIN { count = split(names, name, " "); for (i = 1; i <= count; i++) wanted[name[i]] = 1 }
        $6 in wanted { print; found++ }
        END { exit found == count ? 0 : 1 }
    ' "$work/list" || fail listing "The pinned revision lacks a file this pack needs."
}

files() {
    case $1 in
        rivok)
            # What the app loads. The repository also holds FP32 and server variants.
            list Rivok/paddleocr-hebrew 2df59d5205b392e22a2862275d637e442a90dc7d "" \
                rivok-paddleocr-hebrew >"$work/list"
            pick LICENSE NOTICE charset_v2f.txt config.json word-det/det.onnx server-svtrv2/ctc.int8.onnx \
                server-svtrv2/nrtr-encoder.onnx server-svtrv2/nrtr-decstep.onnx
            ;;
        hebrew_speech)
            list eranshir/ivrit-ai-whisper-large-v3-turbo-coreml 91fbc92b3049c5d829e902aea2d8d9381e984fc7 "" \
                whisper/ivrit-ai-whisper-large-v3-turbo-coreml
            ;;
        english_speech)
            list argmaxinc/whisperkit-coreml 0f63a7800b00dd0226abd051b906c246e1907482 \
                openai_whisper-large-v3-v20240930 whisper
            # The Core ML folder has no tokenizer, and Recalld never lets WhisperKit download one.
            list openai/whisper-large-v3 06f233fe06e710322aca913c1bc4249a0d71fce1 "" \
                whisper/tokenizer-openai-whisper-large-v3 >"$work/list"
            pick tokenizer.json tokenizer_config.json config.json
            ;;
        speaker_diarization)
            list argmaxinc/speakerkit-coreml 556fc52a13327837688f02289457cded017802e9 \
                speaker_segmenter/pyannote-v3/W8A16 speakerkit-coreml
            list argmaxinc/speakerkit-coreml 556fc52a13327837688f02289457cded017802e9 \
                speaker_embedder/pyannote-v3/W8A16 speakerkit-coreml
            list argmaxinc/speakerkit-coreml 556fc52a13327837688f02289457cded017802e9 \
                speaker_clusterer/pyannote-v4/W32A32 speakerkit-coreml
            ;;
    esac
}

# MARK: One file

bytes() { if [[ -f $1 ]]; then /usr/bin/stat -f %z "$1"; else echo 0; fi; }
milliseconds() { local now; now=$(/bin/date +%s%N) && echo "${now%??????}"; }

# Large files carry a SHA-256. Git's own blob hash covers the small ones.
intact() { # file, size, sha256 or -, blob
    local sum expected=$3
    [[ $(bytes "$1") == "$2" ]] || return 1
    # Cancel can end shasum halfway. That says nothing about the file, so the file must stay.
    if [[ $expected != - ]]; then
        sum=$(/usr/bin/shasum -a 256 "$1") || exit 143
    else
        expected=$4
        sum=$({ printf 'blob %s\0' "$2" && cat "$1"; } | /usr/bin/shasum -a 1) || exit 143
    fi
    [[ ${sum%% *} == "$expected" ]]
}

# Runs curl and reports twice a second. Returns curl's status.
download() { # url, partial file, size, path
    if (($3 < small)); then
        fetch -C - -o "$2" "$1"
        return
    fi
    local size=0 last_size time last_time latest status=0
    last_size=$(bytes "$2")
    last_time=$(milliseconds)
    fetch -C - -o "$2" "$1" &
    child=$!
    while kill -0 "$child" 2>/dev/null; do
        sleep 0.5
        size=$(bytes "$2")
        time=$(milliseconds)
        if ((time > last_time)); then
            latest=$(((size - last_size) * 1000 / (time - last_time)))
            if ((latest < 0)); then latest=0; fi
            # Smoothed, so the figure can be read.
            if ((speed == 0)); then speed=$latest; else speed=$(((speed * 3 + latest) / 4)); fi
        fi
        last_size=$size
        last_time=$time
        progress "$size" "$4"
    done
    wait "$child" || status=$?
    child=""
    return "$status"
}

present() { [[ ${FORCE:-0} != 1 && $(bytes "$models/$1") == "$2" ]]; }

# What needs no download any more: the whole file, or the start of it from an earlier attempt.
kept() { # destination, size
    local partial
    if present "$1" "$2"; then
        echo "$2"
        return
    fi
    partial=$(bytes "$models/$1.tmp")
    if ((partial > $2)); then echo 0; else echo "$partial"; fi
}

# One request at a time would make a pack's twenty small files take longer than they should.
# Whatever goes wrong here is noticed and repeated by install_file.
prefetch() {
    local size sha blob repository revision path destination requests=()
    while read -r size sha blob repository revision path destination; do
        if ((size >= small)) || present "$destination" "$size"; then continue; fi
        requests+=(-o "$models/$destination.tmp" "$endpoint/$repository/resolve/$revision/$path")
    done <"$work/files"
    if ((${#requests[@]} > 0)); then fetch --create-dirs --parallel --parallel-max 8 "${requests[@]}" || true; fi
}

install_file() { # size, sha256 or -, blob, repository, revision, path, destination
    local size=$1 path=$6 file="$models/$7" partial="$models/$7.tmp"
    local url="$endpoint/$4/resolve/$5/$6" failures=0 rejected=false before status
    # A file has its real name only after it was checked.
    if present "$7" "$size"; then return 0; fi
    say "  $path"
    mkdir -p "$(dirname "$file")"
    while true; do
        before=$(bytes "$partial")
        if ((before > size)); then
            rm -f "$partial"
            before=0
        fi
        status=0
        if ((before < size)); then download "$url" "$partial" "$size" "$path" || status=$?; fi
        case $status in
            0)
                if ((size >= small)); then event verifying ",\"file\":\"$path\""; fi
                if intact "$partial" "$size" "$2" "$3"; then
                    mv -f "$partial" "$file"
                    return 0
                fi
                # One fresh copy, in case an older partial file was damaged.
                rm -f "$partial"
                if $rejected; then fail checksum "A downloaded file did not match its published hash. Try again later."; fi
                rejected=true
                ;;
            23) fail disk "The models could not be written. Check the free space on this disk." ;;
            37) fail unavailable "The model server does not have a file this pack needs." ;;
            *)
                # 33 and 36: the server cannot continue this partial file.
                if [[ $status == 33 || $status == 36 ]]; then rm -f "$partial"; fi
                # A long download may drop many times. Only attempts without progress count.
                if (($(bytes "$partial") > before)); then failures=0; else failures=$((failures + 1)); fi
                if ((failures >= 4)); then
                    fail network "The download stopped. Check the connection, then try again to continue where it left off."
                fi
                speed=0
                sleep $((failures + 1))
                ;;
        esac
    done
}

# MARK: Packs

install_pack() {
    pack=$1
    total=0
    finished=0
    speed=0
    # Two writers would mix their bytes in one partial file. shlock ignores a lock whose owner died.
    if ! /usr/bin/shlock -f "$models/.$pack.lock" -p $$; then
        fail busy "Another download of these models is already running."
    fi
    lock="$models/.$pack.lock"
    work=$(mktemp -d "$models/.$pack.XXXXXX")
    files "$pack" >"$work/files"
    # Smallest first. Recalld treats a folder as ready when its weights exist, so they come last.
    sort -n -o "$work/files" "$work/files"

    local size sha blob repository revision path destination count=0
    while read -r size sha blob repository revision path destination; do
        total=$((total + size))
        count=$((count + 1))
        finished=$((finished + $(kept "$destination" "$size")))
    done <"$work/files"
    ((count > 0)) || fail listing "The pinned revision lists no files."
    event pack_start ",\"downloaded_bytes\":$finished,\"total_bytes\":$total,\"files\":$count"
    say "==> $pack ($(megabytes "$total"))"

    prefetch
    # Later files may have a part on disk too, so the count starts from everything that is here.
    finished=0
    while read -r size sha blob repository revision path destination; do
        finished=$((finished + $(kept "$destination" "$size")))
    done <"$work/files"
    while read -r size sha blob repository revision path destination; do
        # The bytes of this file are counted as it grows.
        finished=$((finished - $(kept "$destination" "$size")))
        install_file "$size" "$sha" "$blob" "$repository" "$revision" "$path" "$destination" </dev/null
        finished=$((finished + size))
        progress 0 "$path"
    done <"$work/files"
    if ! $json && [[ -t 1 ]]; then printf '\n'; fi
    rm -rf "$work"
    rm -f "$lock"
    work=""
    lock=""
    event pack_done ",\"total_bytes\":$total"
}

mkdir -p "$models" || fail disk "The models folder could not be created."
for name in $packs; do install_pack "$name"; done
say "The models are in $models"
