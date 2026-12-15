#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
#
# Applies this repository's DXMT changes (build/dxmt-patches/*.patch, in
# order) to the dxmt checkout before build/dxmt-ios/build.sh, build/wine-i386/build.sh and build/windows-runtime/build.sh build DXMT.
# The dxmt submodule and its repository are not changed: the patches only
# touch the working tree, and a patch already applied is skipped, so every
# build script can call this. `apply.sh --revert` takes them out again.
# See build/dxmt-patches/README.md.
set -eu
R="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
S="$R/dxmt"
# In the public repository the submodules are plain folders, so git's paths are
# relative to the repository root: --directory puts the patch under the folder.
PFX="$(git -C "$S" rev-parse --show-prefix 2>/dev/null || true)"
gapply() { if [ -n "$PFX" ]; then git -C "$S" apply --directory="${PFX%/}" "$@"; else git -C "$S" apply "$@"; fi; }
shopt -s nullglob
patches=("$R"/build/dxmt-patches/*.patch)
# Nothing to do without patches (and bash 3.2 under set -u rejects "${patches[@]}" when empty).
[ ${#patches[@]} -gt 0 ] || exit 0
if [ "${1:-}" = --revert ]; then
    for ((i = ${#patches[@]} - 1; i >= 0; i--)); do
        p="${patches[$i]}"
        if gapply --reverse --check "$p" 2>/dev/null; then
            gapply --reverse "$p"
            echo "dxmt-patches: reverted $(basename "$p")"
        fi
    done
    exit 0
fi
# The public repository's dxmt folder already carries every patch (later patches
# change lines of earlier ones, so each one alone no longer reverse-applies).
if [ -f "$S/.dxmt-patches-applied" ]; then
    echo "dxmt-patches: dxmt already carries build/dxmt-patches (dxmt/.dxmt-patches-applied)"
    exit 0
fi
for p in "${patches[@]}"; do
    if gapply --reverse --check "$p" 2>/dev/null; then
        echo "dxmt-patches: $(basename "$p") already applied"
    elif gapply --check "$p" 2>/dev/null; then
        gapply "$p"
        echo "dxmt-patches: applied $(basename "$p")"
    else
        echo "dxmt-patches: $(basename "$p") does not apply on dxmt $(git -C "$S" rev-parse --short HEAD)" >&2
        exit 1
    fi
done
