# Madeira's FEX patches

Changes to FEX that Madeira needs and that live in this repository, not in
the FEX submodule's repository. `apply.sh` applies them, in file-name order,
to the FEX working tree before `build/fex-arm64ec/build.sh` and
`build/fex-wow64/build.sh` build `xtajit64.dll` and `xtajit.dll`; it skips a
patch that is already applied, and `apply.sh --revert` takes them out. The
FEX submodule pin does not change.

These patches are for Madeira only and are not to be sent to FEX-Emu.

| Patch | What it fixes |
|---|---|
| `0001-windows-ios-smc-traps-per-16k-host-page.patch` | Self-modifying-code write traps per 16 KB iOS host page, both modules (The Escapists 2, Project Zomboid) |
| `0002-windows-ios-smc-straddling-writes.patch` | A write that crosses into the next page untraps that page too; it used to fault forever at one address (R.E.P.O. froze loading a level; Project Zomboid stayed black with sound) |
| `0003-ios-split-lock-atomics-inline.patch` | An atomic whose operand crosses a 16-byte boundary is done inline instead of trapping, both modules; `MADEIRA_FEX_SPLIT_LOCK=0` keeps the trap (Far Cry 4, Ubisoft Connect) |
| `0004-jit-restart-clears-rip-table.patch` | When a block is compiled again with longer branches, the first attempt's address table is dropped; it named the instruction after the one that faulted, and Java died on its own null checks (Project Zomboid, #28) |

A patch must apply on the current FEX pin. When the pin moves, rebase the
patches onto it (or drop a patch the new pin already covers).
