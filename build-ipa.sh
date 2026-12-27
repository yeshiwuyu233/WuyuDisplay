#!/bin/zsh
# Builds an unsigned iPad app for signing with your own Apple account.
set -euo pipefail
cd "$(dirname "$0")"

./generate.sh
xcodebuild -project OpenSidecar.xcodeproj -scheme OpenSidecariOS \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath build-ios-unsigned CODE_SIGNING_ALLOWED=NO build

app="build-ios-unsigned/Build/Products/Release-iphoneos/WuyuDisplay.app"
test -f "$app/Info.plist"
test ! -e "$app/embedded.mobileprovision"
staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT
mkdir -p "$staging/Payload" dist
ditto "$app" "$staging/Payload/WuyuDisplay.app"
(
  cd "$staging"
  /usr/bin/zip -qry -X WuyuDisplay-iPad-unsigned.ipa Payload
)
mv "$staging/WuyuDisplay-iPad-unsigned.ipa" dist/
