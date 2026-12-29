#!/usr/bin/env python3
"""Keep the person who builds a release IPA out of it.

  clean APP   before signing: replace the home folder in file paths, drop build-machine keys
  check IPA   after packaging: fail if anything that identifies the builder is left, or
              Microsoft's Visual C++ runtime or Wine Mono is inside

Copyright notices, licences, credits and the project's own GitHub links are not touched.
Findings name the kind of detail and the file, never the detail itself.
"""
import gzip
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import zipfile
import zlib

ROOT = Path(__file__).resolve().parents[2]
MACHO = {b'\xcf\xfa\xed\xfe', b'\xca\xfe\xba\xbe'}
MACHINE_KEYS = ('BuildMachineOSBuild',)


def output(*command):
    try:
        return subprocess.run(command, capture_output=True, text=True).stdout.strip()
    except OSError:
        return ''


def home():
    path = os.environ.get('HOME', '').rstrip('/')
    if not re.fullmatch(r'/Users/[^/]+', path):
        raise SystemExit('ERROR: HOME is not /Users/<name>; cannot tell which paths are yours')
    return path


def encodings(text):
    return {text.encode(), text.encode('utf-16-le')}


def neutral(path):
    """A path of the same length, so offsets inside binaries stay valid."""
    name = path.rsplit('/', 1)[1]
    size = len(name.encode())
    return '/Users/' + ('builder' + '_' * size)[:size]


def clean(app):
    old, new = home(), neutral(home())
    if old == new:
        return
    # Only the whole folder name: /Users/sam must not match /Users/samantha.
    swaps = [(re.compile(re.escape(old.encode()) + rb'(?![A-Za-z0-9._-])'), new.encode()),
             (re.compile(re.escape(old.encode('utf-16-le')) + rb'(?![A-Za-z0-9._-]\x00)'), new.encode('utf-16-le'))]
    changed = set()
    for path in sorted(p for p in app.rglob('*') if p.is_file() and not p.is_symlink()):
        data = original = path.read_bytes()
        for pattern, replacement in swaps:
            data = pattern.sub(lambda _: replacement, data)
        if path.name == 'Info.plist':
            info = plistlib.loads(data)
            if any(key in info for key in MACHINE_KEYS):
                for key in MACHINE_KEYS:
                    info.pop(key, None)
                data = plistlib.dumps(info, fmt=plistlib.FMT_BINARY)
        if data == original:
            continue
        path.write_bytes(data)
        changed.add(path.relative_to(app).as_posix())
        # The app and its extensions are signed later; loose dylibs are not.
        if path.suffix == '.dylib' and data[:4] in MACHO:
            subprocess.run(['codesign', '--force', '--sign', '-', str(path)], check=True, capture_output=True)
    # runtime-components.py recorded these files before they were cleaned.
    manifest = app / 'runtime-build.json'
    if changed and manifest.is_file():
        content = json.loads(manifest.read_text())
        for component in content.get('components', {}).values():
            for name in changed & component['files'].keys():
                component['files'][name] = hashlib.sha256((app / name).read_bytes()).hexdigest()
        manifest.write_text(json.dumps(content, sort_keys=True, indent=2) + '\n')
    print(f'Release privacy: cleaned {len(changed)} file(s)')


def personal_details():
    """(kind, text) pairs that must not appear in a release."""
    origin = re.search(r'github\.com[:/]([^/]+)/', output('git', '-C', str(ROOT), 'remote', 'get-url', 'origin'))
    public = {origin[1].lower()} if origin else set()   # the app links to this account on purpose
    found = [('Mac user name', home().rsplit('/', 1)[1]),
             ('full name', output('id', '-F')),
             ('computer name', output('scutil', '--get', 'ComputerName')),
             ('computer name', output('scutil', '--get', 'LocalHostName')),
             ('git name', output('git', '-C', str(ROOT), 'config', 'user.name')),
             ('git email', output('git', '-C', str(ROOT), 'config', 'user.email'))]
    for name, team in re.findall(r'"([^"]+?)(?: \((\w{10})\))?"', output('security', 'find-identity', '-p', 'codesigning')):
        found.append(('signing identity', name.split(': ', 1)[-1]))
        if team:
            found.append(('signing identity', team))
    for extra in filter(None, os.environ.get('EMUPC_PRIVATE_WORDS', '').split(',')):
        found.append(('private word', extra.strip()))
    generic = re.compile(r'(mac|imac|macbook|mac ?mini|mac ?studio)([ -]?(pro|air|mini|studio))?([ -]?\d+)?', re.I)
    checks, skipped = [], []
    for kind, text in dict.fromkeys(found):
        if not text or text.lower() in public or generic.fullmatch(text):
            continue
        # A very short word turns up in any large binary by chance.
        (checks if len(text) >= 5 else skipped).append((kind, text))
    if len(home().rsplit('/', 1)[1]) < 5:
        checks.append(('home folder', home() + '/'))
    return checks, skipped


def contents(name, data):
    """The bytes, plus what is inside when they are compressed."""
    yield name, data
    if data[:2] == b'\x1f\x8b':
        try:
            yield name + ' (unpacked)', gzip.decompress(data)
        except (OSError, EOFError, zlib.error):
            raise SystemExit(f'ERROR: cannot unpack {name} to check it')


def check(ipa):
    checks, skipped = personal_details()
    patterns = [(kind, re.compile(b'|'.join(re.escape(e) for e in encodings(text)), re.I)) for kind, text in checks]
    problems = set()
    with zipfile.ZipFile(ipa) as archive:
        if archive.comment:
            problems.add('the IPA has a zip comment')
        if any(entry.extra for entry in archive.infolist()):
            problems.add('zip entries carry owner or time fields')
        for entry in archive.infolist():
            name = entry.filename
            if '/x86_64-vcruntime/' in name or '/wine-mono/' in name:
                problems.add(f'not allowed in a release: {name.split("/")[2]}')
            if name.endswith('embedded.mobileprovision'):
                problems.add(f'provisioning profile: {name}')
            for kind, pattern in patterns:
                if pattern.search(name.encode()):
                    problems.add(f'{kind} in a file name')
            data = archive.read(entry)
            if name.endswith('Info.plist') and any(k in plistlib.loads(data) for k in MACHINE_KEYS):
                problems.add(f'build machine details: {name}')
            for label, content in contents(name, data):
                for kind, pattern in patterns:
                    if pattern.search(content):
                        problems.add(f'{kind}: {label}')
        with tempfile.TemporaryDirectory() as tmp:
            for entry in archive.infolist():
                with archive.open(entry) as stream:
                    if entry.is_dir() or stream.read(4) not in MACHO:
                        continue
                binary = Path(tmp) / 'binary'
                binary.write_bytes(archive.read(entry))
                signature = subprocess.run(['codesign', '-dvv', str(binary)], capture_output=True, text=True).stderr
                if 'Authority=' in signature or re.search(r'TeamIdentifier=(?!not set)', signature):
                    problems.add(f'signed with a developer identity: {entry.filename}')
    for kind in sorted({kind for kind, _ in skipped}):
        print(f'NOTE: {kind} is too short to search for reliably; not checked')
    if problems:
        raise SystemExit('ERROR: this IPA must not be published:\n  ' + '\n  '.join(sorted(problems)))
    print(f'Release privacy: nothing identifying found ({len(checks)} details checked)')


if __name__ == '__main__':
    if len(sys.argv) != 3 or sys.argv[1] not in ('clean', 'check'):
        raise SystemExit(__doc__)
    {'clean': clean, 'check': check}[sys.argv[1]](Path(sys.argv[2]))
