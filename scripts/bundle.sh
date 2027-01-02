#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
id=${RECALLD_BUNDLE_ID:-com.amirjakoby.recalld.dev}
unsigned=false
config=release
version=0.1.0
build_number=1
out=build/Recalld.app
while [[ $# -gt 0 ]]; do
    case $1 in
        --prod) id=${RECALLD_BUNDLE_ID:-com.amirjakoby.recalld}; shift ;;
        --unsigned-ci) unsigned=true; shift ;;
        --debug) config=debug; shift ;;
        --release) config=release; shift ;;
        --version)
            [[ $# -ge 2 ]] || { echo "--version requires a value" >&2; exit 2; }
            version=$2; shift 2 ;;
        --build)
            [[ $# -ge 2 ]] || { echo "--build requires a value" >&2; exit 2; }
            build_number=$2; shift 2 ;;
        --out)
            [[ $# -ge 2 ]] || { echo "--out requires a value" >&2; exit 2; }
            out=$2; shift 2 ;;
        *) echo "Unknown flag $1" >&2; exit 2 ;;
    esac
done
if [[ "$out" != *.app ]]; then
    echo "--out must end in .app (refusing to overwrite non-bundle path: $out)" >&2
    exit 2
fi
if ! "$unsigned"; then
    signer=${RECALLD_SIGN_IDENTITY:-Recalld Dev Signer}
    if [[ "$signer" == "-" ]] || ! security find-identity -v -p codesigning | grep -F "\"$signer\"" >/dev/null; then
        echo "Missing trusted identity. Run scripts/dev-sign-setup.sh or set RECALLD_SIGN_IDENTITY." >&2
        exit 1
    fi
fi
./scripts/link-bundle.sh "--$config"
flags=(-c "$config" --manifest-cache local)
if [[ $config == release ]]; then flags+=(-Xswiftc -no-whole-module-optimization); fi
if [[ ${SWIFTPM_DISABLE_SANDBOX:-0} == 1 ]]; then flags+=(--disable-sandbox); fi
bin=$(swift build "${flags[@]}" --show-bin-path)
mkdir -p build
stage=$(mktemp -d build/stage.XXXXXX)
trap 'rm -rf "$stage"' EXIT
app="$stage/Recalld.app"
contents="$app/Contents"
mkdir -p "$contents"/{MacOS,Helpers,Resources,Frameworks}
runtime="$contents/Frameworks/libonnxruntime.1.dylib"
install -m 755 Vendor/onnxruntime.xcframework/macos-arm64/libonnxruntime.1.dylib "$runtime"
install -m 755 "$bin/Recalld" "$contents/MacOS/Recalld"
install -m 755 "$bin/recalld-cli" "$contents/Helpers/recalld"
install -m 755 scripts/fetch-models.sh "$contents/Resources/fetch-models.sh"
if [[ -n "${RECALLD_LIVE_CTC_MODEL:-}" ]]; then
    # Optional local build. Never overwrite a provisioned model or put the graph in the helper.
    live="$contents/Resources/ctc.live.onnx"
    install -m 644 "$RECALLD_LIVE_CTC_MODEL" "$live"
    expected=a8736675cc7b013b66a8c8aa1b177f2a9a829588ac549870a6e9404c67432c25
    if [[ "$(shasum -a 256 "$live" | awk '{print $1}')" != "$expected" ]]; then
        echo "Unexpected live CTC graph" >&2
        exit 1
    fi
    echo "Included the verified live CTC graph" >&2
else
    echo "Live OCR will prepare its accelerator on device when Rivok is installed" >&2
fi
if [[ "${RECALLD_INCLUDE_LIVE_DIGITS:-0}" == 1 ]]; then
    digits="$contents/Resources/hebrew-digits.f16"
    install -m 644 assets/hebrew-digits.f16 "$digits"
    if [[ "$(shasum -a 256 "$digits" | awk '{print $1}')" != 1120939745dea3981566b37f491208d6603d259e724fc35ee79e18752140d561 ]]; then
        echo "Unexpected Hebrew digit model" >&2
        exit 1
    fi
fi
companions="$contents/Resources/meeting-followup"
mkdir -p "$companions"
for file in recalld-followup.py recalld-recap.py recalld_speakers.py; do
    install -m 644 "examples/meeting-followup/$file" "$companions/$file"
done
install -m 644 docs/MEETING_AUTOMATIONS.md "$companions/README.md"
install -m 644 docs/ZOOM_SPEAKER_CUES.md "$companions/ZOOM_SPEAKER_CUES.md"
for doc in LICENSE NOTICE THIRD_PARTY_LICENSES.md; do
    [[ -f "$doc" ]] && install -m 644 "$doc" "$contents/Resources/$doc"
done
swift scripts/make-icon.swift "$contents/Resources/AppIcon.icns"
for bundle in "$bin"/*.bundle; do
    [[ -d $bundle ]] && ditto "$bundle" "$contents/Resources/$(basename "$bundle")"
done
url_scheme="recalld-dev"
if [[ "$id" == "com.amirjakoby.recalld" ]]; then
    url_scheme="recalld"
fi
cat >"$contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$id</string>
<key>CFBundleName</key><string>Recalld</string>
<key>CFBundleExecutable</key><string>Recalld</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>$build_number</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleURLTypes</key><array><dict>
<key>CFBundleURLName</key><string>$id.deeplink</string>
<key>CFBundleURLSchemes</key><array><string>$url_scheme</string></array>
</dict></array>
<key>LSMinimumSystemVersion</key><string>27.0</string>
<key>LSUIElement</key><true/>
<key>NSAudioCaptureUsageDescription</key><string>Save system audio to your local archive while capture is running.</string>
<key>NSMicrophoneUsageDescription</key><string>Save your voice locally during meetings or when you turn on microphone recording.</string>
<key>NSCalendarsUsageDescription</key><string>Read local calendar event titles, attendee names, and attendee email addresses to label recorded meetings offline. Recalld never edits or sends calendar data.</string>
<key>NSCalendarsFullAccessUsageDescription</key><string>Read local calendar event titles, attendee names, and attendee email addresses to label recorded meetings offline. Recalld never edits or sends calendar data.</string>
</dict></plist>
EOF
plutil -lint "$contents/Info.plist"
if ! "$unsigned"; then
    sign_flags=(--force --sign "$signer")
    app_sign_flags=("${sign_flags[@]}")
    if [[ "$signer" == "Developer ID Application:"* ]]; then
        sign_flags+=(--options runtime --timestamp)
        app_sign_flags+=(--options runtime --timestamp --entitlements scripts/Recalld.entitlements)
    fi
    codesign "${sign_flags[@]}" "$runtime"
    codesign "${sign_flags[@]}" --identifier "$id.helper" "$contents/Helpers/recalld"
    codesign "${app_sign_flags[@]}" "$app"
    codesign --verify --deep --strict "$app"
    codesign -dr - "$app"
else
    echo "Unsigned CI bundle. Signing and signature verification skipped." >&2
fi
mkdir -p "$(dirname "$out")"
backup=""
if [[ -e "$out" ]]; then
    backup="${out}.previous.$$"
    mv "$out" "$backup"
fi
if mv "$app" "$out"; then
    if [[ -n "$backup" ]]; then
        rm -rf "$backup"
    fi
else
    if [[ -n "$backup" ]]; then
        mv "$backup" "$out"
    fi
    exit 1
fi
