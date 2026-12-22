# x86_64-opengl

Desktop OpenGL for x64 games: OpenGL → D3D12 (Mesa) → madeira_d3d12 → Metal.

`build/mesa-d3d12/build.sh` writes these files here. They are not tracked:

| File | What it is | Licence |
|---|---|---|
| `opengl32.dll`, `libgallium_wgl.dll` | Mesa 26.2.4, Windows x64 D3D12 driver, built from pinned source with `build/mesa-d3d12/patches/` | MIT (`LICENSES/MIT-Mesa.txt`) |
| `gl33-x64.exe` | OpenGL 3.3 acceptance test (`tests/x64/build-gl33.sh`) | GPL-3.0-or-later |

At session start `WineProcessBridge.m` links each `*.dll` here into `system32`
over Wine's builtin `opengl32.dll`, a stub whose every call fails.
It is opt-in per game: Game details > Compatibility > Newer OpenGL, or
`env.MADEIRA_OPENGL = mesa` in the game's config.
If this folder is empty, nothing changes. Microsoft's `dxil.dll` is not needed.
