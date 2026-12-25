#!/bin/bash
# Prepare SwiftPM's executables for bundle.sh (before any signing).
# Swift Build's default link adds an absolute PackageFrameworks runpath
# and force-links whole dependency modules, including unused HTTP transports.
set -euo pipefail
cd "$(dirname "$0")/.."
config=release
for arg in "$@"; do
    case $arg in
        --debug) config=debug ;;
        --release) config=release ;;
        *) echo "Unknown flag $arg" >&2; exit 2 ;;
    esac
done
if [[ $config == release ]]; then
    dir_config=Release
    opt_flag=-O
    prime_flags=(-c release --manifest-cache local)
    build_flags=(-c release --manifest-cache local -Xswiftc -no-whole-module-optimization)
else
    dir_config=Debug
    opt_flag=-Onone
    prime_flags=()
    build_flags=(-c debug --manifest-cache local)
fi
if [[ ${SWIFTPM_DISABLE_SANDBOX:-0} == 1 ]]; then
    build_flags+=(--disable-sandbox)
    if [[ ${#prime_flags[@]} -gt 0 ]]; then prime_flags+=(--disable-sandbox); fi
fi
if ! swift build "${build_flags[@]}"; then
    if [[ ${#prime_flags[@]} -gt 0 ]]; then
        # SwiftPM 6.4 SwiftBuild can miss *-primary.d on a cold Release cache when
        # -no-whole-module-optimization overrides -whole-module-optimization; prime once and retry.
        swift build "${prime_flags[@]}"
        swift build "${build_flags[@]}"
    else
        exit 1
    fi
fi
bin=$(swift build "${build_flags[@]}" --show-bin-path)
inter=.build/out/Intermediates.noindex
objects=$inter/recalld.build/$dir_config
arch=Objects-normal/arm64
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Keep the SDK's stdio line limit and parser. swift-sdk 1.0.0 puts its HTTP
# ResponseBody adapter in the same file. Split it at the declaration boundary
# in a temporary copy, leaving the pinned checkout and test build unchanged.
sdk=.build/checkouts/swift-sdk/Sources/MCP/Base/Transports/ServerSentEvents.swift
grep -q '^struct ChunkedServerSentEvents:' "$sdk"
sed '/^struct ChunkedServerSentEvents:/,$d' "$sdk" > "$work/ServerSentEvents.swift"
swiftc "$opt_flag" -parse-as-library -module-name MCP -c "$work/ServerSentEvents.swift" -o "$work/ServerSentEvents.o"
grep -Ev '/(ServerSentEvents|HTTPClientTransport|NetworkTransport|StatefulHTTPServerTransport|StatelessHTTPServerTransport)\.o$' \
    "$inter/mcp-swift-sdk.build/$dir_config/MCP-t.build/$arch/MCP.LinkFileList" > "$work/mcp.list"
libtool -static -o "$work/mcp.a" -filelist "$work/mcp.list" "$work/ServerSentEvents.o"
libtool -static -o "$work/media.a" -filelist "$objects/RecalldMedia-t.build/$arch/RecalldMedia.LinkFileList"

# Preserve SwiftPM's product inputs except the two archives above and the
# speech engine, which is only used by the app. Let ld load members on demand.
flags=(-target arm64-apple-macos27.0 -L "$bin" -lonnxruntime.1
    -Xlinker -rpath -Xlinker @loader_path -Xlinker -rpath -Xlinker @executable_path/../Frameworks)
swiftc "${flags[@]}" @"$objects/Recalld-p.build/$arch/Recalld.LinkFileList" -o "$work/Recalld"
xargs -n 1 < "$objects/recalld-cli-p.build/$arch/recalld-cli.LinkFileList" |
    grep -Ev '/(RecalldMedia|MCP|ArgmaxCore|WhisperKit|SpeakerKit)\.o$' > "$work/cli.list"
swiftc "${flags[@]}" -Xlinker -dead_strip -Xlinker -filelist -Xlinker "$work/cli.list" \
    "$work/media.a" "$work/mcp.a" -o "$work/recalld-cli"
for executable in Recalld recalld-cli; do
    install -m 755 "$work/$executable" "$bin/$executable"
done
