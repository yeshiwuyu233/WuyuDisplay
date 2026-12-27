#!/bin/zsh
# Creates a universal macOS DMG for local testing and open-source distribution.
set -euo pipefail
cd "$(dirname "$0")"

./generate.sh
xcodebuild -project OpenSidecar.xcodeproj -scheme OpenSidecarMac \
  -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath build ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO \
  CODE_SIGNING_ALLOWED=NO build
./AudioDriver/build-driver.sh

staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT
mkdir -p "$staging/image" dist
app="$staging/image/Wuyu Display.app"
ditto 'build/Build/Products/Release/Wuyu Display.app' "$app"
ditto dist/WuyuAudio.driver "$app/Contents/Resources/WuyuAudio.driver"
ln -s /Applications "$staging/image/Applications"

codesign --force --deep --sign - "$app"
codesign --force --sign - \
  --entitlements Mac/OpenSidecarMac.entitlements "$app"
codesign --verify --deep --strict "$app"
hdiutil create -volname 'Wuyu Display' -srcfolder "$staging/image" \
  -format UDZO "$staging/WuyuDisplay-macOS-universal.dmg"
hdiutil verify "$staging/WuyuDisplay-macOS-universal.dmg"
mv "$staging/WuyuDisplay-macOS-universal.dmg" dist/
