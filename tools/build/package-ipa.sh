#!/usr/bin/env bash
set -euo pipefail
ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
DERIVED="$ROOT/app/DerivedData"
DIST="$ROOT/dist"
# EmuPC's releases are Release builds (one binary, no debug dylib); CONFIGURATION=Debug
# still works for local debugging.
CONFIGURATION="${CONFIGURATION:-Release}"
# The app ID and version the project carries (io.github.emupc.EmuPC in this repository).
BUNDLE_ID="${MADEIRA_BUNDLE_IDENTIFIER:-}"
APP="$DERIVED/Build/Products/$CONFIGURATION-iphoneos/Madeira.app"

required=(
  "$ROOT/FEX/build-ios/FEXCore/Source/libFEXCore.a"
  "$ROOT/FEX/build-ios/FEXCore/Source/libFEXCore_Base.a"
  "$ROOT/FEX/build-ios/External/fmt/libfmt.a"
  "$ROOT/FEX/build-ios/External/cephes/libcephes_128bit.a"
  "$ROOT/app/Madeira/libwineserver.a"
  "$ROOT/app/Madeira/libntdll_unix.a"
  "$ROOT/app/Madeira/libwin32u_unix.a"
  "$ROOT/app/Madeira/libdxmt_combined.a"
  "$ROOT/app/Madeira/libmadeira_rppairing.a"
)
for path in "${required[@]}"; do
  [[ -f "$path" ]] || { echo "ERROR: required build artifact missing: $path" >&2; exit 1; }
done

python3 "$ROOT/tools/build/runtime-components.py" verify all

rm -rf "$DERIVED" "$DIST/Payload"
mkdir -p "$DIST"

xcodebuild \
  -project "$ROOT/app/Madeira.xcodeproj" \
  -scheme Madeira \
  -configuration "$CONFIGURATION" \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$DERIVED" \
  ${BUNDLE_ID:+MADEIRA_BUNDLE_IDENTIFIER="$BUNDLE_ID"} \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY='' \
  build

[[ -d "$APP" ]] || { echo "ERROR: xcodebuild succeeded but Madeira.app is missing" >&2; exit 1; }

python3 "$ROOT/tools/build/runtime-components.py" bundle "$APP"

# Entitlements with the build's app ID put in: codesign does not expand Xcode's
# $(MADEIRA_BUNDLE_IDENTIFIER). The app extensions are signed before the app, each with
# its own entitlements (the memory host gets the app's memory entitlements).
APP_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Info.plist")"
ENT="$DIST/entitlements"; rm -rf "$ENT"; mkdir -p "$ENT"
expand_ent() { sed "s/\$(MADEIRA_BUNDLE_IDENTIFIER)/$APP_ID/g" "$1" > "$2"; }
expand_ent "$ROOT/app/Madeira/Madeira.entitlements" "$ENT/app.plist"
expand_ent "$ROOT/app/MadeiraJITHelper/MadeiraJITHelper.entitlements" "$ENT/jit-helper.plist"
cp "$ROOT/app/MadeiraMemoryHost/MemoryHost.entitlements" "$ENT/memory-host.plist"
/usr/libexec/PlistBuddy -c 'Add :com.apple.developer.kernel.extended-virtual-addressing bool true' \
  -c 'Add :com.apple.developer.kernel.increased-memory-limit bool true' "$ENT/memory-host.plist" 2>/dev/null || true
# Every extension carries the app's version.
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Info.plist")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Info.plist")"
for plist in "$APP"/PlugIns/*.appex/Info.plist; do
  [[ -f "$plist" ]] || continue
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" -c "Set :CFBundleVersion $BUILD" "$plist"
done
codesign --force --deep --sign - "$APP"
[[ -d "$APP/PlugIns/MadeiraJITHelper.appex" ]] && \
  codesign --force --sign - --entitlements "$ENT/jit-helper.plist" "$APP/PlugIns/MadeiraJITHelper.appex"
[[ -d "$APP/PlugIns/MadeiraMemoryHost.appex" ]] && \
  codesign --force --sign - --entitlements "$ENT/memory-host.plist" "$APP/PlugIns/MadeiraMemoryHost.appex"
# SideStore and AltStore replace this ad-hoc signature with the user's development
# signature and keep the supported entitlements.
codesign --force --sign - --entitlements "$ENT/app.plist" "$APP"
codesign --verify --deep --strict "$APP"
rm -rf "$ENT"

bundle_required=(
  "$APP/Madeira"
  "$APP/prefix-template.tar.gz"
  "$APP/arm64ec-windows/xtajit64.dll"
  "$APP/x86_64-vcruntime/vcruntime140.dll"
)
for path in "${bundle_required[@]}"; do
  [[ -e "$path" ]] || { echo "ERROR: required bundle resource missing: $path" >&2; exit 1; }
done
codesign -d --entitlements :- "$APP" 2>/dev/null | grep -q 'com.apple.security.cs.allow-jit' || {
  echo "ERROR: packaged app is missing the allow-jit entitlement" >&2
  exit 1
}

mkdir -p "$DIST/Payload"
ditto "$APP" "$DIST/Payload/EmuPC.app"
rm -f "$DIST/EmuPC.ipa"
(
  cd "$DIST"
  /usr/bin/zip -qry EmuPC.ipa Payload
)
rm -rf "$DIST/Payload"
[[ -s "$DIST/EmuPC.ipa" ]] || { echo "ERROR: failed to create IPA" >&2; exit 1; }
unzip -tq "$DIST/EmuPC.ipa" >/dev/null
python3 "$ROOT/tools/build/runtime-components.py" ipa "$DIST/EmuPC.ipa"
