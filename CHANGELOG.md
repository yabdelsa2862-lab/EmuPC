# Release history

What changed in each EmuPC release, newest first. Downloads are on the [Releases page](https://github.com/yabdelsa2862-lab/EmuPC/releases).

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
