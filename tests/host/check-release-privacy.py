#!/usr/bin/env python3
"""package-ipa.sh with a stand-in app: a release IPA must not identify its builder."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile

root = Path(__file__).resolve().parents[2]
if sys.platform != 'darwin':
    print('SKIP: needs macOS codesign'); raise SystemExit
HOME = os.environ['HOME']
user = HOME.rsplit('/', 1)[1]

XCODEBUILD = r'''#!/bin/bash
set -eu
echo "$*" > "$ROOT/xcodebuild.args"
A="$ROOT/app/DerivedData/Build/Products/Release-iphoneos/Madeira.app"
mkdir -p "$A/arm64ec-windows" "$A/x86_64-vcruntime" "$A/gl" "$A/PlugIns/MadeiraJITHelper.appex"
printf 'const char *p = "%s/EmuPC/app/x.c"; int main(void) { return p[0]; }' "$HOME" > "$ROOT/x.c"
clang -g "$ROOT/x.c" -o "$A/Madeira"
clang -dynamiclib "$ROOT/x.c" -o "$A/gl/x.dylib"
cp "$A/Madeira" "$A/PlugIns/MadeiraJITHelper.appex/MadeiraJITHelper"
printf 'MZ %s/wine/a.c %s-other' "$HOME" "/Users/zz" > "$A/arm64ec-windows/xtajit64.dll"
echo x > "$A/x86_64-vcruntime/vcruntime140.dll"
echo "Copyright 2026 Will Faust" > "$A/LICENSE.txt"
echo "${LEAK:-clean}" | gzip > "$A/prefix-template.tar.gz"
for pair in "$A:Madeira:APPL" "$A/PlugIns/MadeiraJITHelper.appex:MadeiraJITHelper:XPC!"; do
  IFS=: read -r dir exe type <<< "$pair"
  /usr/libexec/PlistBuddy -c "Add :CFBundleExecutable string $exe" -c "Add :CFBundleIdentifier string test.$exe" \
    -c "Add :CFBundlePackageType string $type" -c 'Add :CFBundleShortVersionString string 1' \
    -c 'Add :CFBundleVersion string 1' -c 'Add :BuildMachineOSBuild string 99Z999' "$dir/Info.plist" >/dev/null
done
'''
COMPONENTS = '''import hashlib, json, sys
from pathlib import Path
if sys.argv[1] == 'bundle':
    app = Path(sys.argv[2]); names = ['arm64ec-windows/xtajit64.dll', 'gl/x.dylib']
    (app / 'runtime-build.json').write_text(json.dumps({'components': {'windows': {'files': {
        n: hashlib.sha256((app / n).read_bytes()).hexdigest() for n in names}}}}))
'''

with tempfile.TemporaryDirectory(prefix='emupc-privacy-') as tmp:
    tree = Path(tmp).resolve() / 'EmuPC'
    for name in ['tools/emupc-build.sh', 'tools/build/package-ipa.sh', 'tools/build/release-privacy.py',
                 'app/Madeira/Madeira.entitlements', 'app/MadeiraJITHelper/MadeiraJITHelper.entitlements',
                 'app/MadeiraMemoryHost/MemoryHost.entitlements']:
        (tree / name).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(root / name, tree / name)
    (tree / 'tools/build/runtime-components.py').write_text(COMPONENTS)
    for lib in re.findall(r'"\$ROOT/([^"]+\.a)"', (tree / 'tools/build/package-ipa.sh').read_text()):
        (tree / lib).parent.mkdir(parents=True, exist_ok=True)
        (tree / lib).write_text('x')
    (tree / 'bin').mkdir()
    (tree / 'bin/xcodebuild').write_text(XCODEBUILD)
    (tree / 'bin/xcodebuild').chmod(0o755)
    git = ['git', '-C', str(tree), '-c', 'user.name=t', '-c', 'user.email=t@example.com']
    subprocess.run([*git, 'init', '-q'], check=True)
    subprocess.run([*git, 'commit', '-q', '--allow-empty', '-m', 'x'], check=True,
                   env=dict(os.environ, GIT_COMMITTER_DATE='2026-01-02T03:04:06Z'))

    def build(*args, **env):
        return subprocess.run([str(tree / 'tools/emupc-build.sh'), '--package-only', *args], capture_output=True, text=True,
                              env=dict(os.environ, ROOT=str(tree), PATH=f"{tree / 'bin'}:{os.environ['PATH']}", **env))

    release, normal = tree / 'dist/EmuPC-release.ipa', tree / 'dist/EmuPC.ipa'
    result = build('release', '--version=9.8.7', '--build=65')
    assert {'MARKETING_VERSION=9.8.7', 'CURRENT_PROJECT_VERSION=65'} <= set((tree / 'xcodebuild.args').read_text().split())
    assert result.returncode == 0, result.stdout + result.stderr
    assert release.is_file() and not normal.exists()
    with zipfile.ZipFile(release) as ipa:
        app = 'Payload/EmuPC.app/'
        for entry in ipa.infolist():
            assert user.encode() not in ipa.read(entry), entry.filename
            assert not entry.extra and entry.date_time == (2026, 1, 2, 3, 4, 6), entry
        assert b'/Users/zz-other' in ipa.read(app + 'arm64ec-windows/xtajit64.dll')
        assert b'Will Faust' in ipa.read(app + 'LICENSE.txt')
        assert 'BuildMachineOSBuild' not in plistlib.loads(ipa.read(app + 'Info.plist'))
        for name, sha in json.loads(ipa.read(app + 'runtime-build.json'))['components']['windows']['files'].items():
            assert hashlib.sha256(ipa.read(app + name)).hexdigest() == sha, name
        ipa.extractall(tree / 'out')
    subprocess.run(['codesign', '--verify', '--deep', '--strict', str(tree / 'out' / app)], check=True)
    subprocess.run(['codesign', '--verify', '--strict', str(tree / 'out' / app / 'gl/x.dylib')], check=True)
    print('PASS release: paths, machine keys, zip fields and times cleaned; credits, hashes and signatures intact')

    result = build('release', LEAK=f'made by {user}')
    assert result.returncode != 0 and 'Mac user name' in result.stderr, result.stdout + result.stderr
    assert not release.exists() and not normal.exists()
    result = build('release', LEAK='call me Zorblax', EMUPC_PRIVATE_WORDS='zorblax')
    assert result.returncode != 0 and 'private word' in result.stderr
    print('PASS a detail left inside a compressed file stops the release and removes the IPA')

    result = build()
    assert result.returncode == 0, result.stdout + result.stderr
    with zipfile.ZipFile(normal) as ipa:
        assert HOME.encode() in ipa.read('Payload/EmuPC.app/Madeira')
    assert not release.exists()
    print('PASS normal build is unchanged')
