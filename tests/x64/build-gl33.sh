#!/bin/bash
# Build the OpenGL 3.3 acceptance test (gl33-x64.c) into app/Madeira/x86_64-opengl/,
# beside the Mesa driver it tests. Settings > Add graphics tests puts it in the library.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CC="$ROOT/toolchains/llvm-mingw-20260421-ucrt-macos-universal/bin/x86_64-w64-mingw32-clang"
"$CC" -O2 -Wall -s -ffile-prefix-map="$ROOT"=. -Wl,--no-insert-timestamp \
    -o "$ROOT/app/Madeira/x86_64-opengl/gl33-x64.exe" "$ROOT/tests/x64/gl33-x64.c" -lopengl32 -lgdi32 -luser32
