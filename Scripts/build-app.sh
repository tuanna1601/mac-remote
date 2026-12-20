#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export CLANG_MODULE_CACHE_PATH="$PWD/.build/cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
swift build --disable-sandbox --manifest-cache none -c release
app=".build/Mac Remote.app"
mkdir -p "$app/Contents/MacOS"
cp .build/release/MacRemote "$app/Contents/MacOS/MacRemote"
cp Scripts/Info.plist "$app/Contents/"
codesign --force --sign "${SIGN_IDENTITY:--}" "$app"
codesign --verify --strict "$app"
echo "$PWD/$app"
