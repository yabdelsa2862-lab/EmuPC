#!/usr/bin/env python3
"""Use the Windows files of the last release in a new one, except those a fix rebuilt.

  stage IPA            copy them into app/Madeira (rebuilt files are left alone)
  check IPA NEW_IPA    fail if any of them differs in NEW_IPA, apart from the rebuilt ones

EMUPC_REBUILT names the rebuilt files, separated by commas (arm64ec-windows/xtajit64.dll).
Those files ran on real devices; a full rebuild would replace all of them untested.
"""
import os
from pathlib import Path
import sys
import zipfile

ROOT = Path(__file__).resolve().parents[2]
FOLDERS = ('arm64ec-windows', 'aarch64-windows', 'i386-windows', 'vulkan', 'compat', 'd3d12', 'gl', 'nls')
APP = 'Payload/EmuPC.app/'


def files(archive):
    return {n[len(APP):]: n for n in archive.namelist()
            if n.startswith(APP) and not n.endswith('/') and n[len(APP):].split('/')[0] in FOLDERS}


def main():
    rebuilt = set(filter(None, os.environ.get('EMUPC_REBUILT', '').split(',')))
    with zipfile.ZipFile(sys.argv[2]) as old:
        names = files(old)
        if unknown := rebuilt - names.keys():
            raise SystemExit(f'ERROR: not in the last release: {sorted(unknown)}')
        if sys.argv[1] == 'stage':
            for folder in FOLDERS:   # nothing that the last release did not have
                for path in (ROOT / 'app/Madeira' / folder).rglob('*'):
                    rel = path.relative_to(ROOT / 'app/Madeira').as_posix()
                    if path.is_file() and rel not in names and path.name not in ('README.md', '.gitkeep', '.gitignore'):
                        path.unlink()
            for rel, name in names.items():
                target = ROOT / 'app/Madeira' / rel
                if rel in rebuilt:
                    if target.read_bytes() == old.read(name):
                        raise SystemExit(f'ERROR: {rel} was not rebuilt')
                    continue
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(old.read(name))
            print(f'Runtime: {len(names) - len(rebuilt)} files from the last release, {len(rebuilt)} rebuilt')
            return
        with zipfile.ZipFile(sys.argv[3]) as new:
            now = files(new)
            # Xcode signs dylibs again, so only their presence is compared.
            different = {r for r in names.keys() & now.keys()
                         if not r.endswith('.dylib') and old.read(names[r]) != new.read(now[r])}
            extra = {r for r in now.keys() - names.keys() if Path(r).name not in ('README.md', '.gitkeep', '.gitignore')}
            problems = {'missing': names.keys() - now.keys(), 'new': extra, 'changed': different - rebuilt,
                        'not rebuilt': rebuilt - different}
            if any(problems.values()):
                raise SystemExit('ERROR: Windows files do not match the last release: '
                                 + '; '.join(f'{k}: {sorted(v)[:8]}' for k, v in problems.items() if v))
    print(f'Runtime: {len(names)} files match the last release, except {", ".join(sorted(rebuilt)) or "none"}')


if __name__ == '__main__':
    main()
