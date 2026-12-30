# EmuPC for Mac

**This app is now [EmuSilicon](https://github.com/yabdelsa2862-lab/EmuSilicon), in its own repository.** New versions
are made there; the copy here is the 0.1 beta.

A native Mac app (SwiftUI, macOS 26, Apple silicon) that shows your Steam library and
runs its Windows games. Games with a Mac version open through the Mac Steam app as usual.

## Build

1. Build the Steam host: `build/madeira-dock/build.sh`, then copy `dockhost.exe` and
   `dock-notices.txt` into `mac/EmuPC/Resources/`. They are not in the repository.
2. Open `mac/EmuPC.xcodeproj` and run, or:
   `xcodebuild -project mac/EmuPC.xcodeproj -scheme EmuPC -destination 'platform=macOS,arch=arm64' test`

`mac/build-signed.sh <folder>` builds it for your own Mac with your certificate; `mac/build-public.sh <folder>`
makes the zip for other people and stops if anything in it identifies you.

## How it works

- **Sign-in and downloads** are EmuPC's own, shared with the iPhone app (`app/Madeira/SwiftSteam`).
  The sign-in is kept in the Keychain.
- **Setup** downloads Wine 11.23, DXMT 0.81 and Valve's Steam client library. Every file
  has a pinned SHA-256. All of it lives in `~/Library/Application Support/EmuPC`.
- **Playing** goes through `madeira-dock`: it loads Valve's client library without a window,
  and Valve's client checks that the account owns the game and starts it.

## Limits

- Needs Rosetta, and the Mac Steam app signed in once: the library list comes from its files.
- Games that need DirectX 12 are not supported by this DXMT.
- Games whose anti-cheat refuses Wine cannot run. The game page says so where it is known.

## Drawing and the FPS counter

`Bridge/DisplayBridge.m` is loaded only into games. It gives DXMT the window functions that this Wine build keeps private; without them a DirectX 11 game closes before drawing. It also draws the FPS counter (a game's Options, "FPS counter"), which counts the frames the game shows.

`EmuPC -preview` opens the interface without reading the Keychain and starts nothing; add `-signin` for the signed-out state.

## Games tried

| Game | Result |
|---|---|
| R.E.P.O. | Reaches its menu and keeps running, 144 FPS |
| PEAK (DirectX 11 option) | Reaches the Airport, joins an online room, about 50 FPS |

## Steam Cloud saves

Saves sync before a game starts and after it closes (`EmuPC/CloudSaves.swift`), with the comparison and transfers
of the iPhone app (`docs/STEAM_CLOUD.md`). When both sides changed, or there is no record of an earlier sync,
EmuPC asks and copies nothing until the answer. Replaced files go to `~/Library/Application Support/EmuPC/Save Backups`.
Each game can turn it off. `EmuPC -cloud-check` writes how the installed games compare to the log and copies nothing.

Games have their own Documents, Desktop and so on inside EmuPC's folder, not the Mac's.
