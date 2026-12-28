#!/bin/zsh
# Builds EmuPC for this Mac, signed with your own Apple Development certificate, so that
# macOS keeps the Keychain permission from one build to the next. Not for publishing:
# the signature holds your name and team.
# Usage: mac/build-signed.sh <output folder>
set -euo pipefail
here=${0:A:h}
out=${1:?"Usage: mac/build-signed.sh <output folder>"}
identity=$(security find-identity -v -p codesigning | awk '/"Apple Development:/ { print $2; exit }')
[[ -n $identity ]] || { echo "No Apple Development certificate. Add one in Xcode: Settings, Accounts, Manage Certificates."; exit 1 }
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
xcodebuild -quiet -project $here/EmuPC.xcodeproj -scheme EmuPC -configuration Release \
    -derivedDataPath $out/build -destination 'platform=macOS,arch=arm64' build
app=$out/build/Build/Products/Release/EmuPC.app
codesign --force --sign $identity --timestamp=none $app/Contents/Resources/DisplayBridge.dylib
codesign --force --sign $identity --timestamp=none --options runtime $app
codesign --verify --strict --deep $app
echo $app
