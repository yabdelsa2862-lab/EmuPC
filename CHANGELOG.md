# Release history

What changed in each EmuPC release, newest first. Downloads are on the [Releases page](https://github.com/yabdelsa2862-lab/EmuPC/releases).

## EmuPC 2.1.4

Fixes for games that closed, froze or wouldn't download, and a first try at newer OpenGL games.

#### Fixes
- **EmuPC closing about a second after you press Play** when the status bar changes. Confirmed fixed in Persona 3 Reload (#69).
- **Balatro**: the blue screen is gone, confirmed by the person who reported it (#31).
- **BioShock Remastered, Civilization VI and other 2K games** that stopped with "required shared content install metadata" should now download (#64).
- **Hades II** should no longer get stuck behind an error window at the first boon. EmuPC now adds the line that fixes it by itself (#66).
- **Project Zomboid** gets past its black screen with Newer OpenGL turned on, but it still crashes after the terms of service window (#28).
- **Stardew Valley** uses Windows language tables, which should fix its start. It can still hang while loading a save; the fix for that comes in a later version (#25).
- **A paused Steam update** now has its Resume button on the first page of Game details (#67).
- Replay's log import no longer crashes, and a guest log limit above 4000 lines now works.

#### New, off by default
- **Newer OpenGL (experimental)**: Game details › Compatibility. OpenGL 3.3 and later for 64-bit games (#38, #42). It is slow in some games and doesn't fix Teardown yet.
- **`avail-phys-min-mb`**: tells a game more memory is free, for games that refuse to start because of it (#60).

Please report what you find on the [Issues page](https://github.com/yabdelsa2862-lab/EmuPC/issues).

## EmuPC 2.1.3

Steam chat comes to EmuPC, plus fixes for games that wouldn't start after switching phones and for controllers in Persona 3 Reload.

#### New: Steam chat
- **Message your Steam friends from EmuPC.** Tap the new friends button at the top of the Library, or a friend in Steam Friends. You get your past messages, typing dots, unread counts, Steam avatars and the name of the game each friend is playing.
- **Notifications**: a banner inside EmuPC, or an iOS notification, when a message arrives while EmuPC is running. iOS pauses EmuPC a little while after you leave it, so messages sent after that wait until you come back.
- **Chat while playing** is off by default. Turn it on in Steam Friends to keep getting messages during a game. It is a second Steam sign-in beside the game's own, so turn it off if a game's Steam features act up.

#### Fixes
- **"The session could not start" on every game** after moving to a new phone or restoring a backup: EmuPC now repairs the permissions of the folder that stopped it (#59).
- **Persona 3 Reload**: the game now finds your controller. Its recommended settings keep Steam's overlay out of the game, because with it only Steam read the controller (#55).
- **`env.MADEIRA_PAD_MODE = xbox360` works again.** The Xbox 360 controller it adds was missing from 2.1.1 and 2.1.2. Rayman Legends and Far Cry 4 use it (#36).

#### Help with crashes
- When a game crashes because it asked for a huge block of memory space, the log summary now tells you to turn on **Large memory reservations** (#60).
- The summary no longer warns about a small JIT pool when the pool is bigger than it asked for.

Please report what you find on the [Issues page](https://github.com/yabdelsa2862-lab/EmuPC/issues).

## EmuPC 2.1.2

Fixes for A Plague Tale: Innocence and Spider-Man, and a cleaner Replay banner.

#### Game fixes
- **A Plague Tale: Innocence** no longer stops about 35 seconds in. The game changes an encryption key's mode after using it, and Wine kept the old cipher, which crashed on the next decrypt. EmuPC now rebuilds the cipher for the new mode (#53).
- **Marvel's Spider-Man Remastered, Miles Morales and Spider-Man 2**: clicking both sticks (the suit power) no longer opens EmuPC's controller keyboard. Their recommended settings include the new `env.MADEIRA_PAD_KEYBOARD_CHORD = 0`, and any game can use it. The keyboard is still in the in-game menu (#54).

#### Replay
- The banner's cover mosaic shows only games that have art, with no grey placeholder tiles.

Please report what you find on the [Issues page](https://github.com/yabdelsa2862-lab/EmuPC/issues).

## EmuPC 2.1.1

Your year in play as a story, plus fixes for Vortex, Ubisoft Connect, Unreal Engine games and StikDebug.

#### New: Replay
- **Your year in play.** In December, the top of the Library shows **Replay**: a tap-through story of your year in EmuPC. It covers your hours, your top game and top five, a calendar of the days you played, your play clock and play style, and what EmuPC did under the hood. It ends with a card you can share. Your #1 game stays a secret until you watch it.
- It uses your real play history, including sessions from before this version, read from the game logs EmuPC keeps.
- Don't want it? Turn it off in **Settings › Appearance › Replay**, or long-press the banner › **Hide for this year**.

#### Game fixes
- **Vortex and other Electron apps**: a new setting, `env.MADEIRA_V8_WIDE_HIGHEST = 1`, lets Chromium's JavaScript engine (V8) pass its 1 TB sandbox check. Before, it stopped on purpose right after the memory pools (#43).
- **Rayman Legends and other Ubisoft Connect games**: EmuPC turns on OpenGL through gl4es by itself for any game that starts Ubisoft Connect, and for Ubisoft Connect itself, so its window draws instead of a white box that took the game with it (#36).
- **Unreal Engine games that reserve 48 GB at startup**: **Large memory reservations** now also covers requests between 32 and 64 GB, which Unreal Engine 5's memory allocator makes. Before, such a game (PUKEY GODDESS SHOT TRICK) waited forever at 0 frames (#48).

#### JIT
- **StikDebug inside LiveContainer**: EmuPC tries both of StikDebug's link types, and when LiveContainer blocks it, it tells you to use LiveContainer's own **Launch with JIT** (#12).

Please report what you find on the [Issues page](https://github.com/yabdelsa2862-lab/EmuPC/issues).

## EmuPC 2.1

A round of game fixes, from Ubisoft Connect to Vortex, plus StikDebug inside LiveContainer.

#### Game fixes
- **Ubisoft Connect games no longer stop with a Visual C++ "Runtime Error!"** after syncing achievements. Ubisoft Connect looks for Windows' `icu.dll` to read time zones. EmuPC now has one, which passes the calls to the ICU library built into iOS (#36).
- **Rayman Legends** keeps its saved screen size in step with EmuPC's **Resolution**, so it no longer draws in a small top-left corner. It also runs windowed, so it no longer hides itself when Ubisoft Connect opens a window. Its recommended settings include an Xbox 360 controller that's there from the start (#36).
- **Persona 3 Reload**: the touch controller is there from the moment the game starts, so the game sees it (#39).
- **Stardew Valley**: its recommended settings keep .NET's code memory protected, which fixes a hang at startup (#25).
- **Vortex and other Electron apps**: with **Large memory reservations** on and `env.MADEIRA_SC_PA_POOLS = 1` in the app's config, Chromium gets all of the memory it uses from its 32 GB pool, instead of half of it (#43).
- **Unreal Engine games** are no longer mistaken for OpenGL games. A wrong OpenGL line an older EmuPC added to a Direct3D game's settings is removed (#39).

#### JIT
- **StikDebug inside LiveContainer**: EmuPC recognises LiveContainer more reliably, so **Enable JIT with StikDebug** is offered there again instead of showing *Not detected*. Older StikDebug versions are detected too (#12).

#### For contributors
- The public repository matches the code this build comes from, and a clean build from source works: the patch scripts, the OpenGL layer, the Windows runtime pieces and `tools/build/package-ipa.sh` (#45).

Please report what you find on the [Issues page](https://github.com/yabdelsa2862-lab/EmuPC/issues).

## EmuPC 2.0.19

Controllers and on-screen controls work together better, and this release fixes a round of game issues.

#### Controls
- **On-screen controller for controller games.** A game that plays with a controller (Steam lists controller support, or the game uses XInput or SDL) starts with the on-screen Xbox controller instead of keyboard keys.
- **On-screen controls follow your real controller.** Connect a controller during a game and the on-screen controls hide. Disconnect it and they come back, so you can keep playing by touch. `env.MADEIRA_TOUCH_HIDE_WITH_PAD = 0` keeps the old behaviour.
- **Microphone pill** shows for 3 seconds when it changes, then fades, instead of staying on screen (#28).

#### Game fixes
- **Cards & Tankards and other Unity games** no longer get the OpenGL layer by mistake, which left a flat single-colour screen. If you remove a setting EmuPC added to a game's config, it now stays removed (#35).
- **RimWorld and other Unity games** that look for Arial or Calibri now show their menu text. EmuPC adds free stand-ins with the same letter widths (#33).
- **Stardew Valley and other MonoGame games**: EmuPC clears leftover OpenGL errors that made MonoGame think it had no framebuffer support (#25).
- **Persona 3 Reload**: code the game patches while it runs is now translated again, instead of running the old version (#39).
- **Vortex and other Electron apps** get the 32 GB memory block Chromium asks for when **Large memory reservations** is on (#43).
- **Ubisoft Connect** errors now name the exact failure in the log (#36).

#### Library and look
- **Newer Steam games show their covers** (Meccha Chameleon and others).
- **Steam helper apps** (Steamworks Common Redistributables, Proton, runtimes) no longer show up as games.
- **Store and Settings** no longer have an empty gap under the search field.

Please report what you find on the [Issues page](https://github.com/yabdelsa2862-lab/EmuPC/issues).

## EmuPC 2.0.18

EmuPC has a new look, and it brings together every fix from the 2.0.10 to 2.0.17 betas plus a new round of game fixes.

#### A fresh new look
- **New home screen.** Your last game fills the top with its art, with a big **Play** button to pick up where you left off and a **Played recently** row below.
- **Controller home.** Big game covers sit in a sliding row, and the name and details change as you move. A Store banner shows your friends' most-played game and a pick for you.
- **Simpler game page.** It shows the art, the cover, Play and the key facts, sized to fit its content. **Advanced settings** opens the full details. Options and Mods open right inside the controller home's details panel.
- **Downloads** show a clear status with a big percentage. Unfinished Steam downloads survive a relaunch or reinstall and come back paused.
- **Settings** follow the iOS style with coloured icons. Console-style menus no longer cover the whole screen.
- **New app icon.**

#### Game fixes
- **Java games** (Project Zomboid, Slay the Spire) no longer freeze at startup. Two parts of the x86 emulator could wait on each other forever (#28, #32). Slay the Spire also gets the OpenGL layer it needs.
- **Ubisoft Connect games** start. Ubisoft's launcher used to quit right away with "Error at hooking", and now it runs, signs in and starts the game. Far Cry 3 and Far Cry 4 have been played this way, and **Rayman Legends** gets recommended settings (#36). Thanks to rbarton124 for the Ubisoft Connect work.
- **The Sims 3** gets past "Service initialization failed" and has recommended settings (#21).
- **Dave the Diver** no longer freezes at startup (#25, #26).
- **Balatro and other LÖVE games** no longer crash on start (#17).
- **Slay the Spire 2, Stardew Valley and other .NET games** no longer freeze a few seconds into startup (#16).
- **The Binding of Isaac and other 32-bit games** that reserve a big block of memory keep it inside their own memory, instead of crashing at startup (#15).
- **Unity 6 games** (R.E.P.O.) draw at the screen's real size instead of one stretched pixel.
- **RimWorld on an older branch** (such as 1.6) starts that branch's own program. When Steam updates a game or switches its branch, EmuPC now deletes the files the new version dropped, as Steam on Windows does (#33).
- **Direct3D 9 games** no longer sit on a black window when the Wine Direct3D option is set without desktop OpenGL (#34).

#### Smoother and faster
- **OpenGL games aren't halved by the 60 FPS limit** any more. A frame that ran slightly long used to cost a whole extra frame (#15).
- **OpenGL games that grow their picture** after starting no longer lose its right side (#15).
- **60 Hz iPads** are no longer stuck at 30 FPS (#22).
- **AVX support** for 64-bit games that use it across threads.
- The FPS readout now counts frames from games running through GL4ES.

#### JIT and setup
- **JIT without LocalDevVPN.** LocalDevVPN has left the App Store. Enable JIT now works through any VPN that reaches this device: sing-box MT (Loopback profile), Clash Mi, WireGuard, Shadowrocket, Loon, Surge and others (#27). See the [guide](https://yabdelsa2862-lab.github.io/EmuPC/guide.html#vpn).
- **"Graphics card the game sees"** now reaches 32-bit games, DirectDraw and Wine's Direct3D (#21).
- **DirectX setup** in Steam games is skipped instead of failing every install, because EmuPC already has what it installs (#20).
- Crash logs for 32-bit games now say where the crash happened, which helps fix games we can't test.

Thanks to everyone who tested the betas and sent logs, and to @sKiLdUsT for the memory and OpenGL fixes in 2.0.15 and 2.0.16.

## EmuPC 2.0.9

- **Mods:** a new Mods tab (and Mods on the controller home and in the Xbox button menu) finds mods for your games on Thunderstore, the Hollow Knight community's mod list and Steam Workshop. **Get** adds a mod and everything it needs, such as BepInEx; turn mods on and off or remove them, and the game's own files come back. You can also add a .zip, .7z, .dll or folder yourself (#3).
- **Play with friends:** import a profile code from r2modman or the Thunderstore Mod Manager to get the same mods, versions and settings as your friend.

## EmuPC 2.0.8

- **Amazon Games (Prime Gaming):** sign in with your Amazon account, see your games, and download, update, repair and start them. EmuPC gives each game what the Amazon Games app normally would, so there is no Amazon launcher to install.
- **Controllers in SDL games (such as Hades):** SDL2 and SDL3 games now see your controller. SDL's raw-input mode skipped EmuPC's pads (#3).
- **Player reports:** a game's details page shows how it runs for other players, and **Report how it runs** opens a short GitHub form with the game, your result, your device and EmuPC's version filled in. Reports show on the [Games page](https://yabdelsa2862-lab.github.io/EmuPC/games.html#reports).

## EmuPC 2.0.7

- **Controllers in 32-bit `XInput1_4` games (such as Hades):** rebuilt the 32-bit `XInput` DLLs (`xinput1_4`, `xinput1_1`, `xinput1_2`, `xinputuap`) with EmuPC's controller support, so 32-bit games see your controller out of the box (#3).
- **Steam Families labels:** games shared by a family member show a **Family** badge in Download games and explain Steam's one-player family rule on the game's page.

## EmuPC 2.0.6

- StikDebug works again inside LiveContainer (it showed as "Not detected" there in 2.0.4 and 2.0.5).

## EmuPC 2.0.5

- **PlayStation controller (HID)** in a game's Controls: a PlayStation pad reaches the game as a DualSense, for games that miss it as an Xbox pad.
- Repeated lines in a game's settings, left by older builds, are removed.
- Programs with their own code generator that stop with "can't protect" can use `env.MADEIRA_X64_RWX_PLAIN = 1`.

## EmuPC 2.0.4

- First-run setup no longer ends right after you agree to the terms; it goes on to JIT, sign-in and the runtimes.
- Setup and Settings › JIT say when StikDebug isn't installed, and offer Built-in StikJIT instead.
- When the system gives EmuPC too little address space (iPadOS 26 without extended virtual addressing), the log summary says so and what fixes it.

## EmuPC 2.0.3

- **GTA V Enhanced reaches Story Mode** on an iPhone 16 Pro Max (8 GB). It plays, slowly, on the Minimum preset.
- The Rockstar Games Launcher works again with Social Club 2.4.0.302, and its browser no longer crashes or uses up memory.
- A game's settings file no longer collects the same OpenGL line over and over.

## EmuPC 2.0

- **Liquid Glass console home**, UI sounds, and **iPhone games** in your library.
- **Auto-fit**: if iOS closes a game for using too much memory, EmuPC makes it lighter for next time (smaller textures, then a lower resolution, then 30 FPS), with one-tap Undo.
- **Why is it slow?**: a two-second check from the in-game menu (JIT, heat, Low Power Mode, memory, FPS cap, resolution) with one-tap fixes.
- **Set up touch controls for this game**: reads the game's own key bindings and builds a touch layout around them.
- **Setups from other players**: setups that worked on devices like yours, and a button to share your own.
- **Instant replay**: save the last 30 seconds of a game to Photos.
- **Second screen**: another phone on the same Wi-Fi becomes a trackpad and hotkeys.
- **iPhone Duo**: working bottom bar, screen-shaped resolutions that follow the fold, and laptop mode (half open and sideways: game on top, trackpad and keys below).
- **Test a controller**, signing-expiry reminders, and DXMT texture fixes for heavy games.
