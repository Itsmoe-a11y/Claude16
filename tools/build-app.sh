#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

OUTPUT_DIR="${1:-$ROOT_DIR}"
BUILD_DIR=$(mktemp -d /tmp/claude16-build.XXXXXX)

echo "==> Building Claude (iOS 16.0+) in $BUILD_DIR..."

cd "$ROOT_DIR"

if [ -f "$ROOT_DIR/tools/generate_icons.py" ]; then
    echo "==> Generating AppIcon set..."
    python3 "$ROOT_DIR/tools/generate_icons.py" || true
fi

echo "==> Generating Xcode project with xcodegen..."
xcodegen generate

echo "==> Compiling with xcodebuild..."
xcodebuild build \
    -project Claude.xcodeproj \
    -scheme Claude \
    -configuration Release \
    -sdk iphoneos \
    -derivedDataPath "$BUILD_DIR/DerivedData" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    AD_HOC_CODE_SIGNING_ALLOWED=YES

APP_PATH=$(find "$BUILD_DIR/DerivedData/Build/Products/Release-iphoneos" -name "Claude.app" -type d | head -n 1)
if [ -z "$APP_PATH" ]; then
    echo "FATAL: Built Claude.app not found!" >&2
    exit 1
fi

echo "==> Staging IPA Payload..."
mkdir -p "$BUILD_DIR/Payload"
cp -R "$APP_PATH" "$BUILD_DIR/Payload/Claude.app"

echo "==> Signing with TrollStore entitlements..."
if command -v ldid >/dev/null 2>&1; then
    ldid -S"$ROOT_DIR/Resources/entitlements.plist" "$BUILD_DIR/Payload/Claude.app/Claude"
fi

if [ -n "${CYBERKIT_TIPA_PATH:-}" ] && [ -f "${CYBERKIT_TIPA_PATH}" ]; then
    echo "==> Embedding bundled Safari 18 WebKit (CyberKit)..."
    "$ROOT_DIR/tools/inject-cyberkit.sh" "$BUILD_DIR/Payload/Claude.app" "$CYBERKIT_TIPA_PATH"
fi

mkdir -p "$OUTPUT_DIR"
cd "$BUILD_DIR"

echo "==> Packaging .ipa and .tipa..."
zip -q -r9 -y "$OUTPUT_DIR/Claude16.ipa" Payload
cp "$OUTPUT_DIR/Claude16.ipa" "$OUTPUT_DIR/Claude16.tipa"

echo "==> Packaging complete:"
ls -lh "$OUTPUT_DIR/Claude16.ipa" "$OUTPUT_DIR/Claude16.tipa"

rm -rf "$BUILD_DIR"
echo "==> Build successful!"
