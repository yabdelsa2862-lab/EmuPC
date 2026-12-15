#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
#
# Applies this repository's Madeira Dock changes (build/dock-patches/*.patch, in
# order) to the madeira-dock checkout before build/madeira-dock/build.sh builds dockhost.exe.
# The madeira-dock submodule and its repository are not changed: the patches only
# touch the working tree, and a patch already applied is skipped, so every
# build script can call this. `apply.sh --revert` takes them out again.
# See build/dock-patches/README.md.
set -eu
R="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
S="$R/madeira-dock"
# In the public repository the submodules are plain folders, so git's paths are
# relative to the repository root: --directory puts the patch under the folder.
PFX="$(git -C "$S" rev-parse --show-prefix 2>/dev/null || true)"
gapply() { if [ -n "$PFX" ]; then git -C "$S" apply --directory="${PFX%/}" "$@"; else git -C "$S" apply "$@"; fi; }
shopt -s nullglob
patches=("$R"/build/dock-patches/*.patch)
# Nothing to do without patches (and bash 3.2 under set -u rejects "${patches[@]}" when empty).
[ ${#patches[@]} -gt 0 ] || exit 0
if [ "${1:-}" = --revert ]; then
    for ((i = ${#patches[@]} - 1; i >= 0; i--)); do
        p="${patches[$i]}"
        if gapply --reverse --check "$p" 2>/dev/null; then
            gapply --reverse "$p"
            echo "dock-patches: reverted $(basename "$p")"
        fi
    done
    exit 0
fi
for p in "${patches[@]}"; do
    if gapply --reverse --check "$p" 2>/dev/null; then
        echo "dock-patches: $(basename "$p") already applied"
    elif gapply --check "$p" 2>/dev/null; then
        gapply "$p"
        echo "dock-patches: applied $(basename "$p")"
    else
        echo "dock-patches: $(basename "$p") does not apply on madeira-dock $(git -C "$S" rev-parse --short HEAD)" >&2
        exit 1
    fi
done
