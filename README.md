<p align="center"><img src="docs/assets/banner.png" alt="EmuPC: your PC games on iPhone and iPad" width="100%"></p>

# EmuPC: PC emulator for iPhone and iPad

[![Latest release](https://img.shields.io/github/v/release/yabdelsa2862-lab/EmuPC?label=release)](https://github.com/yabdelsa2862-lab/EmuPC/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/yabdelsa2862-lab/EmuPC/total?label=downloads)](https://github.com/yabdelsa2862-lab/EmuPC/releases)
[![Stars](https://img.shields.io/github/stars/yabdelsa2862-lab/EmuPC?style=flat)](https://github.com/yabdelsa2862-lab/EmuPC/stargazers)
[![License: GPL-3.0](https://img.shields.io/badge/license-GPL--3.0-blue)](LICENSE)

**Play Windows PC games on your iPhone or iPad, with no jailbreak.** EmuPC is a
free, open-source PC and Windows emulator for iOS and iPadOS (IPA): it runs real Windows games
from **Steam**, **GOG**, **Epic Games**, **EA app**, **itch.io** and **Amazon Games** inside a
single app, with **DirectX 9, 10, 11 and 12** drawn through Metal and a
console-style home screen built for a controller.

- **[⬇ Download EmuPC 2.0](https://github.com/yabdelsa2862-lab/EmuPC/releases/latest)** (IPA)
- **AltStore / SideStore source:** `https://yabdelsa2862-lab.github.io/EmuPC/source.json`
  (add it once and EmuPC updates itself)
- **Website and setup guide:** [yabdelsa2862-lab.github.io/EmuPC](https://yabdelsa2862-lab.github.io/EmuPC/)
- **Which games run:** [tested games and player reports](https://yabdelsa2862-lab.github.io/EmuPC/games.html)
- **How-to guide:** [docs/GUIDE.md](docs/GUIDE.md) (also [on the website](https://yabdelsa2862-lab.github.io/EmuPC/guide.html)):
  JIT, getting and playing games, controllers, touch controls, game settings,
  Steam, saves, memory and what to do when a game doesn't work

Sideload it with SideStore, AltStore or Sideloadly, and turn on JIT with
StikDebug or the built-in helper ([how](#faq)). Play with an Xbox, PlayStation
(DualSense), MFi or Steam Controller, touch controls, or a keyboard and mouse.

EmuPC is built on [Madeira](https://github.com/willfaust/Madeira) by Will Faust
and its contributors. It keeps Madeira's engine (the FEX-Emu x86 emulator,
Wine, DXMT and Madeira's Direct3D 12 runtime) and adds its own interface,
stores and quality-of-life features on top.

If EmuPC runs your games, **give it a ⭐ star** at the top of this page. It helps
other people find it.

> [!NOTE]
> EmuPC is an experimental, personal project. Many games start and some play
> well, but performance and compatibility vary from game to game.

> **Tested on an iPhone 16 Pro Max** (8 GB, iOS 27) and an **iPad Air 4**
> (4 GB, iPadOS 27). Other recent iPhones and iPads should work; devices with
> 4 GB of memory get a low-memory profile and run lighter games.

## Screenshots

<p align="center">
  <img src="docs/screenshots/home.jpg" alt="Home: jump back in to your last game" width="49%">
  <img src="docs/screenshots/store.jpg" alt="Store: Steam, GOG and Epic in one place" width="49%">
</p>
<p align="center">
  <img src="docs/screenshots/guide.jpg" alt="The guide, opened with the Xbox button" width="49%">
  <img src="docs/screenshots/download.jpg" alt="A store page while downloading, with the compatibility estimate" width="49%">
</p>

### In game

<p align="center">
  <img src="docs/screenshots/ets2-title.jpg" alt="Euro Truck Simulator 2 running at 60 FPS on an iPhone with MetalFX" width="49%">
  <img src="docs/screenshots/ets2-drive.jpg" alt="Euro Truck Simulator 2 in the cab at 60 FPS on iPhone 16 Pro Max in EmuPC 2.0" width="49%">
</p>
<p align="center">
  <img src="docs/screenshots/quake2.jpg" alt="Quake II PC game running at 72 FPS on an iPhone 16 Pro Max in EmuPC" width="49%">
  <img src="docs/screenshots/quake2-action.jpg" alt="Quake II Windows version played with a controller on iPhone" width="49%">
</p>
<p align="center">
  <img src="docs/screenshots/mecha-chameleon.jpg" alt="Steam game Mecha Chameleon running on iPhone with EmuPC" width="49%">
  <img src="docs/screenshots/launching.jpg" alt="EmuPC starting Euro Truck Simulator 2 from Steam on iPhone" width="49%">
</p>
<p align="center">
  <img src="docs/screenshots/repo-launch.jpg" alt="Launching R.E.P.O. from Steam inside EmuPC" width="70%">
</p>

| | |
|---|---|
| **Home** | Jump back in to your last game, with your library underneath. |
| **Store** | Steam, GOG and Epic Games together, with filters and compatibility badges. |
| **Guide** | The Xbox button opens it from anywhere: profile, store, settings, restart. |
| **Store page** | Download progress, download versus installed size, and whether it will run. |

## New in 2.0.9

- **Mods:** a new Mods tab (and Mods on the controller home and in the Xbox button menu) finds mods for your games on Thunderstore, the Hollow Knight community's mod list and Steam Workshop. **Get** adds a mod and everything it needs, such as BepInEx; turn mods on and off or remove them, and the game's own files come back. You can also add a .zip, .7z, .dll or folder yourself (#3).
- **Play with friends:** import a profile code from r2modman or the Thunderstore Mod Manager to get the same mods, versions and settings as your friend.

## New in 2.0.8

- **Amazon Games (Prime Gaming):** sign in with your Amazon account, see your games, and download, update, repair and start them. EmuPC gives each game what the Amazon Games app normally would, so there is no Amazon launcher to install.
- **Controllers in SDL games (such as Hades):** SDL2 and SDL3 games now see your controller. SDL's raw-input mode skipped EmuPC's pads (#3).
- **Player reports:** a game's details page shows how it runs for other players, and **Report how it runs** opens a short GitHub form with the game, your result, your device and EmuPC's version filled in. Reports show on the [Games page](https://yabdelsa2862-lab.github.io/EmuPC/games.html#reports).

## New in 2.0.7

- **Controllers in 32-bit `XInput1_4` games (such as Hades):** rebuilt the 32-bit `XInput` DLLs (`xinput1_4`, `xinput1_1`, `xinput1_2`, `xinputuap`) with EmuPC's controller support, so 32-bit games see your controller out of the box (#3).
- **Steam Families labels:** games shared by a family member show a **Family** badge in Download games and explain Steam's one-player family rule on the game's page.

## New in 2.0.6

- StikDebug works again inside LiveContainer (it showed as "Not detected" there in 2.0.4 and 2.0.5).

## New in 2.0.5

- **PlayStation controller (HID)** in a game's Controls: a PlayStation pad reaches the game as a DualSense, for games that miss it as an Xbox pad.
- Repeated lines in a game's settings, left by older builds, are removed.
- Programs with their own code generator that stop with "can't protect" can use `env.MADEIRA_X64_RWX_PLAIN = 1`.

## New in 2.0.4

- First-run setup no longer ends right after you agree to the terms; it goes on to JIT, sign-in and the runtimes.
- Setup and Settings › JIT say when StikDebug isn't installed, and offer Built-in StikJIT instead.
- When the system gives EmuPC too little address space (iPadOS 26 without extended virtual addressing), the log summary says so and what fixes it.

## New in 2.0.3

- **GTA V Enhanced reaches Story Mode** on an iPhone 16 Pro Max (8 GB). It plays, slowly, on the Minimum preset.
- The Rockstar Games Launcher works again with Social Club 2.4.0.302, and its browser no longer crashes or uses up memory.
- A game's settings file no longer collects the same OpenGL line over and over.

## New in 2.0

- **Liquid Glass console home**, UI sounds, and **iPhone games** in your library.
- **Auto-fit**: if iOS closes a game for using too much memory, EmuPC makes it lighter for next time (smaller textures, then a lower resolution, then 30 FPS), with one-tap Undo.
- **Why is it slow?**: a two-second check from the in-game menu (JIT, heat, Low Power Mode, memory, FPS cap, resolution) with one-tap fixes.
- **Set up touch controls for this game**: reads the game's own key bindings and builds a touch layout around them.
- **Setups from other players**: setups that worked on devices like yours, and a button to share your own.
- **Instant replay**: save the last 30 seconds of a game to Photos.
- **Second screen**: another phone on the same Wi-Fi becomes a trackpad and hotkeys.
- **iPhone Duo**: working bottom bar, screen-shaped resolutions that follow the fold, and laptop mode (half open and sideways: game on top, trackpad and keys below).
- **Test a controller**, signing-expiry reminders, and DXMT texture fixes for heavy games.

## What EmuPC adds

### A console home screen (2.0 Liquid Glass redesign)
- **SteamOS × visionOS Liquid Glass interface**: a controller-first console home
  combining SteamOS Big Picture navigation with floating visionOS-style Liquid
  Glass panels, specular rims, luminous accent focus halos, smooth spring
  animations and haptics over the selected game's blurred hero art.
- **Console app tiles on Home**: **Store** and **Settings** sit right on your
  Home shelf as floating Liquid Glass app tiles (like Xbox / PlayStation), with
  a clean top bar (optional LB/RB tab bar still available in Settings).
- **Game card & metadata pill**: a floating glass metadata capsule under your
  focused cover; press **A** to expand into a floating Liquid Glass card with
  description, developer, last played, install size, and accent **Play** /
  **Settings** buttons.
- **Floating Guide & In-Game Guide**: press the **Xbox / Home button** (or
  View + Menu) for a floating rounded Liquid Glass sidebar with Profile, Home,
  Store, Friends, Settings, Wi-Fi controllers and Restart — or during gameplay
  for Resume, **Quit game**, **Microphone mute** (also **X** in the guide,
  **View + D-pad Down** in-game, or tap the live level pill), FPS limit,
  performance overlay and touch controls.
- **Two-pane Liquid Glass Store & Settings**: floating glass filter rail and
  16:9 store tiles with frosted store/compatibility badges, plus a two-pane
  glass Settings layout, Liquid Glass Onboarding and launch screen, and a
  unified zero-lag ambient Liquid Glass Touch Library, Downloads and Settings
  (keeping the animated ambient cover glow).
- **Subtle UI sound effects**: synthesized, zero-latency console ticks and
  chimes as you navigate (respects the silent switch, toggleable in Settings ›
  Theme).
- **Controller keyboard**: when a game asks for text, click both sticks (L3 + R3) or open *Keyboard* from the
  in-game guide and type with the controller, symbols and @ included (A types, B deletes, Y space,
  X Shift, Menu Enter). Without a controller the iOS keyboard opens instead.
- **Battery at a glance**: your iPhone or iPad battery and your controller's,
  next to the clock and in the guides.
- **Close EmuPC** from the guide, without reaching for the screen.
- **Themes**: accent colours, animated backgrounds (waves, orbs, aurora,
  particles, glow) or your own photo, and a startup animation.
- **Profile**: name, a photo or built-in avatar, and a profile page with your
  games, installed size, last played and connected stores. Set up during onboarding.
- Layout that fills the screen edge to edge and keeps clear of the Dynamic Island.

### Steam friends and invites
- **Friends list** with who is online and what they are playing.
- **Game invites**: invites from your friends show up in EmuPC; **Join** starts
  the game straight into your friend's lobby.
- **Overlay while playing**: open your friends from the in-game guide and join
  or accept invites without leaving the game, like the Steam overlay.
- **Fully controller-driven**: move through invites and friends with the D-pad,
  A to join, Y to invite, X to refresh, B to close.

### Stores
- **Steam**, **GOG**, **Epic Games**, **EA app**, **itch.io** and **Amazon Games** games in one
  place, with filters (all, per store, ready to play, offline only, downloading).
- **Steam extras**: achievements (a list per game and a banner when one
  unlocks), owned **DLC** downloads with a switch per DLC, **Steam Workshop**
  items, **beta branches** (with beta codes), and downloads from a PC on the
  same Wi-Fi instead of the internet.
- **GOG**: sign in, download, repair and update owned games with their DLC.
  EmuPC stands in for GOG Galaxy while a game runs, so Galaxy achievements and
  stats work.
- **Epic Games**: sign in (including passkeys through Safari), install owned
  games, and launch them signed in.
- **EA app**: sign in, download and start your EA games without the EA app.
- **itch.io**: your bought and claimed games, plus free ones, with .7z archives
  unpacked for you.
- **Amazon Games**: sign in, then download, update, repair and start your
  Amazon games (including Prime Gaming claims) without the Amazon Games app.
- **Store pages** with screenshots you can open full screen (and browse with
  the controller), description, size and requirements.
- **Compatibility estimates** for every game, with precise anti-cheat labels
  (*Might work*, *Offline only*, *Won't run*) so you know before downloading.
  Steam games also show their [ProtonDB](https://www.protondb.com) rating: how
  they run under Wine on Linux PCs, which EmuPC builds on too.
- Clear sizes: what a game **downloads** versus how much **space it needs**,
  and a download ETA down to the second.
- Store pages and art cached, so they open instantly the second time.

### Running games
- **OpenGL games**: games that draw with OpenGL (Geometry Dash, Quake II's
  OpenGL renderer and other older or indie titles) run through
  [gl4es](https://github.com/ptitSeb/gl4es) on iOS's OpenGL ES, shown with Metal.
  EmuPC turns it on by itself for those games. Geometry Dash plays at 60 FPS on
  an iPhone 16 Pro Max and runs on an iPad Air 4 (4 GB).
- **Current Steam client**: EmuPC installs Valve's current 64-bit Steam client
  components and updates older installs automatically, so games built with
  newer Steamworks versions start.
- **Session doctor**: explains crashes after the fact, warns on low memory, and a
  **heat guard** drops games to 30 FPS while the phone is hot.
- **Reopen after a close**: if EmuPC closes or crashes, a notification brings it
  back. A Shortcuts action, *"Did EmuPC close by itself?"*, can reopen it
  automatically.
- **Direct3D 8 games** run through [d3d8to9](https://github.com/crosire/d3d8to9).
- **Euro Truck Simulator 2** and other games with tiny start-up windows now fill
  the screen.
- Fixes for games with anti-tamper protection and for Unity games that pause
  their own threads.
- Per-game **graphics presets**, an Unreal Engine fix, a fast CPU mode and known
  profiles for specific games.
- **Easier game deletion** from the library and details page.
- **Low-memory profile** for 4 GB devices such as the iPad Air 4: a smaller JIT
  pool, a lighter video memory budget, a swap file and 30 FPS for new games,
  switched on by itself (Settings › General).
- **Microphone in games**: voice chat in games that support it (Steam voice,
  proximity chat) hears your iPhone's microphone or your headset's. iOS asks
  for the microphone the first time a game listens.
- **Your music while you play**: game sound mixes with your music instead of
  stopping it, and the guide shows the Apple Music song with play, pause and skip
  on the controller.
- **Gyro aim and turbo**: aim by tilting the phone or controller, and hold-to-repeat
  buttons, from the session menu.
- **Keeps running in the background**: games and downloads carry on for a while
  when you switch apps or lock the screen.
- **Runtimes set up for you**: Microsoft's Visual C++ 2015-2022 runtime (from
  Microsoft's own installers, checksum-pinned) and Wine Gecko for launchers that
  show web pages.
- **Share a game's setup** as a file or text; the other device applies it in a tap.
- **Graphics card the game sees**: a per-game choice for games that refuse
  unknown GPUs.
- **Wi-Fi controllers**: other phones on your network join as players 2–4.
- **TV mode**: play on a TV over AirPlay or a cable (iOS 27), with a TV home
  screen; the phone becomes the controller or a performance monitor.
- **Home Screen games**: an *Open Game* action in the Shortcuts app starts any
  game from your library, with a ready-made icon for each game in EmuPC's folder.
- **External drive** support for game installs.
- **Button layouts**: a Steam-style editor shows the controller with every button
  around it; pick one and choose what it does, for all games (Settings ›
  Controls) or just one game (its page, LB/RB to switch). The Xbox / Home
  button always opens the guide.
- **Quake II from GOG** sets itself up: EmuPC fetches
  [Yamagi Quake II](https://www.yamagi.org/quake2/) (checksum-pinned), keeps
  GOG's files as backups, and starts it full screen with controller binds.
- Better mouse wheel and pointer lock, and controllers that are detected even by
  games that only look for one at startup.

EmuPC does not bypass DRM or anti-cheat. Games whose anti-cheat blocks
emulation are labelled as such.

## FAQ

**Can I play PC games on my iPhone?**
Yes. EmuPC runs Windows PC games on iPhone and iPad. Games you own on Steam,
GOG or Epic download straight into the app. Older and lighter games run best;
heavy new games may not start or may be slow.

**Does it need a jailbreak?**
No. You sideload the IPA with SideStore, AltStore, Sideloadly or your own Apple
ID, like any other open-source iOS app.

**Why does it need JIT, and how do I turn it on?**
The x86 emulator translates games to ARM as they run, and iOS only allows that
with JIT. Use [StikDebug](https://github.com/StikDebug/StikDebug) with
LocalDevVPN, or EmuPC's built-in helper; see [`docs/JIT.md`](docs/JIT.md).

**Is it on the App Store?**
No. App Store apps can never use JIT, so a PC emulator this fast can't be
released there. EmuPC is free and open source here instead.

**Which devices work?**
Tested on an iPhone 16 Pro Max and an iPad Air 4. Recent iPhones and iPads with
6 GB of memory or more work best; 4 GB devices get a lighter profile.

**Does it run DirectX 12 games?**
Yes, through Madeira's Direct3D 12 runtime on Metal, alongside DXMT for
DirectX 9, 10 and 11. DirectX 11 games are usually the most reliable; heavy
DirectX 12 games need a recent device with plenty of memory.

**Is there a Winlator or CrossOver for iPhone?**
EmuPC does the same job on iOS: Wine runs the Windows game, FEX-Emu
translates its x86 code for Apple's chips, and DXMT turns DirectX into Metal.
The difference is that iOS needs JIT turned on to run it.

**How do I get updates?**
Add the source `https://yabdelsa2862-lab.github.io/EmuPC/source.json` to
AltStore or SideStore (or use the buttons on the
[Download page](https://yabdelsa2862-lab.github.io/EmuPC/download.html)).
New versions then show up there on their own. Installing a new IPA over the
old one also keeps your games and settings.

**Does it work with a controller?**
Yes: Xbox, PlayStation (DualSense), Steam Controller and other MFi controllers, with a console-style home,
an in-game guide, and button remapping for every game. Touch controls and
keyboard and mouse work too.

## Requirements

- An iPhone or iPad on **iOS 26 or later**. EmuPC is tested on an
  **iPhone 16 Pro Max** (iOS 27) and an **iPad Air 4** (iPadOS 27); 4 GB devices
  like the iPad Air 4 get a low-memory profile and run lighter games.
- **JIT**, which iOS only allows while a debugger is attached, through
  [StikDebug](https://github.com/StikDebug/StikDebug) or the built-in StikJIT
  helper. See [`docs/JIT.md`](docs/JIT.md).
- An **Apple ID** to sideload or build the app.

## Building

```sh
git clone https://github.com/yabdelsa2862-lab/EmuPC.git
```

Everything is in this one repository, including EmuPC's versions of Wine, FEX-Emu,
DXMT and the Steam launcher (no submodules to fetch). Open
`app/Madeira.xcodeproj` and build the **Madeira** scheme; the project and
internal names still say Madeira, and the app shows as EmuPC. The native parts
(Wine unix libraries, ARM64EC modules, FEX, DXMT) are built with the scripts in
[`build/`](build), one folder per component.

| Path | Contents |
|---|---|
| [`app/`](app) | The iOS app: SwiftUI interface, stores, Wine bridge and resources |
| [`wine/`](wine), [`FEX/`](FEX), [`dxmt/`](dxmt), [`madeira-dock/`](madeira-dock) | Wine, the x86 translator, the Direct3D-to-Metal layer and the Steam launcher, with EmuPC's changes |
| [`build/`](build) | Build scripts and iOS-side sources, one folder per component |
| [`madeira-d3d12/`](madeira-d3d12) | The native Direct3D 12 runtime |
| [`docs/`](docs) | Documentation (inherited from Madeira) |
| [`tests/`](tests), [`tools/`](tools) | Checks and helper scripts |

## Terms

By installing or using EmuPC you agree to the [**Terms of Use**](TERMS.md). In
short: EmuPC includes no games, you only play games you own, it does not bypass
DRM or anti-cheat, it is not affiliated with any store or publisher, and it
comes without warranty. The app asks you to agree to them during setup.

## License

EmuPC is licensed, like Madeira, under **GPL-3.0-or-later** ([`LICENSE`](LICENSE))
with the **Madeira Converter Exception** ([`LICENSE-EXCEPTION.md`](LICENSE-EXCEPTION.md)).
Third-party components keep their own licenses; see
[`THIRD-PARTY-NOTICES.md`](THIRD-PARTY-NOTICES.md) and [`LICENSES/`](LICENSES).
Microsoft's Visual C++ runtime is not included.

## Thank you, Madeira

EmuPC would not exist without [**Madeira**](https://github.com/willfaust/Madeira).
All the hard parts are Madeira's work: running Windows games on an iPhone at all,
the JIT, Wine and FEX on iOS, Direct3D on Metal and Steam support. Thank you to
**Will Faust** ([@willfaust](https://github.com/willfaust)) for creating it and
sharing it as open source, and to everyone who built it with him, including
125hz, Jfishin, JesseLovelace, danperks, bahacan16, spitefulowl, meshoklv and
TheHadesc.

If you like EmuPC, please ⭐ star [EmuPC](https://github.com/yabdelsa2862-lab/EmuPC) and
[Madeira](https://github.com/willfaust/Madeira) too. It helps both projects a lot.

## Credits

EmuPC is made by an independent developer: [ePortfolio](https://eportfolio-yousef.me/).

Fixes were also taken from the community forks of
[Notbood](https://github.com/Notbood/Madeira) and
[kuscholar](https://github.com/kuscholar/Madeira).

It is built on [Wine](https://www.winehq.org/), [FEX-Emu](https://github.com/FEX-Emu/FEX),
[DXMT](https://github.com/3Shain/DXMT), [gl4es](https://github.com/ptitSeb/gl4es), [d3d8to9](https://github.com/crosire/d3d8to9), [rpmalloc](https://github.com/mjansson/rpmalloc),
[StikDebug](https://github.com/StikDebug/StikDebug), [StikJIT](https://github.com/StikDebug/StikJIT)
and [idevice](https://github.com/jkcoxson/idevice). GOG and Epic support follows the
approach of [Legendary](https://github.com/derrod/legendary) and the GOG Galaxy API;
Amazon Games follows [Nile](https://github.com/imLinguin/nile) (GPL-3.0).

## Legal

- EmuPC is an independent, non-commercial project. It is not affiliated with,
  endorsed by or sponsored by Microsoft, Xbox, Valve, Steam, GOG, Epic Games, Amazon,
  Apple, id Software, Bethesda or any game publisher. All product names, logos
  and trademarks belong to their owners and are used only to describe what
  EmuPC works with.
- **No games are included.** EmuPC runs games you own, downloaded from your own
  accounts. It does not bypass DRM, copy protection or anti-cheat, and it does
  not include any Microsoft, Windows or game files (the Visual C++ runtime is
  not included either).
- Screenshots show games running on EmuPC for illustration only. The games and
  their artwork belong to their respective owners.
- For GOG's Quake II, EmuPC downloads [Yamagi Quake II](https://www.yamagi.org/quake2/)
  (GPL-2.0) from its official site on your device; EmuPC does not redistribute it,
  and the game data comes from your own GOG copy.
- EmuPC is provided as is, without warranty (see [`LICENSE`](LICENSE) and the
  [Terms of Use](TERMS.md)). The
  source for every release is this repository at the release's tag.
- Questions or a takedown request about anything here? Open an issue and it
  will be dealt with promptly.
