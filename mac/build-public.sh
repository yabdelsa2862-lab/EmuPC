#!/bin/zsh
# Builds the copy of EmuPC for Mac that other people download: no certificate, no local
# paths. Fails when anything in it could identify the person who built it.
# Usage: mac/build-public.sh <output folder>      -> <output folder>/EmuPC-Mac.zip
set -euo pipefail
here=${0:A:h}
out=${1:?"Usage: mac/build-public.sh <output folder>"}; mkdir -p $out; out=${out:A}
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
[[ -f $here/EmuPC/Resources/dockhost.exe && -f $here/EmuPC/Resources/dock-notices.txt ]] || { echo "dockhost.exe or its notices are missing (see README.md)"; exit 1 }
xcodebuild -quiet -project $here/EmuPC.xcodeproj -scheme EmuPC -configuration Release -derivedDataPath $out/build \
    -destination 'generic/platform=macOS' DEBUG_INFORMATION_FORMAT=dwarf \
    OTHER_SWIFT_FLAGS="-file-prefix-map ${here:h}=/emupc -file-prefix-map $out=/emupc" \
    OTHER_CFLAGS="-ffile-prefix-map=${here:h}=/emupc -ffile-prefix-map=$out=/emupc" build > $out/build.log 2>&1 \
    || { grep error: $out/build.log; exit 1 }
app=$out/EmuPC.app
[[ ! -e $app ]] || rm -r $app
ditto --norsrc --noextattr --noacl $out/build/Build/Products/Release/EmuPC.app $app
[[ -f $app/Contents/Resources/dockhost.exe && -f $app/Contents/Resources/DisplayBridge.dylib ]] || { echo "The app is incomplete"; exit 1 }
strip -x $app/Contents/MacOS/EmuPC $app/Contents/Resources/DisplayBridge.dylib 2>/dev/null
plutil -remove BuildMachineOSBuild $app/Contents/Info.plist
codesign -f -s - $app/Contents/Resources/DisplayBridge.dylib 2>/dev/null
codesign -f -s - --options runtime $app 2>/dev/null
codesign --verify --strict --deep $app

python3 -I - $app $out ${here:h} <<'PY'
import getpass, os, re, socket, subprocess, sys
app, out, repo = sys.argv[1:]
words = {getpass.getuser(), os.path.expanduser('~'), out, repo, socket.gethostname().split('.')[0]}
words |= {w for w in subprocess.run(['id', '-F'], capture_output=True, text=True).stdout.split() if len(w) > 3}
certs = subprocess.run(['security', 'find-identity', '-p', 'codesigning'], capture_output=True, text=True).stdout
words |= set(re.findall(r'\(([A-Z0-9]{10})\)', certs))
pem = subprocess.run(['security', 'find-certificate', '-c', 'Apple Development', '-p'], capture_output=True).stdout
if pem:
    subject = subprocess.run(['openssl', 'x509', '-noout', '-subject'], input=pem, capture_output=True).stdout.decode()
    words |= set(re.findall(r'(?:OU|UID) ?= ?([A-Z0-9]{10})', subject))
bad = []
for folder, _, files in os.walk(app):
    for name in files:
        data = open(os.path.join(folder, name), 'rb').read().lower()
        for word in words:
            low = word.lower()
            if low and (low.encode() in data or low.encode('utf-16-le') in data): bad.append(name)
if bad: sys.exit('ERROR: something that identifies you is in ' + ', '.join(sorted(set(bad))))
print(f'Privacy check passed ({len(words)} things looked for)')
PY
rm -f $out/EmuPC-Mac.zip
ditto -c -k --norsrc --noextattr --noacl --keepParent $app $out/EmuPC-Mac.zip
shasum -a 256 $out/EmuPC-Mac.zip | sed "s|$out/||"
