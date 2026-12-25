#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/Vendor/onnxruntime.xcframework"
VERSION="1.32.0"
ASSET="onnxruntime-osx-arm64-${VERSION}.tgz"
URL="https://github.com/microsoft/onnxruntime/releases/download/v${VERSION}/${ASSET}"
EXPECTED_SHA="8ddca23f532b9d4fbb279ba9b08dab6c0ac94fdc9aec2eb44a1db7049216c043"

if [[ -f "$DEST/macos-arm64/libonnxruntime.1.dylib" && "${FORCE:-0}" != "1" ]]; then
  echo "Vendor/onnxruntime.xcframework already present."
  exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "Downloading ONNX Runtime ${VERSION} (macOS arm64)..."
curl -fsSL "$URL" -o "$TMP/$ASSET"
ACTUAL_SHA="$(shasum -a 256 "$TMP/$ASSET" | awk '{print $1}')"
if [[ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]]; then
  echo "SHA-256 mismatch! expected=$EXPECTED_SHA actual=$ACTUAL_SHA" >&2
  exit 1
fi

tar -xzf "$TMP/$ASSET" -C "$TMP"
SRC="$TMP/onnxruntime-osx-arm64-${VERSION}"

rm -rf "$DEST"
mkdir -p "$DEST/macos-arm64/Headers"
cp "$SRC/lib/libonnxruntime.${VERSION}.dylib" "$DEST/macos-arm64/libonnxruntime.1.dylib"
for h in onnxruntime_c_api.h onnxruntime_ep_c_api.h onnxruntime_error_code.h coreml_provider_factory.h onnxruntime_session_options_config_keys.h; do
  [[ -f "$SRC/include/$h" ]] && cp "$SRC/include/$h" "$DEST/macos-arm64/Headers/$h"
done

cat > "$DEST/macos-arm64/Headers/module.modulemap" <<'EOF'
module onnxruntime [system] {
    header "onnxruntime_c_api.h"
    header "coreml_provider_factory.h"
    export *
}
EOF

cat > "$DEST/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>AvailableLibraries</key>
	<array>
		<dict>
			<key>BinaryPath</key><string>libonnxruntime.1.dylib</string>
			<key>HeadersPath</key><string>Headers</string>
			<key>LibraryIdentifier</key><string>macos-arm64</string>
			<key>LibraryPath</key><string>libonnxruntime.1.dylib</string>
			<key>SupportedArchitectures</key><array><string>arm64</string></array>
			<key>SupportedPlatform</key><string>macos</string>
		</dict>
	</array>
	<key>CFBundlePackageType</key><string>XFWK</string>
	<key>XCFrameworkFormatVersion</key><string>1.0</string>
</dict>
</plist>
EOF

echo "Staged $DEST (SHA-256 verified)."
