# Mods (Game details › Mods)

Add a mod from a .zip, .7z, a single .dll or a folder. EmuPC unpacks it, picks the
folder it belongs in (the player can change it before adding) and copies it in.

- **BepInEx** (a `BepInEx` folder, `winhttp.dll` or `doorstop_config.ini` at the top):
  the game's folder, and `winhttp=n,b` is added to `WINEDLLOVERRIDES` when the game
  starts (`MADEIRA_MOD_DLLOVERRIDES`, WineProcessBridge.m).
- **Game files**: the folder (game folder or up to 4 levels down) whose names match
  most of the mod's top-level names. A Hollow Knight Modding API zip lands in
  `hollow_knight_Data/Managed`.
- **Only .dll files** with no match: `BepInEx/plugins/<mod>` when BepInEx is there,
  else `<Game>_Data/Managed/Mods/<mod>` when that folder exists, else the game folder.
- A mod zipped inside its own folder goes in without that folder (unless the game
  has a folder of that name), and takes its name.

Every game file a mod replaces is kept and put back when the mod is turned off or
removed. Before each start, turned-on mods are checked: a replaced file that a game
update or repair put back is replaced again (the new game file becomes the kept one),
and missing files are copied in. Files the mod added and the game changed since (a
mod's settings) are left alone.

Two mods that replace the same file: turn them off in the reverse order they were added.

Storage: Application Support/Madeira/mods/<entry id>/ (mods.json; <mod>/files,
<mod>/backup). Code: app/Madeira/GameMods.swift. Log tag: [mods].

## The Mods tab (ModsTab.swift, ModCatalog.swift)

A tab in the tab bar (puzzle piece) lists the library's games with mods from a trusted
source; each opens its added mods, the source's mods (search, sort, Get) and Steam
Workshop. Other games can still take a mod by hand.

- **Thunderstore** (BepInEx games only; schema at
  thunderstore.io/api/experimental/schema/dev/latest, cached a week, matched by Steam
  app ID or program name). Listing: /api/cyberstorm/listing/<community>/ with
  nsfw=False, deprecated=False. Get resolves dependencies (latest versions, max 60),
  skips ones already added and BepInExPack when BepInEx is already there, and lays
  each package out like r2modman's legacy installer. Downloads only from
  thunderstore.io hosts.
- **Hollow Knight** (Steam 367520 or hollow_knight.exe): ModLinks.xml and ApiLinks.xml
  from github.com/hk-modding/modlinks. Every file's SHA-256 is checked before it's
  added. The Modding API (Windows) goes into <Game>_Data/Managed with the first mod;
  mods go into Managed/Mods/<Name>, dependencies first.
- **Steam Workshop**: the existing Workshop page.

Fetched mods carry `source` ("ts:Namespace-Name", "hk:Name", "hk:api") and `version`;
getting one again replaces the older copy. Tested end to end on the Mac against the
live sources (R.E.P.O. MoreUpgrades with 4 dependencies; Hollow Knight QoL + Vasi +
Modding API v77, checksums OK, removal restores Assembly-CSharp.dll).

## Look (redesign) and the controller home

- Touch: the Mods tab is a scroll page, not a list. Stats (games ready, mods added, turned on), a carousel of wide art cards for games ready to mod, a card of games to mod by hand, and a "trusted sources" card. A game page has a hero card, the added mods as a card with toggles (GameModsSection `card: true`), the catalogue (source picker, search, sort chips, featured cards when unfiltered, App Store style rows with Get) and a details sheet per mod.
- Shared models in ModsTab.swift: ModLibrary (which games have sources), ModBrowser (one game's catalogue, search, sort, pages, Get), ModItem.
- Controller (ControllerMods.swift): a Mods tile on the home shelf (between Store and Settings) and a Mods row on a game's page. Covers of games with mods; a game opens with Added / Get mods tabs (LB/RB or left/right). A toggles or gets, X removes (A confirm, B keep), Y changes the sort, the next page loads near the end. ControllerHome ignores the pad while Mods is open; closes are deferred one runloop so a B press isn't read twice.

## Friends' profile codes, speed

- Import a profile code (r2modman / Thunderstore Mod Manager "Export profile as code"): GET thunderstore.io/api/experimental/legacyprofile/get/<code>/ → "#r2modman" + base64 zip with export.r2x (YAML: profileName, mods with name, version major/minor/patch, enabled) and settings files. EmuPC installs each mod at the exact version (/api/experimental/package/<ns>/<name>/<ver>/), sets on/off as in the profile, turns other Thunderstore mods off, and adds config/… (→ BepInEx/config) and BepInEx/… files, minus program files (r2modman's block list), as one "Settings from <profile>" mod. Touch: "Play with friends" card. Controller: X on Get mods pastes a copied code.
- Any BepInExPack* package is the loader (bbepis-BepInExPack, denikson-BepInExPack_Valheim…). Mod managers listed as packages (r2modman) are hidden.
- Speed: ModLibrary caches the games and their mods (rebuilt on a change, debounced), ModIconCache keeps small decoded icons, lists are lazy, the next page loads as the end appears, controller rows have no scale or shadow (the focused row was cut at the edge).
