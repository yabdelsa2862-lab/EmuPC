#!/usr/bin/env bash
# Build EmuPC.
#   tools/emupc-build.sh            normal build      -> dist/EmuPC.ipa
#   tools/emupc-build.sh release    IPA to publish, with nothing that identifies
#                                   the builder       -> dist/EmuPC-release.ipa
#   --package-only                  reuse the native libraries that are already built
#   --version=2.1.4 --build=50      version and build number of the app
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE=normal
SCRIPT="$ROOT/tools/build-ipa.sh"
for arg in "$@"; do
  case "$arg" in
    normal|release) MODE="$arg" ;;
    --version=[0-9]*) export EMUPC_VERSION="${arg#*=}" ;;
    --build=[0-9]*) export EMUPC_BUILD="${arg#*=}" ;;
    --package-only) SCRIPT="$ROOT/tools/build/package-ipa.sh" ;;
    *) sed -n '2,7s/^# \{0,1\}//p' "${BASH_SOURCE[0]}" >&2; exit 2 ;;
  esac
done
# xcode-select may point at the command-line tools, which cannot build an app.
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app ]] && ! xcodebuild -version >/dev/null 2>&1; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
if [[ "$MODE" == release ]]; then
  export EMUPC_ANONYMOUS=1 CONFIGURATION=Release
  rm -f "$ROOT/dist/EmuPC-release.ipa"   # never leave an older one to publish by mistake
  "$SCRIPT"
  echo "Release IPA: $ROOT/dist/EmuPC-release.ipa"
else
  EMUPC_ANONYMOUS=0 "$SCRIPT"
fi
