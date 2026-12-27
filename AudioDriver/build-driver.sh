#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"

OUT="../dist/WuyuAudio.driver"
rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS"
cp Info.plist "$OUT/Contents/Info.plist"

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  ACTIVE_DEV="$(xcode-select -p 2>/dev/null || true)"
  if [[ -d "$ACTIVE_DEV/Platforms/MacOSX.platform" ]]; then
    export DEVELOPER_DIR="$ACTIVE_DEV"
  elif [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
  fi
fi
SDK="$(xcrun --sdk macosx --show-sdk-path)"

xcrun clang \
  -arch arm64 \
  -mmacosx-version-min=14.0 \
  -isysroot "$SDK" \
  -bundle \
  -O2 \
  -Wall -Wextra \
  -framework CoreAudio \
  -framework CoreFoundation \
  -o "$OUT/Contents/MacOS/WuyuAudio" \
  WuyuAudioDriver.c

codesign --force --sign - "$OUT"
codesign --verify --deep --strict "$OUT"
echo "Built $OUT"
