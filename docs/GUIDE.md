# EmuPC guide: how to do things

Short how-tos for everyday EmuPC use. If EmuPC isn't installed yet, start with **[Setup](https://yabdelsa2862-lab.github.io/EmuPC/setup.html)**. This guide is also on the website: **[How-to guide](https://yabdelsa2862-lab.github.io/EmuPC/guide.html)**.

- [Turn on JIT](#turn-on-jit)
- [Get games](#get-games)
- [Play a game](#play-a-game)
- [Use a controller](#use-a-controller)
- [Use touch controls](#use-touch-controls)
- [Change a game's settings](#change-a-games-settings)
- [Steam and Madeira Dock](#steam-and-madeira-dock)
- [Back up and restore saves](#back-up-and-restore-saves)
- [Put a game on the Home Screen](#put-a-game-on-the-home-screen)
- [Give EmuPC more memory](#give-emupc-more-memory)
- [Keep EmuPC signed and up to date](#keep-emupc-signed-and-up-to-date)
- [When a game doesn't work](#when-a-game-doesnt-work)

EmuPC has three tabs at the bottom: **Library** (your games), **Download games** (your stores) and **Settings**.

## Turn on JIT

Windows games need JIT, and iOS turns it off whenever EmuPC closes.

1. Open EmuPC.
2. Tap **Enable JIT**. Built-in StikJIT and StikDebug both need **LocalDevVPN** connected.
3. Wait for the message that JIT is on, then play.

First time? The setup that opens on the first launch walks you through it. You can open it again with **Settings › Run setup again**. To change the method later, use **Settings › JIT**:

- **Built-in StikJIT** needs no other app. Pair in EmuPC (iOS 27) or import a pairing file made on a computer.
- **StikDebug** needs the StikDebug app installed with its own pairing file.

More detail: [JIT.md](JIT.md).

## Get games

**From a store.** Sign in under **Settings** (**Steam and Dock**, **GOG**, **Epic Games**, **EA app** or **itch.io**). Then open **Download games**, pick a game you own and download it. It appears in your **Library** when it's done.

**A game you already have.**

1. With the Files app, copy the game's whole folder into **On My iPhone › EmuPC › wine › drive_c** (On My iPad on an iPad).
2. In **Library**, tap **+** (Add executable).
3. Pick the game's `.exe`.

**Installers and launchers** (setup.exe, Ubisoft Connect, Battle.net and similar) run in the Windows desktop. Open **Desktop** in the Library, run the installer there, then add the installed `.exe` with **+**.

## Play a game

1. Turn on JIT.
2. In **Library**, tap the game to open **Game details**.
3. Tap **Play**.

While a game runs, the **menu button** on screen opens the in-game menu. From there you can:

- set up touch controls;
- see the performance overlay;
- tap **Why is it slow?** for what is holding the game back right now;
- quit the game.

The first launch of a game is often the slowest, because EmuPC is preparing its code and shaders.

## Use a controller

1. Pair the controller in iOS: **Settings › Bluetooth** (or plug it in).
2. Check it in EmuPC: **Settings › Controllers › Test a controller**. Every button you press lights up. If it shows up there, it works in games.
3. If one game doesn't react, open its **Game details › Controls** and try the other controller mode (XInput or DirectInput).

The Steam Controller and phones used as a remote pad are also under **Settings › Controllers**.

## Use touch controls

Without a controller, start the game, open the in-game menu and tap **Set up touch controls for this game**. EmuPC lays out buttons for that game. You can move them, resize them and change their opacity, and they're saved per game.

## Change a game's settings

Open the game in **Library**. **Game details** groups its switches into pages:

- **Display**: resolution, FPS limit, MetalFX, frame generation.
- **Controls**: controller mode, touch controls, gyro.
- **Launch**: start directly or in the Windows desktop.
- **Compatibility**: AVX and AVX2, the graphics card the game sees, Pause threads fully, and more.
- **Steam**: how the game starts through Steam, game version, Steam Cloud.
- **Advanced › This game's config**: settings lines for this game only. Paste lines here when a guide or a helper tells you to.

**Reset to Recommended** at the bottom of Game details puts back EmuPC's tested settings for that game.

## Steam and Madeira Dock

- Sign in under **Settings › Steam and Dock**. Steam games then show in **Download games**.
- **Madeira Dock** runs Steam's own client parts next to the game. Most Steam games need it: anything with Steam DRM, achievements, multiplayer or Workshop items.
- **Steam Cloud** saves sync before and after you play.
- If a Steam game says files are missing or broken, use **Repair installed files** on its Steam page.

More: [MADEIRA_DOCK.md](MADEIRA_DOCK.md), [STEAM_CLOUD.md](STEAM_CLOUD.md), [STEAM_WORKSHOP.md](STEAM_WORKSHOP.md).

## Back up and restore saves

Under **Settings › Saves and backups**:

- **Back up saves** makes one file with your games' saves. Keep it in iCloud Drive or on a computer.
- **Restore saves from a backup…** puts saves back from that file. It replaces the saves EmuPC has now.

Back up before you delete EmuPC or move to another device. Deleting EmuPC deletes everything inside it: games, saves and settings.

## Put a game on the Home Screen

Open the game's **Game details** and tap **Add to Home Screen**. The icon opens EmuPC and starts that game.

## Give EmuPC more memory

Big games need two extra permissions on EmuPC's App ID: the **increased memory limit** and **extended virtual addressing**.

1. Add them with GetMoreRam (or a sideloading tool that sets them).
2. Re-sign and reinstall EmuPC.
3. Check the **Memory+** badge in Settings. It turns green when both are on.

If iOS closes a heavy game for using too much memory, **Auto-fit** makes that game lighter before its next launch.

## Keep EmuPC signed and up to date

- With a free Apple ID, apps stay signed for 7 days. Refresh EmuPC in your sideloading app before then; EmuPC reminds you.
- To update, install the new IPA from the [Download page](https://yabdelsa2862-lab.github.io/EmuPC/download.html) or [Releases](https://github.com/yabdelsa2862-lab/EmuPC/releases) over the old one. Your games and saves stay.
- Only download EmuPC from the website or its GitHub releases.

## When a game doesn't work

1. Try **Reset to Recommended** in the game's Game details.
2. Right after it goes wrong, open the game's page and tap **Get Help from Claude**. It packs the logs and a guide for Claude. Start a new chat in the Claude app, attach them and say what happened; it answers with one fix at a time.
3. Still stuck? Open an issue on [EmuPC's GitHub](https://github.com/yabdelsa2862-lab/EmuPC/issues). Say what you did and what you saw, and attach **madeira-log.txt**, **madeira-last-game-log.txt** and **madeira-summary.txt** from Get Help from Claude.

More answers: [FAQ](https://yabdelsa2862-lab.github.io/EmuPC/faq.html).
