#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export AVC_SOURCE_DIR="$ROOT/Vendor/AVCMeterKit"
BUILD="$ROOT/.derivedData-avcmeterkit-vendor"
PRODUCTS="$ROOT/.avcmeterkit-build"
FRAMEWORK="$PRODUCTS/AVCMeterKit.framework"

command -v xcodegen >/dev/null || { echo 'Install XcodeGen to build the vendored AVCMeterKit.' >&2; exit 1; }
mkdir -p "$BUILD"
xcodegen generate --spec "$AVC_SOURCE_DIR/project.yml" --project-root "$BUILD" --project "$BUILD"
xcrun xcodebuild -project "$BUILD/AVCMeterKit.xcodeproj" -scheme AVCMeterKit \
    -configuration Release -destination 'generic/platform=macOS' -derivedDataPath "$BUILD" \
    -jobs "${AVC_BUILD_JOBS:-4}" ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO \
    CONFIGURATION_BUILD_DIR="$PRODUCTS" build

xcrun lipo "$FRAMEWORK/AVCMeterKit" -verify_arch arm64 x86_64
for arch in arm64 x86_64; do
    test -s "$FRAMEWORK/Modules/AVCMeterKit.swiftmodule/$arch-apple-macos.swiftmodule"
done
test -s "$FRAMEWORK/Resources/default.metallib"
dependencies="$(xcrun otool -L "$FRAMEWORK/AVCMeterKit")"
if [[ "$dependencies" == *FireWireNetBridgeKit* ]]; then
    echo 'Unexpected FireWireNetBridgeKit dependency' >&2
    exit 1
fi
echo "Built $FRAMEWORK"
