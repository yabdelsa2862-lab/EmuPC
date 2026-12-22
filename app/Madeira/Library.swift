import SwiftUI
import UniformTypeIdentifiers
import UIKit
import Darwin
import ImageIO
import Combine
import Metal

/// A text that is built in code (a note, a picker title, a status or an error) in the
/// device's language, from Localizable.xcstrings; English when the catalog lacks it.
/// Texts written straight into Text("...")/Button("...") are looked up by SwiftUI already.
func L(_ text: String) -> String {
    Bundle.main.localizedString(forKey: text, value: text, table: "Localizable")
}

// ============================================================================
// Library front end.
//
// A game library in front of the existing launch path: entries are Windows
// executables inside the prefix's drive_c, each with its own launch profile
// (arguments, resolution and scaling, frame limit, x87 precision, on-screen
// controls). Play starts the same runWineFullSequence the developer interface
// uses; the session runs full screen with a small in-game menu.
//
// The developer interface stays available: Settings › Interface switches back
// to it (FrontendChoice), and it has a "Use New Interface" button to return.
// Every switch below is read with MadeiraConfig.flag, so `env.NAME = 0` in
// madeira.cfg turns it off.
// ============================================================================

/// Thermal state, Low Power Mode, screen capture, battery and brightness every
/// 10 s while a session runs: the device conditions that explain a slow run in
/// a log (447: the CPU was held at 1.31/1.70 GHz from the start of play with
/// thermal=nominal; charging and screen recording also draw from the power
/// budget). MADEIRA_DEVICE_STATS=0 turns the line off.
enum DeviceLoadDiagnostics {
    private static var lastReport = 0.0
    private static var timer: Timer?
    static var isActive: Bool { timer != nil }
    /// Opt-in (env.MADEIRA_DEVICE_STATS = 1): a line every 10 s during every
    /// session is a diagnostic, so it is off by default.
    static func start() {
        guard timer == nil, MadeiraConfig.flag("MADEIRA_DEVICE_STATS", fallback: false) else { return }
        UIDevice.current.isBatteryMonitoringEnabled = true
        let value = Timer(timeInterval: 10, repeats: true) { _ in report() }
        timer = value
        RunLoop.main.add(value, forMode: .common)
    }
    static func report() {
        guard wine_process_is_running() != 0 else { return }
        let now = CACurrentMediaTime()
        guard now - lastReport >= 10 else { return }
        lastReport = now
        let process = ProcessInfo.processInfo
        let thermal = thermalName(process.thermalState)
        let device = UIDevice.current
        if !device.isBatteryMonitoringEnabled { device.isBatteryMonitoringEnabled = true }   // the HUD turns it off when it closes
        let level = device.batteryLevel < 0 ? "?" : String(Int((device.batteryLevel * 100).rounded()))
        let battery: String
        switch device.batteryState {
        case .charging: battery = "charging"
        case .full: battery = "full"
        case .unplugged: battery = "unplugged"
        default: battery = "unknown"
        }
        fputs("[device-load] thermal=\(thermal) low-power=\(process.isLowPowerModeEnabled ? 1 : 0) capture=\(UIScreen.main.isCaptured ? 1 : 0) "
              + "battery=\(level)% \(battery) brightness=\(String(format: "%.2f", UIScreen.main.brightness))\n", stderr)
    }
    static func thermalName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }
}

/// Which build is installed, shown in light grey in the developer interface, and
/// logged once at start ([build]). A build that
/// writes `MadeiraBuild` into Info.plist (a round tag and build time) shows that;
/// other builds show the bundle version. MADEIRA_BUILD_LABEL=0 hides the label
/// (the log line stays).
enum BuildStamp {
    static let text: String = {
        let info = Bundle.main.infoDictionary ?? [:]
        if let stamp = info["MadeiraBuild"] as? String, !stamp.isEmpty { return stamp }
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "v\(version) (\(build))"
    }()
    static let visible = MadeiraConfig.flag("MADEIRA_BUILD_LABEL")
}

/// Controller navigation of the library, fed by GamepadInput's sampler (player
/// 1's physical pad) so there is no second timer. While the library owns input
/// (no session, or the in-game menu is open) GamepadInput publishes a neutral
/// pad to Windows. D-pad or left stick moves the focus, A opens, B goes back,
/// Y adds a game, a shoulder switches tabs; in a session Back+Start opens the
/// menu. MADEIRA_FRONTEND_CONTROLLER=0 turns navigation off.
final class LibraryController: ObservableObject, @unchecked Sendable {
    static let shared = LibraryController()
    @Published var connected = false
    let commands = PassthroughSubject<String, Never>()
    private let lock = NSLock()
    private var enabled = false
    private var owns = false
    /// After the in-game guide/menu closes, keep swallowing pad input until the
    /// user releases the closing button (B / A / Guide) so it never leaks into the game.
    private var draining = false
    private var drainUntil: UInt64 = 0
    private var last: UInt16 = 0
    private var announced = false
    private let allowed = MadeiraConfig.flag("MADEIRA_FRONTEND_CONTROLLER")
    var ownsInput: Bool { lock.lock(); defer { lock.unlock() }; return enabled && (owns || draining) }
    func configure(enabled: Bool, ownsInput: Bool) {
        lock.lock()
        let wasOwning = self.enabled && self.owns
        self.enabled = enabled && allowed
        self.owns = ownsInput
        if wasOwning && !ownsInput && self.enabled {
            draining = true
            drainUntil = DispatchTime.now().uptimeNanoseconds &+ 350_000_000
        } else if ownsInput || !self.enabled {
            draining = false
        }
        lock.unlock()
    }
    /// One sample of player 1's pad, in XInput button bits and stick units.
    func sample(buttons raw: UInt16, lx: Int16, ly: Int16) {
        lock.lock()
        guard enabled else { lock.unlock(); return }
        if draining {
            let now = DispatchTime.now().uptimeNanoseconds
            let atRest = raw == 0 && abs(Int(lx)) < 8000 && abs(Int(ly)) < 8000
            if atRest || now >= drainUntil { draining = false }
            last = raw
            lock.unlock()
            return
        }
        var buttons = raw
        if owns {
            if lx < -16000 { buttons |= 4 }; if lx > 16000 { buttons |= 8 }
            if ly > 16000 { buttons |= 1 }; if ly < -16000 { buttons |= 2 }
        }
        let pressed = buttons & ~last; last = buttons
        let own = owns, announce = !announced; announced = true
        lock.unlock()
        if announce { DispatchQueue.main.async { self.connected = true; fputs("[frontend-controller] navigation active\n", stderr) } }
        var command: String?
        // Reserve the Back+Start chord in gameplay, leaving ordinary Start intact.
        if !own, buttons & 0x30 == 0x30, pressed & 0x30 != 0 { command = "menu" }
        // EmuPC: View+Menu together in the menus opens the guide (ControllerHome).
        if own, buttons & 0x30 == 0x30, pressed & 0x30 != 0 { command = "guide" }
        // EmuPC: the Xbox (Home) button opens the guide too, in menus and in games.
        else if pressed & 0x0400 != 0 { command = own ? "guide" : "menu" }
        // Both sticks clicked together (L3 + R3): the controller keyboard, in games and in it.
        // EmuPC #54: env.MADEIRA_PAD_KEYBOARD_CHORD = 0 in a game's config leaves L3 + R3 to that game
        // (Spider-Man's suit power); the keyboard is still in the in-game menu.
        else if buttons & 0xC0 == 0xC0, pressed & 0xC0 != 0, own || padKeyboardChordInGame() { command = "keyboard" }
        // EmuPC: View + D-pad down in a game mutes or unmutes the microphone.
        else if !own, buttons & 0x22 == 0x22, pressed & 0x22 != 0 { command = "mic" }
        else if own {
            for (mask, name): (UInt16, String) in [(1, "up"), (2, "down"), (4, "left"), (8, "right"), (0x1000, "accept"), (0x2000, "back"), (0x8000, "add"), (0x4000, "x"), (0x10, "menu"), (0x100, "tabBack"), (0x200, "tab")] {
                if pressed & mask != 0 { command = name; break }
            }
        }
        if let command { DispatchQueue.main.async { self.commands.send(command) } }
    }
}

/// EmuPC #54: whether L3 + R3 opens the controller keyboard in the running game. Off with
/// env.MADEIRA_PAD_KEYBOARD_CHORD = 0 in the game's own config (or madeira.cfg). Read only when both
/// sticks are clicked, so a change applies at the next click.
func padKeyboardChordInGame() -> Bool {
    let value = MadeiraConfig.gameValue("env.MADEIRA_PAD_KEYBOARD_CHORD") ?? MadeiraConfig.get("env.MADEIRA_PAD_KEYBOARD_CHORD")
    if value?.trimmingCharacters(in: .whitespaces) == "0" {
        fputs("[frontend-controller] L3 + R3 left to the game (env.MADEIRA_PAD_KEYBOARD_CHORD = 0)\n", stderr)
        return false
    }
    return true
}

/// Which interface Madeira starts with: the library (the default) or the
/// developer interface. The choice is made in either interface, stored in
/// UserDefaults and read once per run, so a change applies at the next start.
/// Without a stored choice, MADEIRA_FRONTEND=0/1 in madeira.cfg (env.) or in
/// madeira-env.txt decides; MADEIRA_FRONTEND_DEFAULT_NEW=0 makes the developer
/// interface the default.
enum FrontendChoice {
    static let key = "madeiraFrontend"
    static let startup: (useNew: Bool, source: String) = {
        if let stored = UserDefaults.standard.string(forKey: key), ["new", "old"].contains(stored) {
            return (stored == "new", "setting")
        }
        if let configured = MadeiraConfig.get("env.MADEIRA_FRONTEND") { return (configured != "0", "config") }
        if let value = getenv("MADEIRA_FRONTEND").map({ String(cString: $0) }) { return (value != "0", "environment") }
        return (MadeiraConfig.flag("MADEIRA_FRONTEND_DEFAULT_NEW"), "default")
    }()
    /// The interface the next start uses.
    static var preferNew: Bool {
        guard let stored = UserDefaults.standard.string(forKey: key), ["new", "old"].contains(stored) else { return startup.useNew }
        return stored == "new"
    }
    static func choose(new useNew: Bool) {
        UserDefaults.standard.set(useNew ? "new" : "old", forKey: key)
        LogStore.shared.log("[frontend] next-start choice=\(useNew ? "library" : "developer") source=setting")
    }
    private static var logged = false
    static func logStartup() {
        guard !logged else { return }
        logged = true
        LogStore.shared.log("[frontend] choice=\(startup.useNew ? "library" : "developer") source=\(startup.source)")
    }
}

/// One game in the library and its launch profile, stored in
/// Documents/madeira-library.json (version 1). New fields must be optional so
/// older files keep decoding; unknown keys are ignored.
struct LibraryEntry: Codable, Identifiable {
    var id = UUID()
    var title: String
    /// The executable, relative to drive_c ("Games/Foo/foo.exe").
    var relativePath: String
    /// 32 or 64 from the PE header, 0 when unknown.
    var bits: Int
    /// A user-chosen cover in Documents/madeira-art/.
    var coverFile: String?
    /// The Steam store app this game was matched to (Game details › Find on
    /// Steam). Only its public artwork is used: the library cover and the
    /// starting screen's background, when no cover file is chosen.
    var steamID: Int?
    var arguments = ""
    /// The virtual monitor's size ("WxH"): the session default a game renders
    /// for (GuestDisplay.configureSessionDefault), and the Desktop entry's
    /// desktop size. ml1172: new entries default to this screen's shape at
    /// 1280x720's pixel count (ResolutionChoices: 1408x648 on a 19.5:9 iPhone,
    /// as before, and 1152x800 on an 11-inch iPad, where a fixed 1408x648 left bars).
    /// Foldables: on a device that has shown two screen shapes (a foldable) it is
    /// ResolutionChoices.screenToken, resolved for the screen the game starts on.
    var resolution = ResolutionChoices.newEntryValue
    /// The "WxH" this entry starts at on the screen in use now.
    var launchResolution: String { ResolutionChoices.resolve(resolution) }
    /// How the monitor is scaled to the screen (DisplayMode raw value; nil = Fit).
    var display: String?
    /// FPS limit: 1 = 60, 3 = 30, 4 = 40, 0 = display maximum, 2 = uncapped (madeira_set_vsync_locked).
    /// EmuPC: 30 for new games under the low-memory profile (GameTuning.swift).
    var fpsMode = LowMemoryDevice.defaultFPSMode
    /// FEX's X87ReducedPrecision for this game: true exports 1 (reduced, fast).
    /// false leaves the engine's default unless `fullX87` asks for full precision:
    /// the 32-bit (WOW64) module runs reduced by default (ml950: full precision
    /// cost Fallout: New Vegas 20-50 % of its CPU and about half its frame rate),
    /// the 64-bit one full. Saved entries all carry false, so "false" has to mean
    /// the engine's default, not "full": exporting 0 for it (upstream #461) put
    /// every 32-bit game on the slow path.
    var reducedX87 = false
    /// Full 80-bit x87 for this game (exports 0), chosen on the Compatibility page;
    /// nil = the engine's default. Ignored when reducedX87 is on.
    var fullX87: Bool?

    /// The Compatibility page's x87 choice over reducedX87 and fullX87.
    enum X87Precision: String, CaseIterable { case automatic, reduced, full }
    var x87Precision: X87Precision {
        get { reducedX87 ? .reduced : (fullX87 == true ? .full : .automatic) }
        set {
            reducedX87 = newValue == .reduced
            fullX87 = newValue == .full ? true : nil
        }
    }
    var liveLogs = false
    var performance = false
    var touchControls = false
    var controls: [TouchControl]?
    /// The named layout (TouchControlPresets.swift) `controls` came from, so the
    /// Session menu shows it and an edit is written back to it; nil for controls
    /// no layout holds. Older files have none.
    var controlLayout: String?
    /// The game's gesture zones (GestureZones.swift), kept with its controls. Older files have none.
    var zones: [GestureZone]?
    var lastPlayed: Date?
    var graphicsAPI: String?
    var folderBytes: Int64?
    var metadataChecked: Date?
    var metadataRevision: Int?
    var overlayFields: [String]?
    /// The Wine desktop (explorer and services in a virtual desktop).
    var desktop: Bool?
    /// ml2021: Valve's client in Big Picture, inside the Wine desktop (the library's
    /// Big Picture button; C:\big-picture.bat, written at every launch).
    var bigPicture: Bool?
    /// Touch controls' opacity (0.15...1, nil = 0.7) and overall size (0.5...2,
    /// nil = 1) in this game's sessions.
    var controlOpacity: Double?
    var controlSize: Double?
    // ml1163: how a game starts. All optional, so older library files decode and
    // entries that never set them start as before.
    /// "desktop": the program runs inside the Wine desktop, as explorer.exe's
    /// first child (explorer.exe /desktop=shell,<resolution> "<exe>" args), so
    /// every window shows. nil or "direct": the program is Wine's first process,
    /// with no desktop; only its small windows (launchers, message boxes) are
    /// drawn over the game.
    var launchMode: String?
    /// The working directory, a C:\ path (exported as MADEIRA_WORKDIR); nil or
    /// empty = the program's own folder (Steam's for "The game").
    var workingDirectory: String?
    /// Start services.exe (the SCM, and through it rpcss: out-of-process COM,
    /// which Steam-style launchers need) before the program, from a generated
    /// C:\madeira-games\<id>.bat (servicesScript).
    var startServices: Bool?
    /// How a physical controller reaches this game: nil, the game's own support
    /// (XInput, as before); "dinput", XInput and a DirectInput joystick of the same
    /// pad (for games older than XInput; a game reading both APIs sees two
    /// controllers); "keys", keyboard and mouse (PadKeyboardMouse: the pad
    /// presses keys and moves the mouse, the game sees no controller). For games
    /// without controller support. "hid", a PlayStation pad as the wineserver's
    /// HID DualSense (env.MADEIRA_PAD_MODE = hid, through MADEIRA_PAD_MODE_ENTRY).
    /// Optional, so older files decode.
    var controllerMode: String?
    /// Keyboard-and-mouse mode: what each controller input does in this game
    /// (PadBindings.buttonNames plus "LS"/"RS" → key, mouse button, key stick or
    /// .none), on top of the layout's bindings and the built-in template. Only
    /// inputs the player changed are stored. Optional, so older files decode.
    var controllerBinds: [String: ControlAction]?
    /// Keyboard-and-mouse mode: vertical speed of the right-stick mouse relative
    /// to horizontal (PadBindings.mouseVertical); nil = 1.
    var padMouseVertical: Double?
    /// Gyro aim and turbo for player 1 (PadAssist.swift); nil = both off.
    /// Optional, so older files decode.
    var padAssist: PadAssistSettings?
    /// Processors reported to Windows code in this game's sessions
    /// (MADEIRA_CPU_COUNT, ntdll); nil = automatic.
    var cpuCount: Int?
    /// D3D9 anisotropic filtering limit (DXMT_D9_ANISO_LIMIT: 1, 2, 4 or 8);
    /// nil = the application's own choice.
    var anisotropyLimit: Int?
    /// "Report an NVIDIA GPU": DXGI names NVIDIA as the vendor (GeForce RTX
    /// 3060, 10DE:2544), DXMT's NVAPI answers, and win32u registers the same
    /// display adapter, for games that refuse a GPU without a known vendor's
    /// driver. nil = off.
    var reportNVIDIA: Bool?
    /// A Steam game (SteamGames.swift): Madeira Dock starts it by this App ID
    /// through Valve's client, with Steam's default launch option.
    /// `relativePath` is then its install folder, relative to drive_c.
    var steamAppID: Int?
    /// How a Steam game starts (Game details › Steam › Start with): nil is Madeira
    /// Dock, the default; "game" is the game's own program in Wine, without Steam
    /// (SteamDirectStart).
    var steamStart: String?
    /// "The game": the program, relative to the install folder ("bin/game.exe"), its
    /// arguments, and its working folder (relative to the install folder; nil: the
    /// program's own folder, "": the install folder), from Steam's launch configuration
    /// for the app ("steam"), the Program picker ("choice") or the folder's only
    /// program ("only").
    var steamProgram: String?
    var steamProgramArguments: String?
    var steamProgramFolder: String?
    var steamProgramSource: String?
    /// The install folder, build and picked program a Steam game's `bits` and
    /// `graphicsAPI` were read for, and whether Steam's launch configuration was
    /// cached (LibraryModel.refreshSteamMetadata); any change reads them again.
    var steamMetadataInstall: String?
    /// A GOG game (GOGLibrary.swift): its product id. `relativePath` is then its
    /// program inside C:\GOG Games, from the build's goggame-<id>.info.
    var gogProductID: String?
    /// An itch.io game (ItchLibrary.swift): its game id. `relativePath` is then its
    /// program inside C:\itch.
    var itchGameID: Int?
    /// An Epic Games game (EpicLibrary.swift): its app name. `relativePath` is then
    /// its program inside C:\Program Files\Epic Games, and each start adds Epic's
    /// sign-in arguments (EpicLibrary.launchArguments) for that launch only.
    var epicAppName: String?
    /// An EA app game (EALibrary.swift): its offer id. `relativePath` is then its
    /// program inside C:\Program Files\EA Games, and each start first gets the game's
    /// licence, the EA app's environment and Madeira's stand-in for the EA app's
    /// local service (EALibrary.prepareLaunch).
    var eaOfferID: String?
    /// An Amazon Games game (AmazonLibrary.swift): its product id. `relativePath` is then
    /// its program inside C:\Amazon Games\Library, and each start first sets the Amazon
    /// Games app's environment (AmazonLibrary.prepareLaunch).
    var amazonProductID: String?
    /// An Epic game with an official way to start without anti-cheat
    /// (epicAntiCheatOffProgram): nil or true starts that program.
    /// The anti-cheat cannot run in Wine on iOS, so on is the default.
    var epicAntiCheatOff: Bool?
    /// Games with an official way to start without Easy Anti-Cheat (offline modes
    /// only), as the program to start instead of the one Epic names. Rocket League:
    /// its Launcher.exe with -noeac ("No Easy Anti Cheat") starts RocketLeague.exe
    /// with Epic's arguments and nothing else. Madeira starts that program itself,
    /// which leaves out the launcher's .NET runtime: it crashed in Wine Mono once
    /// the game had quit, so the session never ended cleanly.
    static let epicAntiCheatOffProgram: [String: String] = ["Sugar": "RocketLeague.exe"]
    /// Fastsync's per-game switches, used only while Settings › Sync engine is
    /// Fastsync: "Fast synchronization" (nil = on; off gives this game Wine's
    /// standard sync) and "Fast semaphore waits" (nil = off). Optional, so older
    /// library files decode; the fork's files carry the same keys.
    var fastSync: Bool?
    var semaphoreFastPath: Bool?
    /// This game's own lines in madeira.cfg's syntax (Game details › This game's
    /// config). At launch a key set here wins over madeira.cfg, env.NAME lines are
    /// exported after madeira.cfg's and dxmt options are added to its own
    /// (MadeiraConfig.applyGame). nil: none.
    var config: String?
    /// AVX and AVX2 for this game (FEX's 128-bit AVX emulation, MADEIRA_FEX_AVX);
    /// nil = off, FEX's iOS default.
    var avx: Bool?
    /// Experimental MetalFX frame interpolation between the game's frames
    /// (DXMT's present path, MADEIRA_FRAMEGEN); nil = off.
    var frameGeneration: Bool?
    /// MetalFX spatial upscaling factor (Display › MetalFX upscaling: 1.5 or 2;
    /// nil = off), passed on as this game's `metalfx-upscale` line.
    var metalFXUpscale: Double?
    /// EmuPC: Fast CPU mode, FEX without x86 memory ordering (FEX_TSOENABLED=0).
    /// Faster in CPU-bound games, but multithreaded games can crash; nil = off.
    var fastCPU: Bool?
    /// EmuPC: the GOG product this game was downloaded as (GOG.swift); nil otherwise.
    var gogID: Int?
    /// EmuPC: this game's controller layout (ButtonLayout, GameTuning.swift); nil = the global one.
    var buttonLayout: [String: String]?
    /// ml1298: a reservation of 64 GB or more that the address space cannot hold
    /// is served with a real 16 GB part (ntdll's ios_oversize_reserve), passed on
    /// as this game's `oversize-reserve` line; nil = off, such a reservation fails.
    var largeReservations: Bool?
    /// EmuPC #38, #42: OpenGL 3.3 and later through Mesa on Direct3D 12 (x86_64-opengl)
    /// instead of gl4es's OpenGL 2.1, for 64-bit games; nil = off.
    var newerOpenGL: Bool?

    /// What MadeiraConfig.applyGame writes for this game: the lines its pickers
    /// stand for, then its own config, which wins where both set a key.
    var gameConfigText: String? {
        var lines: [String] = []
        if let metalFXUpscale { lines.append("metalfx-upscale = \(metalFXUpscale)") }
        if largeReservations == true { lines.append("oversize-reserve = 1") }
        if newerOpenGL == true { lines.append(OpenGLGames.mesaLine) }
        if let config, !config.isEmpty { lines.append(config) }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    var displayMode: DisplayMode { display.flatMap(DisplayMode.init(rawValue:)) ?? .fit }

    var launchArguments: String {
        if desktop == true { return "/desktop=shell,\(launchResolution) C:\\windows\\system32\\services.exe" }
        return launchCommand.args
    }

    /// ml1163: a .bat or .cmd target runs through cmd.exe. For "The game" (a Steam
    /// game started as its own program) the target is that program.
    var isBatch: Bool {
        let path = launchRelativePath.lowercased()
        return path.hasSuffix(".bat") || path.hasSuffix(".cmd")
    }
    /// ml1163's launch options apply to what the library starts itself: a game you
    /// added, or a Steam game's "The game". A Steam game started through Madeira
    /// Dock has Dock's own desktop and command (ContentView.startDock).
    var usesLaunchOptions: Bool { desktop != true && (steamAppID == nil || startsSteamGameDirectly) }
    /// ml1163: a game (not the Desktop entry) started inside the Wine desktop.
    var runsInDesktop: Bool { usesLaunchOptions && launchMode == "desktop" }
    /// The program's own arguments: Steam's launch configuration for "The game",
    /// else the entry's Launch arguments; an Epic game's sign-in arguments come first
    /// while its launch is being prepared.
    var programArguments: String {
        let own = startsSteamGameDirectly ? (steamProgramArguments ?? "") : arguments
        guard epicAppName != nil, let transient = Self.transientArguments(for: id), !transient.isEmpty else { return own }
        return own.isEmpty ? transient : transient + " " + own
    }
    /// Arguments for the launch being prepared only (an Epic game's one-use sign-in
    /// code): never part of the saved entry. ContentView sets them before the launch;
    /// applyEnvironment clears them once the bridge's command is exported.
    private static let transientLock = NSLock()
    private static var transient: [UUID: String] = [:]
    static func setTransientArguments(_ arguments: String?, for id: UUID) {
        transientLock.lock(); defer { transientLock.unlock() }
        transient[id] = arguments
    }
    static func transientArguments(for id: UUID) -> String? {
        transientLock.lock(); defer { transientLock.unlock() }
        return transient[id]
    }
    /// A GOG game's redistributable installers still to run in this prefix: batch lines
    /// (GOGSetup.batchLines) that the services batch runs before the program. ContentView
    /// sets them (or nil) at every start of a GOG game; never part of the saved entry.
    private static var gogSetup: [UUID: String] = [:]
    static func setGOGSetup(_ lines: String?, for id: UUID) {
        transientLock.lock(); defer { transientLock.unlock() }
        gogSetup[id] = lines
    }
    static func gogSetup(for id: UUID) -> String? {
        transientLock.lock(); defer { transientLock.unlock() }
        return gogSetup[id]
    }
    /// ml1163: the directory the program starts in (MADEIRA_WORKDIR): the chosen
    /// working folder, else Steam's for "The game", else the program's own folder.
    /// A desktop-mode game inherits explorer's directory and a .bat runs as
    /// cmd.exe, whose own folder is system32, so configureLaunch exports it
    /// whenever what starts lives elsewhere.
    var launchDirectory: String {
        let chosen = (workingDirectory ?? "").trimmingCharacters(in: .whitespaces)
        if !chosen.isEmpty { return chosen }
        return steamWorkingWindowsPath ?? Self.folder(of: launchWindowsPath)
    }
    /// C:\a\b\x.exe -> C:\a\b (C:\ for a file in the root).
    static func folder(of windowsPath: String) -> String {
        guard let i = windowsPath.lastIndex(of: "\\") else { return "C:\\" }
        let dir = String(windowsPath[..<i])
        return dir.count <= 2 ? dir + "\\" : dir
    }
    /// drive_c on the host. LibraryModel.drive is the same folder; this struct
    /// stands alone so the host tests can compile it.
    static var hostDrive: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("wine/drive_c", isDirectory: true)
    }
    /// C:\a\b -> <prefix>/drive_c/a/b; nil for another drive or a ".." element.
    static func hostURL(ofWindowsPath path: String) -> URL? {
        let p = path.trimmingCharacters(in: .whitespaces)
        guard p.count >= 3, p.prefix(3).uppercased() == "C:\\" else { return nil }
        let parts = p.dropFirst(3).split(separator: "\\").map(String.init)
        guard !parts.contains("..") else { return nil }
        return parts.reduce(hostDrive) { $0.appendingPathComponent($1) }
    }
    /// ml1163: where startServices writes its batch file, one per entry.
    var servicesScriptPath: String { "C:\\madeira-games\\\(id.uuidString).bat" }
    /// ml1163: the services batch, CRLF. services.exe is STARTed; then a .bat is
    /// CALLed so it runs in this console, and an exe is STARTed so cmd exits and
    /// its console closes straight away (the pattern of Steam's batch). nil
    /// unless startServices.
    var servicesScript: String? {
        let setup = (Self.gogSetup(for: id) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard usesLaunchOptions, startServices == true || !setup.isEmpty else { return nil }
        func quoted(_ s: String) -> String { "\"\(s)\"" }
        // Text put into the batch keeps one line each (a line break in the arguments
        // or the title would start another command), and its '%' is doubled once per
        // expansion: cmd expands '%' in a batch file, so C:\Games\100% Juice became
        // C:\Games\100 Juice and "%~" in a title was a syntax error that stopped the
        // whole batch; CALL expands its line a second time.
        func batchText(_ s: String, expansions: Int = 1) -> String {
            var text = s.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
            for _ in 0..<expansions { text = text.replacingOccurrences(of: "%", with: "%%") }
            return text
        }
        let expansions = isBatch ? 2 : 1   // the program's line: CALL for a .bat
        let extra = batchText(programArguments.trimmingCharacters(in: .whitespaces), expansions: expansions)
        let target = quoted(batchText(launchWindowsPath, expansions: expansions))
        let run = isBatch ? "call \(target)" : "start \"\" \(target)"
        let lines: [String] = [
            "@echo off",
            "rem Generated by EmuPC (ml1163) for \(batchText(title)); rewritten at every launch.",
            "start \"\" \"C:\\windows\\system32\\services.exe\"",
        ] + (setup.isEmpty ? [] : [setup]) + [   // a GOG game's installers (GOGSetup), already batch text
            "cd /d \(quoted(batchText(launchDirectory)))",
            extra.isEmpty ? run : run + " " + extra,
        ]
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    /// ml1163: what a game starts (the Desktop entry keeps its own command
    /// above). MADEIRA_ARGS goes through
    /// WineProcessBridge's quote-aware tokenizer; Wine re-quotes an argument
    /// with spaces.
    ///   Wine desktop: explorer.exe /desktop=shell,WxH "<exe>" args, or cmd /c "x.bat" args
    ///   direct:       the exe with its arguments, or cmd.exe /c "x.bat" args
    /// With startServices the target is the services batch, which carries the
    /// arguments itself. The exe is launchWindowsPath: "The game"'s program for
    /// a Steam game started as its own program.
    private var launchCommand: (exe: String, args: String) { launchCommand(parent: nil) }
    /// ml2320: with `parent` (a program, never with a batch) the program starts as its child:
    /// "<parent>" "<program>" args, in the Wine desktop or directly.
    private func launchCommand(parent: String?) -> (exe: String, args: String) {
        func quoted(_ s: String) -> String { "\"\(s)\"" }
        var path = launchWindowsPath
        var extra = programArguments.trimmingCharacters(in: .whitespaces)
        var batch = isBatch
        if servicesScript != nil { path = servicesScriptPath; extra = ""; batch = true }
        func withExtra(_ s: String) -> String { extra.isEmpty ? s : s + " " + extra }
        let parent = batch ? nil : parent
        if runsInDesktop {
            let program = parent.map { quoted($0) + " " + quoted(path) } ?? quoted(path)
            return ("explorer.exe", "/desktop=shell,\(launchResolution) " + withExtra(batch ? "cmd /c \(quoted(path))" : program))
        }
        if batch { return ("C:\\windows\\system32\\cmd.exe", withExtra("/c \(quoted(path))")) }
        if let parent { return (parent, withExtra(quoted(path))) }
        return (path, programArguments)   // upstream's direct launch, arguments verbatim
    }
    /// ml2320: an Epic game's x64 program starts as the child of a process with the Epic client's
    /// name (build/epic-parent), as it does under the Epic client on Windows. A publisher's launcher
    /// that did not find that process treated the Epic copy as not owned and offered it for sale.
    /// nil for any other entry, a batch, a 32-bit program, a build without the program, or with
    /// env.MADEIRA_EPIC_LAUNCHER_PARENT=0.
    var epicParent: String? {
        guard epicAppName != nil, !isBatch, servicesScript == nil,
              MadeiraConfig.get("env.MADEIRA_EPIC_LAUNCHER_PARENT") != "0",
              Bundle.main.url(forResource: "EpicGamesLauncher", withExtension: "exe", subdirectory: "arm64ec-windows") != nil,
              let url = Self.hostURL(ofWindowsPath: launchWindowsPath), Self.peMachine(url) == 0x8664 else { return nil }
        return "C:\\windows\\system32\\EpicGamesLauncher.exe"
    }
    /// The PE machine of an executable (0x14c: 32-bit x86, 0x8664: x64), nil when unreadable.
    static func peMachine(_ url: URL) -> Int? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let dos = try? h.read(upToCount: 64), dos.count == 64, dos[0] == 0x4d, dos[1] == 0x5a else { return nil }
        let offset = (0..<4).reduce(UInt64(0)) { $0 | (UInt64(dos[60 + $1]) << ($1 * 8)) }
        guard offset >= 64, offset < 16 * 1024 * 1024, (try? h.seek(toOffset: offset)) != nil,
              let pe = try? h.read(upToCount: 6), pe.count == 6, Array(pe.prefix(4)) == [0x50, 0x45, 0, 0] else { return nil }
        return Int(pe[4]) | Int(pe[5]) << 8
    }
    /// The details page's "command that runs" line: the program's file name and
    /// its arguments, as upstream shows a direct start; ml1163: what starts it
    /// otherwise (explorer.exe or cmd.exe with its whole command), and with the
    /// services batch also what that batch starts.
    var commandPreview: String {
        func name(_ path: String) -> String { path.split(separator: "\\").last.map(String.init) ?? path }
        let command = launchCommand
        let program = ([name(launchWindowsPath)] + (programArguments.isEmpty ? [] : [programArguments])).joined(separator: " ")
        if command.exe == launchWindowsPath { return program }
        let line = name(command.exe) + " " + command.args
        return servicesScript == nil ? line : line + "\n(the batch starts services.exe, then " + program + ")"
    }

    /// A Steam game that starts as its own program ("Start with: The game").
    var startsSteamGameDirectly: Bool { steamAppID != nil && steamStart == "game" }
    /// What a launch starts, relative to drive_c: "The game"'s program inside the
    /// install folder, else `relativePath`.
    var launchRelativePath: String {
        if let app = epicAppName, epicAntiCheatOff != false, let program = Self.epicAntiCheatOffProgram[app] {
            // The program next to the one Epic names (Rocket League: Launcher.exe -> RocketLeague.exe).
            let folder = relativePath.split(separator: "/").dropLast().joined(separator: "/")
            return folder.isEmpty ? program : folder + "/" + program
        }
        guard startsSteamGameDirectly, let program = steamProgram, !program.isEmpty else { return relativePath }
        return relativePath + "/" + program
    }
    var launchWindowsPath: String { "C:\\" + launchRelativePath.replacingOccurrences(of: "/", with: "\\") }
    /// "The game"'s working folder as a Windows path, or nil for the program's own folder.
    var steamWorkingWindowsPath: String? {
        guard startsSteamGameDirectly, let folder = steamProgramFolder else { return nil }
        return "C:\\" + (folder.isEmpty ? relativePath : relativePath + "/" + folder).replacingOccurrences(of: "/", with: "\\")
    }

    static let desktopID = UUID(uuidString: "AF046C35-C32A-497B-92BC-0BBD14F8CB61")!
    static var desktopEntry: LibraryEntry {
        var entry = LibraryEntry(title: "Desktop", relativePath: "windows/system32/explorer.exe", bits: 64)
        entry.id = desktopID; entry.desktop = true; entry.graphicsAPI = "Wine desktop"
        return entry
    }

    // MARK: ml2021 Big Picture

    static let bigPictureID = UUID(uuidString: "5A0B2C44-9C1E-4D0F-8F2A-7B3E6D1C9A10")!
    /// Valve's client in Big Picture (its gamepad UI) inside the Wine desktop, as a
    /// desktop-mode batch: C:\big-picture.bat starts services.exe and then steam.exe
    /// -bigpicture with the Chromium switches the Steam test launch proved
    /// (ContentView.prepareSteamLaunch). Its recommended list (GameRecommendations
    /// .steamBigPicture) carries the launcher-chain memory lines a 64-bit Chromium
    /// host needs and the swap tier with the donor pool.
    static var bigPictureEntry: LibraryEntry {
        var entry = LibraryEntry(title: "Big Picture", relativePath: "big-picture.bat", bits: 64)
        entry.id = bigPictureID; entry.bigPicture = true; entry.graphicsAPI = "Steam"; entry.launchMode = "desktop"
        return entry
    }
    /// Madeira Dock's Steam folder inside the prefix (Windows path, Unix path), when its
    /// steam.exe is there. Its component set is PINNED (SteamRuntime: steamclient64.dll must be
    /// the build the Dock host supports), so the client UI must never run from it: steam.exe
    /// would complete the install from Valve's CDN and replace the pinned build.
    static var dockSteamFolder: (windows: String, unix: String)? {
        let fm = FileManager.default
        guard let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let prefix = documents.appendingPathComponent("wine").path
        let candidates = [
            ("C:\\Program Files (x86)\\Steam", "\(prefix)/drive_c/Program Files (x86)/Steam"),
            ("C:\\Program Files\\Steam", "\(prefix)/drive_c/Program Files/Steam"),
        ]
        return candidates.first { fm.fileExists(atPath: "\($0.1)/steam.exe") }
    }
    /// Big Picture's own Steam folder: Valve's client completes itself there on the first
    /// run (steam.exe is Valve's bootstrapper: it fetches the client's packages, the web
    /// helper included, from Valve's CDN into its own folder), leaving the Dock's pinned
    /// install alone.
    static var bigPictureFolder: (windows: String, unix: String)? {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let prefix = documents.appendingPathComponent("wine").path
        return ("C:\\Program Files\\Steam Big Picture", "\(prefix)/drive_c/Program Files/Steam Big Picture")
    }
    /// Big Picture is unfinished: the button beside Desktop and a Big Picture card in the library
    /// exist only in a build compiled with the Swift condition MADEIRA_BIG_PICTURE_UI (for example
    /// xcodebuild SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) MADEIRA_BIG_PICTURE_UI').
    /// No IPA build sets it, so release IPAs have neither; the launch code is compiled either way.
#if MADEIRA_BIG_PICTURE_UI
    static let bigPictureShown = true
#else
    static let bigPictureShown = false
#endif
    /// Whether the library lists this entry: a Big Picture entry only while Big Picture is shown.
    var listedInLibrary: Bool { bigPicture != true || Self.bigPictureShown }
    /// The button is offered when Big Picture's folder has a client, or the Dock's steam.exe
    /// can seed one.
    static var steamClientInstalled: Bool {
        let fm = FileManager.default
        if let bp = bigPictureFolder, fm.fileExists(atPath: "\(bp.unix)/steam.exe") { return true }
        return dockSteamFolder != nil
    }
    /// Writes C:\big-picture.bat for this launch, seeding Big Picture's folder with the
    /// Dock's steam.exe when it has none yet. False, having logged why, when there is no client.
    @discardableResult
    static func writeBigPictureBatch() -> Bool {
        let fm = FileManager.default
        guard let folder = bigPictureFolder,
              let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return false }
        if !fm.fileExists(atPath: "\(folder.unix)/steam.exe") {
            guard let dock = dockSteamFolder else {
                LogStore.shared.log("[big-picture] no Steam client to start from: prepare Madeira Dock's Steam components first", level: .error)
                return false
            }
            do {
                try fm.createDirectory(atPath: folder.unix, withIntermediateDirectories: true)
                try fm.copyItem(atPath: "\(dock.unix)/steam.exe", toPath: "\(folder.unix)/steam.exe")
                LogStore.shared.log("[big-picture] seeded \(folder.windows) with the Dock's steam.exe; Valve's client completes itself there on this first run (a download from Valve's CDN)")
            } catch {
                LogStore.shared.log("[big-picture] could not seed \(folder.windows): \(error.localizedDescription)", level: .error)
                return false
            }
        }
        // ml2210: once the 32-bit client and its web helper (bin/cef/cef.win7) are in place,
        // the bootstrapper neither updates itself nor the client, so a later run cannot move
        // it to the 64-bit client, whose CEF pools do not fit the address space.
        // env.MADEIRA_BIG_PICTURE_PIN = 0 lets it update as before.
        let pinned = MadeiraConfig.flag("MADEIRA_BIG_PICTURE_PIN", fallback: true)
            && fm.fileExists(atPath: "\(folder.unix)/bin/cef/cef.win7/steamwebhelper.exe")
        if pinned { LogStore.shared.log("[big-picture] ml2210 the installed 32-bit client is kept: no bootstrap update this run") }
        // ml2230: env.MADEIRA_BIG_PICTURE_GPU = 1 lets the web helper draw with the GPU (Chromium's
        // ANGLE on the 32-bit D3D11); off by default, software drawing as before.
        let gpu = MadeiraConfig.flag("MADEIRA_BIG_PICTURE_GPU", fallback: false)
        if gpu { LogStore.shared.log("[big-picture] ml2230 the web helper may use the GPU (env.MADEIRA_BIG_PICTURE_GPU = 1)") }
        listMadeiraLibraries(in: folder)
        let bat = [
            "@echo off",
            "rem Generated by Madeira (ml2021) for Big Picture; rewritten at every launch.",
            "start \"\" \"C:\\windows\\system32\\services.exe\"",
            "cd /d \"\(folder.windows)\"",
            "\"\(folder.windows)\\steam.exe\" -bigpicture -no-cef-sandbox" + (gpu ? "" : " -cef-disable-gpu") + " -console -nocrashmonitor"
                + (pinned ? " -nobootstrapperupdate -skipinitialbootstrap" : "")
                + " -cef-disable-features=SegmentationPlatform,OptimizationTargetPrediction,OptimizationHints",
        ].joined(separator: "\r\n") + "\r\n"
        let path = documents.appendingPathComponent("wine/drive_c/big-picture.bat").path
        do {
            try bat.write(toFile: path, atomically: true, encoding: .utf8)
        } catch {
            LogStore.shared.log("[big-picture] could not write big-picture.bat: \(error.localizedDescription)", level: .error)
            return false
        }
        LogStore.shared.log("[big-picture] steam.exe -bigpicture from \(folder.windows) in the Wine desktop")
        return true
    }

    /// ml2230: Big Picture's client lists the games Madeira installed. Its libraryfolders.vdf
    /// (config/, the one Valve's client reads, and its steamapps/ copy) gets Madeira's Steam
    /// library (the Dock client's folder, where downloads go) and the libraries on connected
    /// drives, added beside the client's own entries, never replacing one. The records there
    /// are the client's own format (AppManifestWriter). env.MADEIRA_BIG_PICTURE_LIBRARIES = 0
    /// leaves the files alone.
    private static func listMadeiraLibraries(in folder: (windows: String, unix: String)) {
        guard MadeiraConfig.flag("MADEIRA_BIG_PICTURE_LIBRARIES", fallback: true) else { return }   // 0: Big Picture's client lists only its own library
        let fm = FileManager.default
        let own = "Program Files/Steam Big Picture"
        // ml2240: every library Madeira's Steam list reads (MadeiraDock.steamLibraries), not
        // only the client's own folder and the external drives: the other C: libraries its
        // libraryfolders.vdf names were left out. MADEIRA_BIG_PICTURE_DOCK_LIBRARIES=0 restores.
        let found = MadeiraConfig.flag("MADEIRA_BIG_PICTURE_DOCK_LIBRARIES", fallback: true)
            ? MadeiraDock.steamLibraries(drive: MadeiraDock.drive)
            : [SteamRuntimeFiles.relativeRoot + "/steamapps"] + ExternalDrives.steamLibraries
        var libraries = [own]
        for library in found.prefix(32) where library.hasSuffix("/steamapps") {
            let root = String(library.dropLast("/steamapps".count))
            guard !libraries.contains(where: { $0.caseInsensitiveCompare(root) == .orderedSame }) else { continue }
            libraries.append(root)
            let manifests = ((try? fm.contentsOfDirectory(atPath: MadeiraDock.drive.appendingPathComponent(library).path)) ?? [])
                .filter { $0.hasPrefix("appmanifest_") && $0.hasSuffix(".acf") }
            LogStore.shared.log("[big-picture] ml2240 library C:\\\(root.replacingOccurrences(of: "/", with: "\\")): \(manifests.count) install record(s)")
        }
        var added = 0
        for sub in ["config", "steamapps"] {
            let vdf = URL(fileURLWithPath: "\(folder.unix)/\(sub)/libraryfolders.vdf")
            do {
                let existing: Data?
                do { existing = try Data(contentsOf: vdf) }
                catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { existing = nil }
                let data = try ExternalSteamLibraries.add(paths: libraries, to: existing)
                guard data != existing else { continue }
                try fm.createDirectory(at: vdf.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: vdf, options: .atomic)
                added += 1
            } catch {
                LogStore.shared.log("[big-picture] \(sub)/libraryfolders.vdf was kept: \(error.localizedDescription)")
            }
        }
        LogStore.shared.log("[big-picture] ml2230 Madeira's Steam libraries listed for Big Picture: \(libraries.count - 1) (\(added) file(s) updated)")
    }

    var windowsPath: String { "C:\\" + relativePath.replacingOccurrences(of: "/", with: "\\") }
    /// The folder of the program the player plays, published for the session as MADEIRA_GAME_FOLDER: a
    /// Steam game's install folder, else the folder of the entry's program; nil for the Desktop entry.
    /// With env.MADEIRA_POOL_CODE_FOREGROUND = 1 programs outside it get smaller FEX code buffers
    /// (virtual_ios.c ios_pool_fg_class).
    var gameFolder: String? {
        if desktop == true { return nil }
        return steamAppID != nil ? windowsPath : Self.folder(of: launchWindowsPath)
    }

    /// The vsync mode to apply: a saved 30 or 40 FPS limit runs as 60 when it is
    /// not offered (DXMT without that cap would present uncapped).
    var effectiveFPSMode: Int32 { ProMotionIntent.supportedMode(fpsMode) }

    func validate() throws {
        let size = launchResolution.split(separator: "x").compactMap { Int($0) }
        guard size.count == 2, (320...4096).contains(size[0]), (240...4096).contains(size[1]),
              (0...4).contains(fpsMode), !arguments.contains("\0"), !windowsPath.contains("\0"),
              !launchArguments.contains("\0"), !launchWindowsPath.contains("\0"),
              launchWindowsPath.utf8.count < 1024, (steamWorkingWindowsPath?.utf8.count ?? 0) < 512 else {
            throw LibraryError.message("The saved launch profile contains invalid display or argument values.")
        }
        guard LaunchArgumentText.valid(launchArguments) else {
            throw LibraryError.message("Use balanced double quotes, no control characters, and at most 64 launch arguments in 4 KB.")
        }
        // build/madeira_cfg.h reads at most 64 KB of a file.
        guard (config?.utf8.count ?? 0) < 60_000, config?.contains("\0") != true else {
            throw LibraryError.message("This game's config is too long.")
        }
        // ml1163: the launch options.
        guard launchMode == nil || launchMode == "desktop" || launchMode == "direct" else {
            throw LibraryError.message("The saved launch profile contains an invalid launch mode.")
        }
        if usesLaunchOptions, let chosen = workingDirectory?.trimmingCharacters(in: .whitespaces), !chosen.isEmpty {
            // WineProcessBridge maps MADEIRA_WORKDIR onto drive_c (C:\ only), and the
            // services batch quotes it, so only an existing C:\ folder without
            // quotes is accepted.
            var isFolder: ObjCBool = false
            guard !chosen.contains("\""), !chosen.contains("\0"), chosen.utf8.count < 500,
                  let url = Self.hostURL(ofWindowsPath: chosen),
                  FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue else {
                throw LibraryError.message("The working folder must be an existing folder on drive C:, such as C:\\Games\\Some Game.")
            }
        }
        // validate() is the last step of a launch that can refuse it
        // (ContentView.launchLibraryEntry), so the services batch is written
        // here: a batch that cannot be written stops the launch with a message.
        if let script = servicesScript {
            guard let url = Self.hostURL(ofWindowsPath: servicesScriptPath) else { return }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try script.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                throw LibraryError.message("Could not write \(servicesScriptPath): \(error.localizedDescription)")
            }
        }
    }

    /// Runs on the launch worker, before the JIT pool is taken.
    func applyEnvironment() {
        configureLaunch()
        // MADEIRA_ARGS now holds an Epic game's sign-in code; nothing else needs it.
        Self.setTransientArguments(nil, for: id)
        // x87: exported only when chosen. Automatic leaves FEX's own default (reduced
        // for 32-bit games, full for 64-bit) and any madeira.cfg line, and clears a
        // previous game's choice.
        switch x87Precision {
        case .reduced: setenv("FEX_X87REDUCEDPRECISION", "1", 1)
        case .full: setenv("FEX_X87REDUCEDPRECISION", "0", 1)
        case .automatic: unsetenv("FEX_X87REDUCEDPRECISION")   // madeira.cfg's line, if any, comes later (WineProcessBridge per_launch)
        }
        // Exported only when chosen: unset keeps the engine's own default (and any
        // madeira.cfg setting), as before these choices existed.
        // Unset otherwise, so a previous game's choice (a launch that died before the
        // session-end unset) never beats madeira.cfg for this one.
        if let cpuCount, (1..<64).contains(cpuCount) { setenv("MADEIRA_CPU_COUNT", String(cpuCount), 1) }
        else { unsetenv("MADEIRA_CPU_COUNT") }
        // "dinput": the host pad also as a DirectInput joystick (wine/dlls/dinput/joystick_ios.c,
        // off by default because a game reading both APIs would see two controllers).
        // Exported only for that choice, and it wins over madeira.cfg's MADEIRA_DINPUT_PAD
        // (ml1240: in ml1184's per-launch list, unset when the session ends); the cfg's
        // own value still applies to the other choices.
        if GamepadInput.keyboardMouseAvailable, controllerMode == "dinput" { setenv("MADEIRA_DINPUT_PAD", "1", 1) }
        else if MadeiraConfig.get("env.MADEIRA_DINPUT_PAD") == nil { unsetenv("MADEIRA_DINPUT_PAD") }
        if let anisotropyLimit, [1, 2, 4, 8].contains(anisotropyLimit) { setenv("DXMT_D9_ANISO_LIMIT", String(anisotropyLimit), 1) }
        else { unsetenv("DXMT_D9_ANISO_LIMIT") }
        // Set or unset, so a previous session's choice never stays.
        if avx == true { setenv("MADEIRA_FEX_AVX", "1", 1) } else { unsetenv("MADEIRA_FEX_AVX") }
        if frameGeneration == true { setenv("MADEIRA_FRAMEGEN", "1", 1) } else { unsetenv("MADEIRA_FRAMEGEN") }
        if fastCPU == true { setenv("FEX_TSOENABLED", "0", 1) } else { unsetenv("FEX_TSOENABLED") }
        // "Report an NVIDIA GPU": DXMT's vendor extension (DXGI vendor 10DE,
        // NVAPI), with DXGI's output carrying user32's monitor and mode list so
        // the game finds its monitor on the adapter. The device id goes into
        // DXMT_CONFIG (ContentView); win32u reads DXMT_ENABLE_NVEXT for the
        // registry adapter. Set or unset, so one game's choice never leaks into
        // the next session; when set, it wins over madeira.cfg's lines for the
        // same keys (ml1184's per-launch list in WineProcessBridge.m).
        if reportNVIDIA == true {
            setenv("DXMT_ENABLE_NVEXT", "1", 1)
            setenv("DXMT_WSI_MONITOR_IDENTITY", "1", 1)
            setenv("DXMT_WSI_MODE_TABLE", "1", 1)
        } else {
            unsetenv("DXMT_ENABLE_NVEXT")
            unsetenv("DXMT_WSI_MONITOR_IDENTITY")
            unsetenv("DXMT_WSI_MODE_TABLE")
        }
        // Fastsync's per-game switches, only when Settings chose Fastsync; with Madsync
        // (the default) or Wine's standard sync nothing is exported here.
        if SyncEngine.current == .fastsync {
            let mode = MadeiraConfig.get("env.MADEIRA_FASTSYNC") ?? "auto"
            setenv("MADEIRA_FASTSYNC", fastSync == false ? "0" : mode, 1)
            // Only a game's own choice; otherwise madeira.cfg's env.MADEIRA_FASTSYNC_SEM applies.
            if let sem = semaphoreFastPath { setenv("MADEIRA_FASTSYNC_SEM", sem ? "1" : "0", 1) }
            else { unsetenv("MADEIRA_FASTSYNC_SEM") }
        }
        madeira_set_vsync_locked(effectiveFPSMode)
        // This game's own lines; a launch without any unsets the previous game's.
        do {
            let pairs = try MadeiraConfig.applyGame(gameConfigText)
            if !pairs.isEmpty {
                LogStore.shared.log("[game-cfg] " + pairs.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
            }
        } catch {
            LogStore.shared.log("[game-cfg] this game's config could not be written: \(error.localizedDescription)")
        }
        fputs("[frontend] launch profile applied\n", stderr)
        if usesLaunchOptions {
            fputs("[library] ml1163 start=\(runsInDesktop ? "desktop" : "direct") batch=\(isBatch ? 1 : 0) services=\(servicesScript != nil ? 1 : 0) cwd=\(launchDirectory)\n", stderr)
        }
        LogStore.shared.log("[display-shape] resolution=\(launchResolution)"
            + (launchResolution != resolution ? " (\(resolution))" : "") + " mode=\(displayMode.rawValue)")
    }

    /// EmuPC: the virtual monitor for this start. On a TV (ExternalDisplay) a game left
    /// at the default, the phone's shape, gets 1280x720 so it fills the 16:9 screen; a
    /// chosen Resolution is kept.
    var sessionResolution: String {
        guard ExternalDisplay.shared.hostView != nil, resolution == ResolutionChoices.defaultValue else { return launchResolution }
        LogStore.shared.log("[external-display] \(title): 1280x720 on the TV (was \(resolution))")
        return "1280x720"
    }

    /// What the bridge starts. Set on the main thread before the session begins.
    func configureLaunch() {
        // "The game"'s identity and the launch's working folder, for this launch only
        // (the bridge reads and clears them); every other launch starts without them.
        unsetenv("MADEIRA_STEAM_APPID"); unsetenv("MADEIRA_STEAM_APPPATH"); unsetenv("MADEIRA_WORKDIR"); unsetenv("MADEIRA_NO_STEAM_IDENTITY")
        if steamAppID != nil {
            // A Steam game through Madeira Dock: Dock has set what starts (ContentView.startDock);
            // the virtual monitor follows this entry's Resolution, as below. "The game" starts
            // its own program below, like any library game.
            if !startsSteamGameDirectly {
                let size = sessionResolution
                GuestDisplay.configureSessionDefault(view: CGSize(width: 1280, height: 720), knob: size)
                syncGameDisplayRegistry(resolution: size)
                return
            }
        }
        if bigPicture == true { Self.writeBigPictureBatch() }   // ml2021: the batch the desktop-mode launch runs
        let parent = desktop == true ? nil : epicParent
        let command = desktop == true ? (exe: "explorer.exe", args: launchArguments) : launchCommand(parent: parent)
        if parent != nil { fputs("[epic-parent] ml2320 the game starts as EpicGamesLauncher.exe's child\n", stderr) }
        setenv("MADEIRA_EXE", command.exe, 1)
        setenv("MADEIRA_ARGS", LaunchArgumentText.plain(command.args), 1)
        // Export both choices: unsetting Directly lets a global env.MADEIRA_DESKTOP=1
        // turn the desktop back on when the bridge applies madeira.cfg.
        setenv("MADEIRA_DESKTOP", desktop == true || runsInDesktop ? "1" : "0", 1)
        // The folder of the program the player plays, for the session's code-buffer budget
        // (virtual_ios.c ios_pool_fg_class); a Dock start publishes its game's in MadeiraDock.configure.
        if let gameFolder { setenv("MADEIRA_GAME_FOLDER", gameFolder, 1) } else { unsetenv("MADEIRA_GAME_FOLDER") }
        if startsSteamGameDirectly, let steamAppID {
            // The game's own Steam identity (SteamAppId, SteamGameId, SteamAppPath = its install
            // folder) instead of the bridge's fixed one.
            setenv("MADEIRA_STEAM_APPID", String(steamAppID), 1)
            setenv("MADEIRA_STEAM_APPPATH", windowsPath, 1)
        }
        // ml2310: a game from another store is not a Steam game. With the bridge's fixed Steam
        // identity its launcher took its Steam path and failed; env.MADEIRA_STORE_STEAM_IDENTITY=1
        // publishes it as before.
        if epicAppName != nil, MadeiraConfig.get("env.MADEIRA_STORE_STEAM_IDENTITY") != "1" {
            setenv("MADEIRA_NO_STEAM_IDENTITY", "1", 1)
        }
        // ml1163: a game starts in launchDirectory (a chosen folder, Steam's for "The game",
        // else the program's own). It is exported when the bridge's default, the folder of
        // what it starts, differs: explorer.exe (desktop mode) and cmd.exe (a .bat, the
        // services batch) live elsewhere. The Desktop entry keeps explorer's default.
        if desktop != true, launchDirectory != Self.folder(of: command.exe) {
            setenv("MADEIRA_WORKDIR", launchDirectory, 1)
        }
        // Every session's virtual monitor takes this entry's Resolution
        // (MADEIRA_SCREEN_W/H, source "knob"); for the Desktop entry it is the
        // same size as its /desktop= argument.
        let size = sessionResolution
        GuestDisplay.configureSessionDefault(view: CGSize(width: 1280, height: 720), knob: size)
        syncGameDisplayRegistry(resolution: size)
    }

    /// Updates saved HKCU display dimensions for games that cache their first-run
    /// resolution in the registry and render into a top-left sub-viewport when the
    /// virtual monitor changes later (Rayman Legends: HKCU\Software\Ubisoft\Rayman Legends\Settings
    /// ScreenWidth/ScreenHeight). Only rewrites an existing Settings key while no
    /// wineserver runs, leaving first-boot initialization and other settings untouched.
    private func syncGameDisplayRegistry(resolution: String) {
        guard wineserver_is_running() == 0,
              GameRecommendations.recommendation(for: self)?.id == GameRecommendations.raymanLegends.id else { return }
        let parts = resolution.lowercased().split(separator: "x").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 2, (640...3840).contains(parts[0]), (360...2160).contains(parts[1]) else { return }
        let prefix = MadeiraDock.prefix
        let key = "Software\\Ubisoft\\Rayman Legends\\Settings"
        let header = "[" + SteamInstallRegistry.text(key, quote: "[]") + "]"
        guard let text = try? String(contentsOf: prefix.appendingPathComponent("user.reg"), encoding: .utf8),
              text.range(of: header, options: .caseInsensitive) != nil else { return }
        let values = [
            SteamInstallValue(hive: .user, key: key, name: "ScreenWidth", data: .dword(UInt32(parts[0])), followsInstall: true),
            SteamInstallValue(hive: .user, key: key, name: "ScreenHeight", data: .dword(UInt32(parts[1])), followsInstall: true),
            // EmuPC #36 (2.1.1 log): in exclusive fullscreen the game shrank its window to 0x0 and hid it
            // when Ubisoft Connect's window opened, and kept running unseen. Windowed, it stays shown;
            // EmuPC's virtual monitor is the game's size anyway.
            SteamInstallValue(hive: .user, key: key, name: "FullScreen", data: .dword(0), followsInstall: true),
        ]
        do {
            let changed = try SteamInstallRegistry.write(values, prefix: prefix)
            if changed > 0 {
                LogStore.shared.log("[display-shape] Rayman Legends registry synced to \(parts[0])x\(parts[1])")
            }
        } catch {
            LogStore.shared.log("[display-shape] could not sync Rayman Legends registry: \(error.localizedDescription)")
        }
    }
}

/// Writes madeira-library.json off the main thread (encoding the whole library on main cost a frame per save, and a Steam refresh
/// saves once per game). Snapshots coalesce (only the newest is written), and the app finishes the last write before it suspends.
final class LibraryFileWriter: @unchecked Sendable {
    static let shared = LibraryFileWriter()
    private struct Document: Codable { var version: Int; var entries: [LibraryEntry] }
    private let queue = DispatchQueue(label: "madeira.library-writer", qos: .utility)
    private let lock = NSLock()
    private var latest: (entries: [LibraryEntry], file: URL, failed: (Error) -> Void)?

    private nonisolated(unsafe) static var created = false
    private static let createdLock = NSLock()

    /// Waits for a queued write to land, so a direct write after it is never overtaken by an older snapshot. Does nothing, and creates
    /// nothing, when the writer was never used.
    static func drain() {
        createdLock.lock(); let used = created; createdLock.unlock()
        if used { shared.queue.sync {} }
    }

    private init() {
        Self.createdLock.lock(); Self.created = true; Self.createdLock.unlock()
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [queue] _ in
            queue.sync {}   // returns once the queued write has finished
        }
    }

    static func encode(_ entries: [LibraryEntry], to file: URL) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(Document(version: 1, entries: entries)).write(to: file, options: .atomic)
    }

    func writeNow(_ entries: [LibraryEntry], to file: URL) throws {
        try queue.sync {
            lock.lock(); latest = nil; lock.unlock()   // this snapshot is newer than any waiting one
            try Self.encode(entries, to: file)
        }
    }

    func write(_ entries: [LibraryEntry], to file: URL, failed: @escaping @MainActor (Error) -> Void) {
        lock.lock()
        let idle = latest == nil
        latest = (entries, file, { error in DispatchQueue.main.async { MainActor.assumeIsolated { failed(error) } } })
        lock.unlock()
        guard idle else { return }   // the queued drain takes the newest
        queue.async { [self] in
            lock.lock(); let job = latest; latest = nil; lock.unlock()
            guard let job else { return }
            do { try Self.encode(job.entries, to: job.file) } catch { job.failed(error) }
        }
    }
}

/// What one change of the library document was, for the readers that can do less than a full rebuild.
/// `metadata`: only facts the app read about installed files (size, bits, graphics API) changed, on `ids`.
/// `edit`: anything else (the user's own change, an import, a removal).
struct LibraryPublication {
    enum Kind { case edit, metadata }
    var revision: Int
    var kind: Kind
    var ids: Set<UUID>
}

final class LibraryModel: ObservableObject {
    static let shared = LibraryModel()
    static let documents: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    /// drive_c with its symlinks resolved. Resolving stats every path component, and the new grid reads this for each card
    /// that appears, so with it on the answer is kept once the folder exists (until then each read looks again). With it
    /// off every read resolves, as it always did.
    static var drive: URL {
        driveLock.lock(); defer { driveLock.unlock() }
        let keeps = LibraryGridArm.enabled
        if keeps, let resolvedDrive { return resolvedDrive }
        let folder = documents.appendingPathComponent("wine/drive_c", isDirectory: true).resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        if keeps, FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue { resolvedDrive = folder }
        return folder
    }
    private nonisolated(unsafe) static var resolvedDrive: URL?
    private static let driveLock = NSLock()
    @Published var enabled = false
    @Published var entries: [LibraryEntry] = []
    /// The library document's change counter and the last changes (newest last). `persist` is the only writer.
    private(set) var revision = 0
    private var publicationLog: [LibraryPublication] = []
    /// What changed after `revision`, oldest first; nil when the log no longer reaches back that far.
    func publications(since revision: Int) -> [LibraryPublication]? {
        if revision == self.revision { return [] }
        guard let first = publicationLog.first, first.revision <= revision + 1 else { return nil }
        return publicationLog.filter { $0.revision > revision }
    }
    private func record(_ kind: LibraryPublication.Kind, _ ids: Set<UUID>) {
        revision += 1
        publicationLog.append(LibraryPublication(revision: revision, kind: kind, ids: ids))
        if publicationLog.count > 32 { publicationLog.removeFirst(publicationLog.count - 32) }
    }
    @Published var current: UUID?
    @Published var activeEntry: LibraryEntry?
    @Published var menu = false
    /// The starting screen's "Stop launching?" prompt (B on a controller).
    @Published var confirmStop = false
    @Published var performance = false
    @Published var liveLogs = false
    @Published var fpsMode = 1
    /// The session's controller mode (LibraryEntry.controllerMode): "keys" or nil.
    @Published var controllerMode: String? {
        didSet { if oldValue != controllerMode { applyControllerMode() } }
    }
    /// The session's binds table (LibraryEntry.controllerBinds); a change rebuilds
    /// the driver's bindings at once, so the binds page is live.
    @Published var controllerBinds: [String: ControlAction] = [:] {
        didSet { if oldValue != controllerBinds { applyControllerMode() } }
    }
    /// The session's right-stick mouse vertical speed (LibraryEntry.padMouseVertical).
    @Published var padMouseVertical: Double = 1 {
        didSet { if oldValue != padMouseVertical { applyControllerMode() } }
    }
    /// The session's gyro aim and turbo (LibraryEntry.padAssist); the pad sampler takes a change at once.
    @Published var padAssist: PadAssistSettings? {
        didSet { if oldValue != padAssist { GamepadInput.shared.setPadAssist(current == nil ? nil : padAssist) } }
    }
    /// The session's touch-control opacity (the entry's Control opacity).
    @Published var opacity = 0.7
    /// The session's Aspect & scaling; MetalBackedView lays the game out with it.
    @Published var displayMode = DisplayMode.fit {
        didSet { if displayMode != oldValue { MetalBackedView.refreshDisplayMode(reason: "mode-toggle") } }
    }
    @Published var error: String? { didSet { if error != nil { preparing = nil } } }
    @Published var sessionMessage = ""
    private var smallPoolNoted = false
    /// Quit game was asked for and the program is still running after `forceCloseAfter`
    /// seconds: a frozen program never handles Alt+F4, so the menu offers to close Madeira.
    @Published var forceCloseOffered = false
    static let forceCloseAfter: TimeInterval = 10
    /// A Dock session whose game ended: Madeira Dock shut Valve's client down, and
    /// explorer's desktop is asked to close so the session returns to the library.
    /// Close Madeira is offered if the session is still up `forceCloseAfter` seconds later.
    @Published var dockGameEnded = false
    private var dockGameEndedAt: Date?
    private var quitRequestedAt: Date?
    @Published var launching = false
    @Published var overlayFields = ["FPS", "Frame time", "RAM", "Battery"]
    private var launchPresent: UInt64 = 0
    private var launchSurface: UInt64 = 0
    private var launchStarted = Date()
    /// Read by the starting screen for its elapsed-time line.
    var launchStartedAt: Date { launchStarted }
    @Published var launchSlow = false
    @Published var launchLogs = false
    private var launchDismissLogged = false
    var menuButtonRect = CGRect.zero
    var performanceRect = CGRect.zero
    var micButtonRect = CGRect.zero
    /// The in-game menu and the starting screen take every touch.
    var blocksGameplayTouch: Bool { preparing != nil || (current != nil && (menu || launching)) }
    private var timer: Timer?
    private var sawProcess = false
    // Why a session ended by itself (not Quit): the program the app launched
    // exited with a Windows error (wine_crash_exit_status, WineProcessBridge.m).
    // MADEIRA_EXIT_REPORT=0 returns to the library without a message.
    private var quitRequested = false
    private func exitReport() -> String? {
        guard !quitRequested, MadeiraConfig.flag("MADEIRA_EXIT_REPORT") else { return nil }
        var status: UInt32 = 0
        guard wine_crash_exit_status(&status) != 0 else { return nil }
        LogStore.shared.log("[exit-report] status=0x\(String(status, radix: 16))")
        let kind = status == 0xC0000005 ? " (memory access violation)" : status == 0xC0000017 ? " (out of memory)" : ""
        return "The game stopped with Windows error 0x\(String(status, radix: 16, uppercase: true))\(kind). Export the diagnostic log to report it."
    }
    /// A game in a Madeira Dock session asked Steam to start another game (steam://run/<App ID>;
    /// ntdll refused steam.exe and reported it, WineProcessBridge.m): the next app run starts that
    /// game (NextSteamApp), since a second session cannot start in this one. Black Ops II's
    /// campaign does this when the player chooses Zombies.
    private func steamRunRequest() -> String? {
        var appID: UInt32 = 0
        guard !quitRequested, wine_steam_run_request(&appID) != 0 else { return nil }
        let id = Int(appID)
        let name = entries.first { $0.steamAppID == id }?.title
            ?? MadeiraDock.games(drive: MadeiraDock.drive).first { $0.id == id }?.name
        LogStore.shared.log("[dock-steam-run] the game asked Steam to start app \(id)\(name == nil ? ", which is not installed" : "")")
        guard let name else { return nil }
        NextSteamApp.set(id)
        return "The game asked to start \(name). EmuPC runs one game per app session: close EmuPC and open it again, and \(name) starts by itself."
    }
    private var readOnly = false
    private var metadataInFlight = Set<UUID>()
    /// Entries whose scan result waits for the scroll to end (a card that reappears meanwhile does not scan again).
    private var metadataPending = Set<UUID>()
    private var steamMetadataInFlight = Set<Int>()
    private var savedControls: [TouchControl] = []
    private var savedLayout: String?
    private var savedZones: [GestureZone] = []
    private var savedVisible = true
    private var savedSize = 1.0
    /// The session's first frame makes the drawable's shape known (Aspect).
    private var laidOutAfterFirstPresent = false
    private struct Document: Codable { var version: Int; var entries: [LibraryEntry] }
    private var file: URL { Self.documents.appendingPathComponent("madeira-library.json") }

    private init() {
        refreshFlag()
        if FileManager.default.fileExists(atPath: file.path) {
            do {
                let doc = try JSONDecoder().decode(Document.self, from: Data(contentsOf: file))
                guard doc.version == 1 else { throw LibraryError.message("This library uses a newer format.") }
                entries = doc.entries
            } catch {
                readOnly = true
                self.error = "Library could not be opened. The original file was preserved. " + error.localizedDescription
            }
        }
        resetPhoneResolution()
        followScreenDefaults()
        // A foldable's second screen shape can first appear while the app runs.
        _ = NotificationCenter.default.addObserver(forName: ResolutionChoices.screenChanged, object: nil, queue: .main) { _ in
            LibraryModel.shared.followScreenDefaults()
        }
        applyRecommendations()
    }

    /// madeira-bcd: games already in the library get Madeira's recommended settings
    /// when they are due (GameRecommendationsApply.swift); the entries' own fields
    /// are saved here.
    private func applyRecommendations() {
        guard !readOnly else { return }
        var next = entries
        var changed = false
        for i in next.indices {
            if GameRecommendations.prepare(&next[i]) { changed = true }
        }
        if changed { persist(next) }
    }

    /// ml1172: every new entry used to get 1408x648, a 19.5:9 phone's shape.
    /// On a screen of another shape (an iPad: a third of it black in Fit)
    /// those entries are reset once to this device's default. Nothing tells a
    /// deliberate 1408x648 from the old default, so a game set to it on purpose
    /// is reset too; on a 19.5:9 iPhone nothing changes.
    private func resetPhoneResolution() {
        let key = "madeira.ml1172.resolution-reset"
        guard !readOnly, !UserDefaults.standard.bool(forKey: key) else { return }
        let phone = "1408x648"
        let reset = ResolutionChoices.fills(1408, 648) ? 0 : entries.filter { $0.resolution == phone }.count
        if reset > 0 {
            var next = entries
            for i in next.indices where next[i].resolution == phone { next[i].resolution = ResolutionChoices.defaultValue }
            guard persist(next, wait: true) else { return }   // try again at the next start
        }
        UserDefaults.standard.set(true, forKey: key)
        LogStore.shared.log("[library] ml1172 resolution default \(ResolutionChoices.defaultValue); \(reset) entries reset from \(phone)")
    }

    /// Foldables: once this device has shown a second screen shape (a
    /// foldable), entries still on the default (or the 720-line size) of a shape
    /// it has shown take the token instead, once, so they start screen-shaped on
    /// either screen. A device with one screen never meets the condition. A size
    /// chosen on purpose that equals such a default converts too; nothing tells
    /// them apart (as with ml1172).
    private func followScreenDefaults() {
        let key = "madeira.resolution.follow-screen"
        guard !readOnly, ResolutionChoices.severalScreens, !UserDefaults.standard.bool(forKey: key) else { return }
        let tokens = ResolutionChoices.followTokens(for: ResolutionChoices.seenScreens)
        var next = entries, converted = 0
        for i in next.indices {
            if let token = tokens[next[i].resolution] { next[i].resolution = token; converted += 1 }
        }
        if converted > 0 { guard persist(next, wait: true) else { return } }   // try again at the next change or start
        UserDefaults.standard.set(true, forKey: key)
        LogStore.shared.log("[library] resolution follows the screen: \(converted) entries converted"
            + " (shapes \(ResolutionChoices.seenScreens.map(ResolutionChoices.encode).joined(separator: " ")))")
    }

    func refreshFlag() {
        guard current == nil, wine_process_is_running() == 0 else { return }
        // Fixed for the whole run (FrontendChoice); a change applies at the next start.
        let allowed = FrontendChoice.startup.useNew
        if enabled != allowed { fputs("[frontend] library enabled=\(allowed ? 1 : 0)\n", stderr) }
        enabled = allowed
        LibraryController.shared.configure(enabled: allowed, ownsInput: allowed)
    }

    func save(_ entry: LibraryEntry, metadata: Bool = false) {
        guard !readOnly else { error = "The library file could not be read. Preserve or repair it before making changes."; return }
        var next = entries
        var entry = entry
        // madeira-bcd: a game seen for the first time gets Madeira's recommended settings
        // (GameRecommendationsApply.swift): a finished Steam download, a new or saved entry.
        let isNew = !next.contains { $0.id == entry.id || (entry.steamAppID != nil && $0.steamAppID == entry.steamAppID) }
        GameRecommendations.prepare(&entry, new: isNew)
        // A Steam game has one entry: a details page opened before its card first saved
        // one (refreshSteamMetadata) updates that entry.
        if let i = next.firstIndex(where: { $0.id == entry.id }) ??
            next.firstIndex(where: { entry.steamAppID != nil && $0.steamAppID == entry.steamAppID }) ??
            next.firstIndex(where: { entry.gogProductID != nil && $0.gogProductID == entry.gogProductID }) ??
            next.firstIndex(where: { entry.itchGameID != nil && $0.itchGameID == entry.itchGameID }) ??
            next.firstIndex(where: { entry.epicAppName != nil && $0.epicAppName == entry.epicAppName }) ??
            next.firstIndex(where: { entry.eaOfferID != nil && $0.eaOfferID == entry.eaOfferID }) ??
            next.firstIndex(where: { entry.amazonProductID != nil && $0.amazonProductID == entry.amazonProductID }) {
            // A details sheet may predate an asynchronous metadata refresh.
            if (next[i].metadataChecked ?? .distantPast) > (entry.metadataChecked ?? .distantPast) {
                entry.folderBytes = next[i].folderBytes; entry.graphicsAPI = next[i].graphicsAPI
                entry.bits = next[i].bits; entry.steamMetadataInstall = next[i].steamMetadataInstall
                entry.metadataChecked = next[i].metadataChecked
                entry.metadataRevision = next[i].metadataRevision
            }
            next[i] = entry
        } else { next.append(entry) }
        persist(next, metadata: metadata ? [entry.id] : nil)
    }
    func remove(_ id: UUID) {
        persist(entries.filter { $0.id != id })
    }
    /// A Steam game's library entry, which holds its per-game settings
    /// (SteamGames.swift). A game without one gets a new entry made from what
    /// Steam installed; it is saved when its details page closes or it is
    /// played. An existing entry follows the install folder Steam records.
    func steamEntry(_ game: DockGame, title: String? = nil) -> LibraryEntry {
        let folder = game.library + "/common/" + game.installDir
        if var entry = entries.first(where: { $0.steamAppID == game.id }) {
            entry.relativePath = folder
            return entry
        }
        var entry = LibraryEntry(title: title ?? game.name, relativePath: folder, bits: 0)
        entry.steamAppID = game.id
        KnownGameProfiles.apply(&entry)   // EmuPC
        entry.folderBytes = SteamInstallFiles.sizeOnDisk(appID: game.id, steamApps: Self.drive.appendingPathComponent(game.library, isDirectory: true))
        return entry
    }
    /// A Steam download finished (SteamOwnedLibrary): the game gets its library
    /// entry, or an existing one keeps its title, artwork and settings.
    func upsertSteam(_ game: DockGame, title: String) {
        guard !readOnly else { return }
        var entry = steamEntry(game, title: title)
        entry.folderBytes = SteamInstallFiles.sizeOnDisk(appID: game.id, steamApps: Self.drive.appendingPathComponent(game.library, isDirectory: true)) ?? entry.folderBytes
        save(entry)
    }
    /// A Steam game was uninstalled: its entry goes with its files.
    func removeSteam(appID: Int) {
        steamMetadataWaiting[appID] = nil
        guard entries.contains(where: { $0.steamAppID == appID }) else { return }
        persist(entries.filter { $0.steamAppID != appID })
    }
    /// A store's cover art as a JPEG of at most 1200 pixels, or nil.
    static func storeCover(_ url: URL) async -> Data? {
        guard url.scheme == "https", let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count < 20_000_000,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                             kCGImageSourceThumbnailMaxPixelSize: 1200,
                                                                             kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
        else { return nil }
        return UIImage(cgImage: thumbnail).jpegData(compressionQuality: 0.85)
    }
    /// A GOG download finished (GOGLibrary): the game gets its library entry, or an
    /// existing one follows the new build's program and keeps its title, artwork and
    /// settings. Arguments and working folder follow GOG's play task unless the player
    /// changed them. A new entry gets GOG's cover art as its cover image.
    @MainActor
    func upsertGOG(_ game: GOGInstalledGame, previous: GOGInstalledGame?, cover: URL?) async {
        guard !readOnly else { return }
        let existing = entries.first { $0.gogProductID == game.productID }
        var entry = existing ?? LibraryEntry(title: game.title, relativePath: game.programPath, bits: 0)
        entry.gogProductID = game.productID
        entry.relativePath = game.programPath
        entry.folderBytes = game.installBytes
        if existing == nil || entry.arguments == (previous?.arguments ?? "") { entry.arguments = game.arguments }
        if existing == nil || entry.workingDirectory == previous?.workingWindowsPath { entry.workingDirectory = game.workingWindowsPath }
        let program = Self.drive.appendingPathComponent(game.programPath)
        if let inspected = await Task.detached(priority: .utility, operation: { try? LibraryModel.inspect(program) }).value {
            entry.bits = inspected.bits
            entry.graphicsAPI = inspected.graphicsAPI ?? entry.graphicsAPI
        }
        if entry.coverFile == nil, let cover, let jpeg = await Self.storeCover(cover) {
            let dir = Self.documents.appendingPathComponent("madeira-art", isDirectory: true)
            let name = entry.id.uuidString + ".jpg"
            if (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil,
               (try? jpeg.write(to: dir.appendingPathComponent(name), options: .atomic)) != nil {
                entry.coverFile = name
            }
        }
        entry.metadataChecked = nil
        save(entry)
    }
    /// A GOG game was uninstalled: its entry goes with its files.
    func removeGOG(productID: String) {
        guard entries.contains(where: { $0.gogProductID == productID }) else { return }
        persist(entries.filter { $0.gogProductID != productID })
    }
    /// An itch.io download finished (ItchLibrary): the game gets its library entry, or an
    /// existing one follows the new program and keeps its title, artwork and settings.
    /// A new entry gets itch.io's cover art as its cover image. While its program is an
    /// installer (ItchSetup), the entry starts in the Wine desktop with Windows services
    /// first; once the installer has installed the game, it starts directly again.
    @MainActor
    func upsertItch(_ game: ItchInstalledGame, cover: URL?, setupFinished: Bool = false) async {
        guard !readOnly else { return }
        var entry = entries.first { $0.itchGameID == game.gameID } ?? LibraryEntry(title: game.title, relativePath: game.programPath, bits: 0)
        entry.itchGameID = game.gameID
        entry.relativePath = game.programPath
        if game.setup != nil {
            entry.launchMode = "desktop"; entry.startServices = true
        } else if setupFinished {
            entry.launchMode = nil; entry.startServices = nil
        }
        entry.folderBytes = game.installBytes
        let program = Self.drive.appendingPathComponent(game.programPath)
        if let inspected = await Task.detached(priority: .utility, operation: { try? LibraryModel.inspect(program) }).value {
            entry.bits = inspected.bits
            entry.graphicsAPI = inspected.graphicsAPI ?? entry.graphicsAPI
        }
        if entry.coverFile == nil, let cover, let jpeg = await Self.storeCover(cover) {
            let dir = Self.documents.appendingPathComponent("madeira-art", isDirectory: true)
            let name = entry.id.uuidString + ".jpg"
            if (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil,
               (try? jpeg.write(to: dir.appendingPathComponent(name), options: .atomic)) != nil {
                entry.coverFile = name
            }
        }
        entry.metadataChecked = nil
        save(entry)
    }
    /// An itch.io game was uninstalled: its entry goes with its files.
    func removeItch(gameID: Int) {
        guard entries.contains(where: { $0.itchGameID == gameID }) else { return }
        persist(entries.filter { $0.itchGameID != gameID })
    }
    /// An EA download finished (EALibrary): the game gets its library entry, or an
    /// existing one follows the new build's program and keeps its title, artwork and
    /// settings. Arguments follow the build's manifest unless the player changed them.
    /// A new entry gets EA's cover art as its cover image.
    @MainActor
    func upsertEA(_ game: EAInstalledGame, previous: EAInstalledGame?, cover: URL?) async {
        guard !readOnly else { return }
        let existing = entries.first { $0.eaOfferID == game.offerID }
        var entry = existing ?? LibraryEntry(title: game.title, relativePath: game.programPath, bits: 0)
        entry.eaOfferID = game.offerID
        entry.relativePath = game.programPath
        entry.folderBytes = game.installBytes
        if existing == nil || entry.arguments == (previous?.arguments ?? "") { entry.arguments = game.arguments }
        let program = Self.drive.appendingPathComponent(game.programPath)
        if let inspected = await Task.detached(priority: .utility, operation: { try? LibraryModel.inspect(program) }).value {
            entry.bits = inspected.bits
            entry.graphicsAPI = inspected.graphicsAPI ?? entry.graphicsAPI
        }
        if entry.coverFile == nil, let cover, let jpeg = await Self.storeCover(cover) {
            let dir = Self.documents.appendingPathComponent("madeira-art", isDirectory: true)
            let name = entry.id.uuidString + ".jpg"
            if (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil,
               (try? jpeg.write(to: dir.appendingPathComponent(name), options: .atomic)) != nil {
                entry.coverFile = name
            }
        }
        entry.metadataChecked = nil
        save(entry)
    }
    /// An EA game was uninstalled: its entry goes with its files.
    func removeEA(offerID: String) {
        guard entries.contains(where: { $0.eaOfferID == offerID }) else { return }
        persist(entries.filter { $0.eaOfferID != offerID })
    }
    /// An Epic download finished (EpicLibrary): the game gets its library entry, or an
    /// existing one follows the new build's program and keeps its title, artwork and
    /// settings. A new entry gets Epic's cover art as its cover image.
    @MainActor
    func upsertEpic(_ game: EpicInstalledGame, cover: URL?) async {
        guard !readOnly else { return }
        var entry = entries.first { $0.epicAppName == game.appName } ?? LibraryEntry(title: game.title, relativePath: game.programPath, bits: 0)
        entry.epicAppName = game.appName
        entry.relativePath = game.programPath
        entry.folderBytes = game.installBytes
        let program = Self.drive.appendingPathComponent(game.programPath)
        if let inspected = await Task.detached(priority: .utility, operation: { try? LibraryModel.inspect(program) }).value {
            entry.bits = inspected.bits
            entry.graphicsAPI = inspected.graphicsAPI ?? entry.graphicsAPI
        }
        if entry.coverFile == nil, let cover, let jpeg = await Self.epicCover(cover) {
            let dir = Self.documents.appendingPathComponent("madeira-art", isDirectory: true)
            let name = entry.id.uuidString + ".jpg"
            if (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil,
               (try? jpeg.write(to: dir.appendingPathComponent(name), options: .atomic)) != nil {
                entry.coverFile = name
            }
        }
        entry.metadataChecked = nil
        save(entry)
    }
    /// Epic's cover art as a JPEG of at most 1200 pixels, or nil.
    private static func epicCover(_ url: URL) async -> Data? {
        guard url.scheme == "https", let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count < 20_000_000,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                             kCGImageSourceThumbnailMaxPixelSize: 1200,
                                                                             kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
        else { return nil }
        return UIImage(cgImage: thumbnail).jpegData(compressionQuality: 0.85)
    }
    /// An Epic game was uninstalled: its entry goes with its files.
    func removeEpic(appName: String) {
        guard entries.contains(where: { $0.epicAppName == appName }) else { return }
        persist(entries.filter { $0.epicAppName != appName })
    }
    /// An Amazon Games download finished (AmazonLibrary): the game gets its library entry,
    /// or an existing one follows the new build's program and keeps its title, artwork and
    /// settings. Arguments and working folder follow the build's fuel.json unless the
    /// player changed them. A new entry gets Amazon's art as its cover image.
    @MainActor
    func upsertAmazon(_ game: AmazonInstalledGame, previous: AmazonInstalledGame?, cover: URL?) async {
        guard !readOnly else { return }
        let existing = entries.first { $0.amazonProductID == game.productID }
        var entry = existing ?? LibraryEntry(title: game.title, relativePath: game.programPath, bits: 0)
        entry.amazonProductID = game.productID
        entry.relativePath = game.programPath
        entry.folderBytes = game.installBytes
        if existing == nil || entry.arguments == (previous?.arguments ?? "") { entry.arguments = game.arguments }
        if existing == nil || entry.workingDirectory == previous?.workingWindowsPath { entry.workingDirectory = game.workingWindowsPath }
        let program = Self.drive.appendingPathComponent(game.programPath)
        if let inspected = await Task.detached(priority: .utility, operation: { try? LibraryModel.inspect(program) }).value {
            entry.bits = inspected.bits
            entry.graphicsAPI = inspected.graphicsAPI ?? entry.graphicsAPI
        }
        if entry.coverFile == nil, let cover, let jpeg = await Self.storeCover(cover) {
            let dir = Self.documents.appendingPathComponent("madeira-art", isDirectory: true)
            let name = entry.id.uuidString + ".jpg"
            if (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil,
               (try? jpeg.write(to: dir.appendingPathComponent(name), options: .atomic)) != nil {
                entry.coverFile = name
            }
        }
        entry.metadataChecked = nil
        save(entry)
    }
    /// An Amazon game was uninstalled: its entry goes with its files.
    func removeAmazon(productID: String) {
        guard entries.contains(where: { $0.amazonProductID == productID }) else { return }
        persist(entries.filter { $0.amazonProductID != productID })
    }
    /// Publishes `next` and writes it. The write (encoding the whole library and replacing the file) happens off the
    /// main thread, newest snapshot wins; `wait` writes before returning and reports whether it worked (start-up).
    @discardableResult
    private func persist(_ next: [LibraryEntry], wait: Bool = false, metadata: Set<UUID>? = nil) -> Bool {
        guard !readOnly else { return false }
        // The background writer and the change log belong to the new grid; with it off, the library is written as it always was.
        if !LibraryGridArm.enabled {
            LibraryFileWriter.drain()   // a snapshot queued while the setting was on lands before this one
            do {
                try LibraryFileWriter.encode(next, to: file)
                entries = next
                return true
            } catch { self.error = "Could not save the library: " + error.localizedDescription; return false }
        }
        if wait {
            do { try LibraryFileWriter.shared.writeNow(next, to: file) } catch {
                self.error = "Could not save the library: " + error.localizedDescription; return false
            }
            record(metadata == nil ? .edit : .metadata, metadata ?? [])
            entries = next
            return true
        }
        record(metadata == nil ? .edit : .metadata, metadata ?? [])
        entries = next
        LibraryFileWriter.shared.write(next, to: file) { [weak self] error in
            self?.error = "Could not save the library: " + error.localizedDescription
        }
        return true
    }

    /// Install size and graphics API, at most once a day per entry.
    @MainActor
    func refreshMetadata(_ id: UUID) async {
        let revision = 12
        guard !metadataInFlight.contains(id), !metadataPending.contains(id), let entry = entries.first(where: { $0.id == id }), entry.desktop != true,
              entry.metadataRevision != revision || Date().timeIntervalSince(entry.metadataChecked ?? .distantPast) > 86400,
              let url = try? Self.executable(entry.relativePath) else { return }
        metadataInFlight.insert(id)
        defer { metadataInFlight.remove(id) }
        let result = await LibraryMetadataScanner.shared.scan(url, drive: Self.drive)
        guard !Task.isCancelled, var updated = entries.first(where: { $0.id == id }) else { return }
        updated.folderBytes = result.bytes
        if let api = result.api { updated.graphicsAPI = api }
        updated.metadataChecked = Date(); updated.metadataRevision = revision
        if LibraryGridArm.enabled {
            let facts = updated
            metadataPending.insert(id)
            // Only the facts read are applied, onto the entry as it is when the grid is still: its settings may have changed meanwhile.
            DeferredMainWork.shared.whenScrollIdle("metadata.\(id)") { [weak self] in
                self?.metadataPending.remove(id)
                guard let self, var current = self.entries.first(where: { $0.id == id }) else { return }
                current.folderBytes = facts.folderBytes; current.graphicsAPI = facts.graphicsAPI
                current.metadataChecked = facts.metadataChecked; current.metadataRevision = facts.metadataRevision
                self.save(current, metadata: true)
            }
        } else { save(updated) }
        fputs("[library-metadata] install scan api=\(updated.graphicsAPI ?? "unknown") bytes=\(result.bytes ?? -1)\n", stderr)
    }

    /// An installed Steam game's library pills (SteamGames.swift): 32-bit or 64-bit and
    /// the graphics API of the program "Start with: The game" would start
    /// (SteamDirectStart.program), and the install size from Steam's install record.
    /// Read off the main thread once per install folder, build and picked program
    /// (again when Steam's launch configuration arrives, or after a day while no
    /// program is known) and kept on the game's entry.
    @MainActor
    func refreshSteamMetadata(_ game: DockGame, title: String) async {
        let revision = 1
        guard !readOnly, game.installed, !steamMetadataInFlight.contains(game.id) else { return }
        steamMetadataInFlight.insert(game.id)
        defer { steamMetadataInFlight.remove(game.id) }
        let drive = Self.drive
        let folder = game.library + "/common/" + game.installDir
        let root = drive.appendingPathComponent(folder, isDirectory: true)
        let steamApps = drive.appendingPathComponent(game.library, isDirectory: true)
        let record = await Task.detached(priority: .utility) {
            (build: SteamInstallFiles.buildID(appID: game.id, steamApps: steamApps),
             size: SteamInstallFiles.sizeOnDisk(appID: game.id, steamApps: steamApps))
        }.value
        let stored = steamMetadataWaiting[game.id] ?? entries.first { $0.steamAppID == game.id }
        let picked = stored?.steamProgramSource == "choice" ? stored?.steamProgram : nil
        let known = SteamOwnedLibrary.shared.game(game.id)?.launches != nil
        let install = "\(folder)#\(record.build ?? 0)#\(picked ?? "")#\(known ? 1 : 0)"
        if let stored, stored.steamMetadataInstall == install, stored.metadataRevision == revision,
           stored.bits != 0 || Date().timeIntervalSince(stored.metadataChecked ?? .distantPast) < 86400 { return }
        // Steam's launch configuration is asked for only when no picked program is installed.
        let kept = await Task.detached(priority: .utility) { picked.flatMap { SteamDirectStart.onDisk($0, in: root, directory: false) } }.value
        let options = kept == nil ? await SteamOwnedLibrary.shared.launchOptions(appID: game.id) : nil
        let program = await Task.detached(priority: .utility) { () -> (url: URL, bits: Int, api: String?)? in
            guard let path = SteamDirectStart.program(picked: kept, options: options, installFolder: root),
                  let inspected = try? LibraryModel.inspect(root.appendingPathComponent(path)) else { return nil }
            return (root.appendingPathComponent(path), inspected.bits, inspected.graphicsAPI)
        }.value
        var api = program?.api
        if let program, let scanned = await LibraryMetadataScanner.shared.scan(program.url, drive: drive, countBytes: false).api { api = scanned }
        guard !Task.isCancelled else { return }
        var updated = steamMetadataWaiting[game.id] ?? entries.first { $0.steamAppID == game.id } ?? LibraryEntry(title: title, relativePath: folder, bits: 0)
        updated.steamAppID = game.id
        updated.relativePath = folder
        updated.bits = program?.bits ?? 0
        updated.graphicsAPI = api
        updated.folderBytes = record.size ?? updated.folderBytes
        updated.steamMetadataInstall = install
        updated.metadataChecked = Date(); updated.metadataRevision = revision
        landSteamMetadata(updated)
        LogStore.shared.log("[steam-games] metadata app=\(game.id) bits=\(updated.bits) api=\(api ?? "unknown")")
    }

    /// Steam metadata results not applied yet, by App ID. A result waits for a short beat (so a launch's results land as one update)
    /// and for the grid to stop scrolling (DeferredMainWork.whenScrollIdle), because applying one republishes the library and
    /// rebuilds the page. Each is the full entry the refresh computed, so a later refresh of the same game reads it as the stored one.
    private var steamMetadataWaiting: [Int: LibraryEntry] = [:]
    private var steamMetadataFlushScheduled = false

    private func landSteamMetadata(_ updated: LibraryEntry) {
        guard LibraryGridArm.enabled, let id = updated.steamAppID else { save(updated); return }
        steamMetadataWaiting[id] = updated
        guard !steamMetadataFlushScheduled else { return }
        steamMetadataFlushScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            DeferredMainWork.shared.whenScrollIdle("steam-metadata") { self?.applySteamMetadata() }
        }
    }

    /// Every waiting result, applied as ONE update and one write. Only the metadata fields are taken, onto the
    /// entry as it is now: the game's settings may have changed in the details page while the result waited.
    private func applySteamMetadata() {
        steamMetadataFlushScheduled = false
        let waiting = steamMetadataWaiting; steamMetadataWaiting = [:]
        guard !waiting.isEmpty else { return }
        guard !readOnly else { return }
        var next = entries
        var changed = Set<UUID>()
        for (id, result) in waiting {
            // save() prepares Madeira's recommended settings (madeira-bcd) for a game seen for the first time and
            // for an existing entry; this path writes the library directly, so it asks for them too.
            guard let i = next.firstIndex(where: { $0.steamAppID == id }) else {
                var fresh = result
                GameRecommendations.prepare(&fresh, new: true)
                next.append(fresh); changed.insert(fresh.id); continue
            }
            GameRecommendations.prepare(&next[i])
            if (next[i].metadataChecked ?? .distantPast) > (result.metadataChecked ?? .distantPast) { continue }
            next[i].relativePath = result.relativePath
            next[i].bits = result.bits; next[i].graphicsAPI = result.graphicsAPI; next[i].folderBytes = result.folderBytes
            next[i].steamMetadataInstall = result.steamMetadataInstall
            next[i].metadataChecked = result.metadataChecked; next[i].metadataRevision = result.metadataRevision
            changed.insert(next[i].id)
        }
        persist(next, metadata: changed)
    }

    /// What an entry can start: an executable, or (ml1163) a batch file run through cmd.exe.
    static let programExtensions: Set<String> = ["exe", "bat", "cmd"]
    /// The path relative to drive_c that reaches `url`, or nil when it is
    /// outside drive_c. Files on an external drive are reached through
    /// drive_c/External/<name> (ExternalDrives.swift).
    static func relativeToDrive(_ url: URL) -> String? {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        if path.hasPrefix(drive.path + "/") { return String(path.dropFirst(drive.path.count + 1)) }
        // EmuPC: EmuPC's own external drive (ExternalDrive.swift), C:\EmuPC Drive.
        if let external = ExternalDrive.rootPath, path.hasPrefix(external + "/") {
            return ExternalDrive.linkName + "/" + path.dropFirst(external.count + 1)
        }
        for root in ExternalDrives.shared.roots {
            if path == root.path { return "External/" + root.name }
            if path.hasPrefix(root.path + "/") {
                return "External/" + root.name + "/" + path.dropFirst(root.path.count + 1)
            }
        }
        return nil
    }
    static func executable(_ relative: String) throws -> URL {
        let url = drive.appendingPathComponent(relative).resolvingSymlinksInPath().standardizedFileURL
        guard relativeToDrive(url) != nil, programExtensions.contains(url.pathExtension.lowercased()),
              FileManager.default.fileExists(atPath: url.path) else {
            throw LibraryError.message(L("Choose an executable (.exe, .bat or .cmd) inside drive_c."))
        }
        return url
    }
    static func inspect(_ url: URL) throws -> LibraryEntry {
        guard let relative = relativeToDrive(url) else {
            throw LibraryError.message(L("The executable must be inside drive_c or an external drive."))
        }
        if ["bat", "cmd"].contains(url.pathExtension.lowercased()) {
            // ml1163: a batch file has no PE header. Like every entry it starts
            // directly by default, as upstream starts every game; the details page
            // warns that Wine then stops when cmd.exe, its first process, exits.
            return LibraryEntry(title: url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "_", with: " "),
                                relativePath: relative, bits: 0)
        }
        let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
        let dos = try h.read(upToCount: 64) ?? Data()
        guard dos.count == 64, dos[0] == 0x4d, dos[1] == 0x5a else { throw LibraryError.message(L("This is not a Windows executable.")) }
        let offset = (0..<4).reduce(UInt64(0)) { $0 | (UInt64(dos[60 + $1]) << ($1 * 8)) }
        guard offset >= 64, offset < 16 * 1024 * 1024 else { throw LibraryError.message(L("Invalid executable header.")) }
        try h.seek(toOffset: offset)
        let pe = try h.read(upToCount: 6) ?? Data()
        guard pe.count == 6, Array(pe.prefix(4)) == [0x50, 0x45, 0, 0] else { throw LibraryError.message(L("Missing PE header.")) }
        let machine = Int(pe[4]) | Int(pe[5]) << 8
        guard machine == 0x14c || machine == 0x8664 else { throw LibraryError.message(L("Only x86 and x64 executables are supported.")) }
        let name = url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "_", with: " ")
        var entry = LibraryEntry(title: name, relativePath: relative, bits: machine == 0x14c ? 32 : 64)
        entry.graphicsAPI = graphicsImports(url)
        return entry
    }

    // Read the PE import directory, rather than guessing from the executable's name.
    static func apiNames(_ imports: [String]) -> Set<String> {
        var levels = Set<String>()
        for name in imports {
            switch name {
            case "ddraw.dll": levels.insert("DirectDraw")
            case "d3d8.dll": levels.insert("D3D8")
            case "d3d9.dll": levels.insert("D3D9")
            case "d3d10.dll", "d3d10_1.dll": levels.insert("D3D10")
            case "d3d11.dll": levels.insert("D3D11")
            case "d3d12.dll": levels.insert("D3D12")
            case "opengl32.dll": levels.insert("OpenGL")
            case "vulkan-1.dll": levels.insert("Vulkan")
            default: break
            }
        }
        return levels
    }
    static func graphicsImports(_ url: URL) -> String? {
        let levels = apiNames(importNames(url))
        return levels.isEmpty ? nil : levels.sorted().joined(separator: " / ")
    }
    static func importNames(_ url: URL) -> [String] {
        guard let h = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? h.close() }
        func read(_ offset: UInt64, _ count: Int) -> Data {
            do { try h.seek(toOffset: offset); return try h.read(upToCount: count) ?? Data() } catch { return Data() }
        }
        func u32(_ data: Data, _ offset: Int) -> UInt32 {
            guard offset >= 0, offset + 4 <= data.count else { return 0 }
            return (0..<4).reduce(0) { $0 | UInt32(data[offset + $1]) << ($1 * 8) }
        }
        let dos = read(0, 64); guard dos.count == 64, dos[0] == 0x4d, dos[1] == 0x5a else { return [] }
        let base = UInt64(u32(dos, 60)); guard base < 16 * 1024 * 1024 else { return [] }
        let header = read(base, 264); guard header.count == 264, u32(header, 0) == 0x4550 else { return [] }
        let sections = Int(header[6]) | Int(header[7]) << 8
        let optSize = Int(header[20]) | Int(header[21]) << 8
        guard sections <= 96, optSize >= 120 else { return [] }
        let pe64 = header[24] == 0x0b && header[25] == 2
        guard header[24] == 0x0b, header[25] == 1 || pe64 else { return [] }
        let imports = u32(header, pe64 ? 144 : 128)
        let delayed = optSize >= (pe64 ? 224 : 208) ? u32(header, pe64 ? 240 : 224) : 0
        let table = read(base + 24 + UInt64(optSize), sections * 40)
        func fileOffset(_ rva: UInt32) -> UInt64? {
            guard table.count == sections * 40 else { return nil }
            for index in 0..<sections {
                let i = index * 40, va = u32(table, index * 40 + 12), size = u32(table, index * 40 + 16)
                if rva >= va, rva - va < size { return UInt64(u32(table, i + 20)) + UInt64(rva - va) }
            }
            return nil
        }
        var names: [String] = []
        for (rva, stride, nameField) in [(imports, 20, 12), (delayed, 32, 4)] {
            guard rva != 0, let start = fileOffset(rva) else { continue }
            for i in 0..<256 {
                let descriptor = read(start + UInt64(i * stride), stride)
                guard descriptor.count == stride else { break }
                var nameRVA = u32(descriptor, nameField); if nameRVA == 0 { break }
                if stride == 32 && u32(descriptor, 0) & 1 == 0 {
                    let imageBase = u32(header, 52)
                    guard !pe64, nameRVA >= imageBase else { continue }
                    nameRVA -= imageBase
                }
                guard let offset = fileOffset(nameRVA) else { continue }
                let data = read(offset, 128)
                let name = String(decoding: data.prefix(while: { $0 != 0 }), as: UTF8.self).lowercased()
                names.append(name)
            }
        }
        return names
    }

    // MARK: session

    /// Wine sessions started in this app run. A second one cannot start in the
    /// same process: the wineserver's permanent objects from the first session
    /// are still there and init_registry aborts on "\Registry". Madeira asks for
    /// a restart instead. MADEIRA_ONE_SESSION_PER_RUN=0 lets the launch go ahead.
    static var sessionsThisRun = 0
    static let restartMessage = L("Restart EmuPC to start another game: swipe EmuPC away in the app switcher, then open it again.")
    @Published var restartNotice: String? { didSet { if restartNotice != nil { preparing = nil } } }
    /// CS_DEBUGGED is set but no debugger is attached (JIT was enabled outside
    /// Madeira): the text of the alert that offers Madeira's own Enable JIT.
    @Published var jitNotice: String? { didSet { if jitNotice != nil { preparing = nil } } }
    /// Play is enabling JIT before starting this entry (ContentView.jitReadyForLaunch):
    /// its Play button reads Starting JIT, with a spinner, until JIT is on or fails.
    @Published var startingJIT: UUID?
    /// A Play still enabling JIT or getting its start ready: the starting screen is up
    /// for it before the session begins (LibraryHUD), so the press goes straight to it.
    @Published var preparing: LibraryEntry?
    private var preparingSince = Date()
    /// The starting screen is up: a session starting, or a Play getting ready.
    var startingScreen: Bool { launching || preparing != nil }
    var startingEntry: LibraryEntry? { launching ? activeEntry : preparing }
    /// When the starting screen went up, for its elapsed-time line.
    var startingSince: Date { launching ? launchStarted : preparingSince }
    func prepare(_ entry: LibraryEntry) {
        guard MadeiraConfig.flag("MADEIRA_LAUNCH_EARLY"), current == nil else { return }   // 0: Play keeps the Game details page up until the session begins
        preparingSince = Date(); preparing = entry
        // The starting screen draws in the controls window (LibraryHUD), which otherwise
        // only comes up with the session's game view.
        TouchControlsHost.attach()
        let id = entry.id
        // A start that neither begins nor reports an error lets the screen go.
        DispatchQueue.main.asyncAfter(deadline: .now() + 45) { [weak self] in
            if let self, self.preparing?.id == id, self.current == nil { self.preparing = nil }
        }
    }
    /// A Steam game's saves may not be the latest (SteamOwnedLibrary.cloudHold):
    /// the alert Play shows before starting it.
    struct CloudNotice: Equatable {
        enum Kind { case syncing, unchecked, conflict }
        var appID: Int
        var kind: Kind
        var title: String
        var message: String
    }
    @Published var cloudNotice: CloudNotice? { didSet { if cloudNotice != nil { preparing = nil } } }
    /// Starts the game the notice is about again.
    var cloudRetry: (() -> Void)?
    /// The game (App ID) allowed to start once without the check ("Launch anyway").
    var cloudBypass: Int?
    /// The entry whose details page the library should open (the notice's "Choose").
    @Published var showDetail: UUID?

    /// `remember: false` runs a session that is not a library entry (a Madeira
    /// Dock start): it is neither added to the library nor stamped as played.
    /// `dock`: the game a Madeira Dock start launches (DockStartScreen).
    func begin(_ entry: LibraryEntry, remember: Bool = true, dock: DockGame? = nil) {
        wine_exit_status_reset()
        JITPoolMeter.reset(); smallPoolNoted = false
        quitRequested = false
 quitRequestedAt = nil; forceCloseOffered = false; dockGameEnded = false; dockGameEndedAt = nil
        LibraryController.shared.configure(enabled: enabled, ownsInput: false)
        Self.sessionsThisRun += 1
        launchPresent = madeira_frame_count(); launchStarted = Date(); launchSlow = false; launchLogs = entry.liveLogs
        launchSurface = winios_surface_present_count()
        MetalBackedView.presentCountAtLaunch = launchPresent; laidOutAfterFirstPresent = false
        preparing = nil; launching = true; overlayFields = entry.overlayFields ?? ["FPS", "Frame time", "RAM", "Battery"]
        displayMode = entry.displayMode
        MainActor.assumeIsolated { InteractionFrameRate.shared.end() }   // a game owns the panel's rate (ProMotionIntent)
        if LibraryGridArm.enabled { NotificationCenter.default.post(name: LibraryGridArm.releaseMemory, object: nil) }
        activeEntry = entry; current = entry.id; menu = false; performance = entry.performance; liveLogs = entry.liveLogs
        LogStore.shared.setDisplayActive(entry.liveLogs)
        fpsMode = entry.fpsMode; sessionMessage = "Starting…"
        opacity = min(max(entry.controlOpacity ?? 0.7, 0.15), 1)
        let controls = TouchControlsModel.shared
        savedControls = controls.controls; savedVisible = controls.visible; savedSize = controls.sizeScale
        savedLayout = controls.layoutID
        let zones = GestureZonesModel.shared
        savedZones = zones.zones
        if let profile = entry.controls {
            controls.controls = profile
            // A game saved before zones existed takes its layout's zones, if any.
            zones.selected = nil
            zones.zones = entry.zones
                ?? ControlPresetsModel.shared.store.preset(entry.controlLayout ?? "").map(ControlPresetStore.zones(of:))
                ?? []
            // The game's controls come with the layout they were loaded from (if that
            // layout still exists), so a later edit is not written to another game's.
            if ControlPresetsModel.enabled {
                controls.layoutID = ControlPresetsModel.shared.store.resolvedID(entry.controlLayout)
            }
        }
        controls.visible = entry.touchControls
        controls.sizeScale = min(max(entry.controlSize ?? 1, 0.5), 2)
        controllerBinds = GamepadInput.keyboardMouseAvailable ? (entry.controllerBinds ?? [:]) : [:]
        padMouseVertical = GamepadInput.keyboardMouseAvailable ? (entry.padMouseVertical ?? 1) : 1
        controllerMode = GamepadInput.keyboardMouseAvailable ? entry.controllerMode : nil
        applyControllerMode()
        padAssist = entry.padAssist
        GamepadInput.shared.setPadAssist(padAssist)
        MetalHostView.shared.isHidden = false
        ProMotionIntent.apply(mode: entry.effectiveFPSMode)
        ThermalPacing.shared.begin()
        if remember { var played = entry; played.lastPlayed = Date(); save(played) }
        if remember { SessionDoctor.shared.begin(entry) }
        DispatchQueue.main.async { InstantReplay.shared.gameStarted(); LaptopMode.shared.install(); LaptopMode.shared.evaluate() }
        launchDismissLogged = false
        DockStartScreen.shared.begin(dock, at: launchStarted)
        sawProcess = false
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.poll() }
    }
    private func poll() {
        let dockStart = DockStartScreen.shared
        if dockStart.active {
            // A Dock start: the desktop's own frames (explorer, the host's console window)
            // do not end this starting screen; the game's window does (DockStartScreen).
            dockStart.poll(self, rendered: madeira_frame_count() >= launchPresent + 3)
        }
        if dockStart.holding {
            if launching && !launchSlow && Date().timeIntervalSince(launchStarted) > 30 { launchSlow = true }
        } else if launching {
            if madeira_frame_count() >= launchPresent + 3 {
                showGameView(reason: "present")
            } else if winios_surface_present_count() > launchSurface {
                showGameView(reason: "surface")
            } else if Date().timeIntervalSince(launchStarted) > 30 { launchSlow = true }
        }
        // iPadOS gave the JIT pool less room than asked at launch: say so once the game is up.
        if !smallPoolNoted, !launching, current != nil, JITPoolMeter.current.shrunk {
            smallPoolNoted = true
            let words = "JIT memory is small this time (\(JITPoolMeter.current.sizeMB.map { "\($0) MB" } ?? "smaller than usual")). " +
                "Big games may stop loading; closing and reopening EmuPC can give more."
            sessionMessage = words
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
                if self?.sessionMessage == words { self?.sessionMessage = "" }
            }
        }
        if wine_process_is_running() != 0 {
            sawProcess = true
            if sessionMessage == "Starting…" { sessionMessage = "" }
        } else if sawProcess && wineserver_is_running() == 0 { finish() }
        if current != nil, !forceCloseOffered, let asked = quitRequestedAt,
           Date().timeIntervalSince(asked) > Self.forceCloseAfter {
            forceCloseOffered = true
            sessionMessage = L("The game did not close. Open the menu to force-close EmuPC.")
            fputs("[frontend] still running \(Int(Self.forceCloseAfter)) s after the close request; force close offered\n", stderr)
        }
        if current != nil, dockGameEndedAt == nil, !launching, DockStartScreen.shared.active,
           MainActor.assumeIsolated({ MadeiraDock.pollReport().result }) == 0 {
            dockGameEndedAt = Date()
            sessionMessage = L("The game has closed. Returning to the library…")
            winios_close_desktop()
            fputs("[frontend] the Dock game ended and Steam shut down; closing the desktop\n", stderr)
        }
        if current != nil, !dockGameEnded, let ended = dockGameEndedAt, Date().timeIntervalSince(ended) > Self.forceCloseAfter {
            dockGameEnded = true; forceCloseOffered = true; menu = true
            sessionMessage = L("The game has closed.")
            fputs("[frontend] the desktop is still up \(Int(Self.forceCloseAfter)) s after the Dock game ended; Close Madeira offered\n", stderr)
        }
        // The first frame gives Aspect and Fill height the drawable's shape.
        if current != nil, !laidOutAfterFirstPresent, madeira_frame_count() != MetalBackedView.presentCountAtLaunch {
            laidOutAfterFirstPresent = true
            MetalBackedView.refreshDisplayMode(reason: "first-present")
        }
    }
    /// `reason`: what stopped the launch, when the caller knows (the JIT pool's failure).
    /// `offerJIT`: the launch failed because no debugger is attached, so the alert
    /// offers Enable JIT instead of only reporting.
    func launchFailed(_ reason: String? = nil, offerJIT: Bool = false) {
        guard current != nil && !sawProcess else { return }
        finish()
        if offerJIT, let reason { jitNotice = reason }
        else { error = reason ?? L("The session could not start. Check the diagnostic log and JIT status.") }
    }
    /// Both flags change in one transaction without animation: the animated
    /// removal of a scrolling view with live content could leave the starting
    /// screen up (and unresponsive) while the game was already presenting.
    func showGameView(reason: String = "button") {
        if launching && !launchDismissLogged {
            launchDismissLogged = true
            fputs("[launch-view] dismissed reason=\(reason) logs=\(launchLogs ? 1 : 0)\n", stderr)
        }
        LogStore.shared.setDisplayActive(liveLogs)
        var transaction = Transaction(); transaction.disablesAnimations = true
        withTransaction(transaction) { launchLogs = false; launching = false }
    }
    func toggleLaunchLogs() {
        launchLogs.toggle()
        LogStore.shared.setDisplayActive(launching ? launchLogs : liveLogs)
        fputs("[startup-log] visible=\(launchLogs ? 1 : 0)\n", stderr)
    }

    /// Hand the session's mode to the pad sampler. In keyboard-and-mouse mode the
    /// bindings follow the touch layout on screen, so they are rebuilt when the
    /// controls change (TouchControlsModel.controls, observed below).
    func applyControllerMode() {
        guard GamepadInput.keyboardMouseAvailable else { return }
        if current != nil, controllerMode == "keys" {
            GamepadInput.shared.setKeyboardMouse(PadBindings.build(controls: TouchControlsModel.shared.controls, binds: controllerBinds, mouseVertical: padMouseVertical))
            if controlsSink == nil {
                controlsSink = TouchControlsModel.shared.$controls.sink { [weak self] controls in
                    guard let self, self.controllerMode == "keys", self.current != nil else { return }
                    GamepadInput.shared.setKeyboardMouse(PadBindings.build(controls: controls, binds: self.controllerBinds, mouseVertical: self.padMouseVertical))
                }
            }
        } else {
            controlsSink = nil
            GamepadInput.shared.setKeyboardMouse(nil)
        }
    }
    private var controlsSink: AnyCancellable?

    func setFPS(_ mode: Int) {
        fpsMode = mode
        ThermalPacing.shared.userChose()
        let applied = ProMotionIntent.supportedMode(mode)
        madeira_set_vsync_locked(applied)
        ProMotionIntent.apply(mode: applied)
        saveCurrentProfile()
    }
    func showMenu() {
        LibraryKeyboard.hide()
        LibraryController.shared.configure(enabled: enabled, ownsInput: true)
        menu = true
    }
    func requestQuit() {
        LibraryKeyboard.hide()
        quitRequested = true
        if quitRequestedAt == nil { quitRequestedAt = Date() }
        // Ask the application to close (Alt+F4) through the normal input queue,
        // so it can save; the surface stays up until the native session ends.
        winios_post_key(0x12, 1); winios_post_key(0x73, 1)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            winios_post_key(0x73, 0); winios_post_key(0x12, 0)
        }
        sessionMessage = L("Close requested. Confirm any in-game exit dialog.")
        menu = false
        fputs("[frontend] graceful close requested\n", stderr)
    }
    /// Console-style stop: ask the game to close (as Quit game does), and if the
    /// session is still running after `grace` seconds, close Madeira, since a
    /// session cannot be torn down inside the app. Madeira allows one session per
    /// run, so reopening it is needed for the next game either way.
    func stopGame(grace: Double = 6) {
        confirmStop = false
        requestQuit()
        sessionMessage = "Stopping the game…"
        LogStore.shared.log("[frontend] stop requested; force close in \(Int(grace))s if still running")
        DispatchQueue.main.asyncAfter(deadline: .now() + grace) { [weak self] in
            guard let self, self.current != nil else { return }
            LogStore.shared.log("[frontend] session still running after the grace period: closing EmuPC")
            SessionDoctor.shared.end()
            DispatchQueue.main.async { InstantReplay.shared.gameEnded() }
            AppRelaunch.closeAndOffer("game would not stop")
        }
    }
    func saveCurrentProfile() {
        let controls = TouchControlsModel.shared
        if let id = current, var entry = entries.first(where: { $0.id == id }) {
            entry.controls = controls.controls
            entry.zones = GestureZonesModel.shared.zones
            if ControlPresetsModel.enabled { entry.controlLayout = controls.layoutID }
            entry.touchControls = controls.visible
            entry.fpsMode = fpsMode; entry.performance = performance
            entry.overlayFields = overlayFields
            entry.controlOpacity = opacity; entry.controlSize = controls.sizeScale
            if GamepadInput.keyboardMouseAvailable { entry.controllerMode = controllerMode }
            if GamepadInput.keyboardMouseAvailable { entry.controllerBinds = controllerBinds.isEmpty ? nil : controllerBinds }
            if GamepadInput.keyboardMouseAvailable { entry.padMouseVertical = padMouseVertical == 1 ? nil : padMouseVertical }
            entry.padAssist = padAssist
            // The in-game Aspect & scaling choice sticks to the game. MADEIRA_SESSION_TOOLS=0
            // hides that picker and leaves the stored choice alone.
            if MadeiraConfig.flag("MADEIRA_SESSION_TOOLS") { entry.display = displayMode.rawValue }
            save(entry)
        }
    }
    private func finish() {
        if sawProcess, let next = steamRunRequest() { restartNotice = next }
        else if sawProcess, let report = exitReport() { error = report }
        SessionDoctor.shared.end()
        DispatchQueue.main.async { InstantReplay.shared.gameEnded(); LaptopMode.shared.evaluate() }
        timer?.invalidate(); timer = nil
        saveCurrentProfile()
        controllerMode = nil
        controllerBinds = [:]
        padMouseVertical = 1
        padAssist = nil
        GamepadInput.shared.setPadAssist(nil)
        let controls = TouchControlsModel.shared
        controls.editing = false; controls.selected = nil
        controls.controls = savedControls; controls.visible = savedVisible; controls.sizeScale = savedSize
        GestureZonesModel.shared.selected = nil; GestureZonesModel.shared.zones = savedZones
        if ControlPresetsModel.enabled { controls.layoutID = savedLayout }
        current = nil; activeEntry = nil; menu = false; sessionMessage = ""
        quitRequestedAt = nil; forceCloseOffered = false; dockGameEnded = false; dockGameEndedAt = nil
        displayMode = .fit
        LogStore.shared.setDisplayActive(true)
        launching = false; launchLogs = false; LibraryKeyboard.hide()
        DockStartScreen.shared.finish()
        LibraryController.shared.configure(enabled: enabled, ownsInput: enabled)
        MetalHostView.shared.isHidden = true
        ProMotionIntent.shared.setActive(false)
        ThermalPacing.shared.end()
        fputs("[frontend] returned to library\n", stderr)
        LogSummary.writeLater(from: LogStore.shared.logURL, source: "madeira-log.txt (this session)")
    }
}

enum LibraryError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(text) = self { return text }; return nil }
}

// Serialized off the main actor. Cancellation follows the card's SwiftUI task,
// so entering a session stops directory work instead of competing with it.
private actor LibraryMetadataScanner {
    static let shared = LibraryMetadataScanner()
    // Dynamic imports do not appear in the PE import table. Look only for
    // terminated DLL names in bounded reads; these indicate supported APIs,
    // not which backend an application selects at runtime.
    private func dynamicAPIs(_ file: URL, budget: inout Int) -> Set<String> {
        guard budget > 0, let handle = try? FileHandle(forReadingFrom: file) else { return [] }
        defer { try? handle.close() }
        guard let signature = try? handle.read(upToCount: 2), signature == Data([0x4d, 0x5a]) else { return [] }
        let length = (try? handle.seekToEnd()) ?? 0
        let window = min(budget, 4 * 1024 * 1024)
        var result = Set<String>()
        let names = ["ddraw.dll", "d3d8.dll", "d3d9.dll", "d3d10.dll", "d3d10_1.dll", "d3d11.dll", "d3d12.dll", "opengl32.dll", "vulkan-1.dll"]
        for offset in [UInt64(0), length > UInt64(window) ? length - UInt64(window) : 0] {
            guard budget > 0, !Task.isCancelled else { break }
            try? handle.seek(toOffset: offset)
            guard let bytes = try? handle.read(upToCount: min(window, budget)) else { break }
            budget -= bytes.count
            let folded = Data(bytes.map { $0 >= 65 && $0 <= 90 ? $0 + 32 : $0 })
            for name in names {
                let ascii = Data((name + "\0").utf8)
                let wide = Data((name + "\0").utf16.flatMap { [UInt8($0 & 255), UInt8($0 >> 8)] })
                if folded.range(of: ascii) != nil || folded.range(of: wide) != nil {
                    result.formUnion(LibraryModel.apiNames([name]))
                }
            }
            if length <= UInt64(window) { break }
        }
        return result
    }
    /// `countBytes: false` skips the size walk (a Steam game's size is its install record's).
    func scan(_ executable: URL, drive: URL, countBytes: Bool = true) -> (bytes: Int64?, api: String?) {
        // drive_c, or the external drive's folder linked in as C:\External.
        func inside(_ url: URL) -> Bool {
            url.path.hasPrefix(drive.path + "/")
                || (ExternalDrive.rootPath.map { url.resolvingSymlinksInPath().path.hasPrefix($0 + "/") } ?? false)
        }
        let folder = executable.deletingLastPathComponent()
        guard inside(folder), !Task.isCancelled else { return (nil, nil) }
        let manager = FileManager.default
        // Executables commonly live below the installation root. Only ascend
        // conventional binary directories, never an arbitrary library parent.
        var installation = folder
        let binaryFolders: Set<String> = ["bin", "binaries", "win32", "win64", "x86", "x64", "release"]
        for _ in 0..<4 {
            guard binaryFolders.contains(installation.lastPathComponent.lowercased()) else { break }
            let parent = installation.deletingLastPathComponent()
            guard inside(parent),
                  !["program files", "program files (x86)", "games", "common", "steamapps"].contains(parent.lastPathComponent.lowercased()) else { break }
            installation = parent
        }
        var complete = true
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let walker = countBytes ? manager.enumerator(at: installation, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, _ in complete = false; return true }) : nil
        var bytes: Int64 = 0
        var files = 0
        while let file = walker?.nextObject() as? URL {
            if Task.isCancelled { return (nil, nil) }
            files += 1
            if files > 200_000 { complete = false; break }
            guard let values = try? file.resourceValues(forKeys: keys) else { complete = false; continue }
            if values.isSymbolicLink == true { walker?.skipDescendants(); continue }
            if values.isRegularFile == true { bytes += Int64(values.fileSize ?? 0) }
        }
        // Engines often import graphics through a local DLL. Follow only their
        // actual import graph, case-insensitively, never every DLL in drive_c.
        let siblings = (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var local: [String: URL] = [:]
        for file in siblings where file.pathExtension.lowercased() == "dll" {
            if inside(file.resolvingSymlinksInPath()) { local[file.lastPathComponent.lowercased()] = file }
        }
        var budget = 32 * 1024 * 1024
        var pending = [executable], visited = Set<String>(), apis = Set<String>()
        // A launcher may start a sibling executable rather than import its engine.
        // Restrict fallback to the same installation directory and a small count.
        if LibraryModel.graphicsImports(executable) == nil {
            pending.insert(contentsOf: siblings.filter {
                $0.pathExtension.lowercased() == "exe" && $0 != executable &&
                inside($0.resolvingSymlinksInPath())
            }.sorted { $0.path < $1.path }.prefix(8), at: 0)
        }
        while let file = pending.popLast(), visited.count < 64, !Task.isCancelled {
            if !visited.insert(file.path).inserted { continue }
            let imports = LibraryModel.importNames(file)
            apis.formUnion(LibraryModel.apiNames(imports))
            apis.formUnion(dynamicAPIs(file, budget: &budget))
            for name in imports { if let dependency = local[name], !visited.contains(dependency.path) { pending.append(dependency) } }
        }
        return (complete && walker != nil ? bytes : nil, apis.isEmpty ? nil : apis.sorted().joined(separator: "/"))
    }
}

enum LibraryRendererBadge {
    static let apis = ["D3D12", "D3D11", "D3D10", "D3D9", "D3D8", "Vulkan", "OpenGL", "DirectDraw"]

    /// The badge names an API only when the game's files name exactly one. The
    /// scan finds every renderer a game ships, not the one it runs: an engine
    /// with D3D9 and D3D10 renderers would otherwise be labelled D3D10.
    static func compact(_ detected: String?) -> String? {
        guard let detected else { return nil }
        // "D3D10/D3D9" from the metadata scan, "D3D10 / D3D9" from inspect.
        let values = Set(detected.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) })
        let known = apis.filter(values.contains)
        if known.count == 1 { return known[0] }
        return known.isEmpty && !detected.contains("/") ? detected : nil   // e.g. "Wine desktop"
    }

    /// What a card's pill reads for a detected API: Direct3D as "DX" and DirectDraw as "DDraw", so the
    /// pills stay short on small cards. Display only: the stored value and `compact` keep the scan's names.
    static func display(_ api: String) -> String { displayNames[api] ?? api }
    private static let displayNames = [
        "D3D12": "DX12", "D3D11": "DX11", "D3D10": "DX10", "D3D9": "DX9", "D3D8": "DX8", "DirectDraw": "DDraw",
    ]
}

/// "Madeira" as a large title at the leading edge of the navigation bar, on the
/// row of the toolbar buttons (the system large title would sit on a row of its
/// own below them), in the large title font, with no Liquid Glass capsule
/// behind it on iOS 26. LibraryHeaderAlignment lines its first letter up with
/// the search field below.
struct LibraryLargeTitle: ToolbarContent {
    var body: some ToolbarContent {
        if #available(iOS 26.0, *) {
            ToolbarItem(placement: .topBarLeading) { LibraryTitleText() }.sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .topBarLeading) { LibraryTitleText() }
        }
    }
}

/// The title, then a bolt for JIT: a thin outline in the title's colour until
/// the debugger is attached, then filled in the accent colour (LibraryJITState;
/// the SF Symbols replace effect animates the change).
/// The bolt is as tall as the title's capitals and centred on them: an SF
/// Symbol at the title's own size is nearly twice the height of its M.
struct LibraryTitleText: View {
    @ObservedObject private var alignment = LibraryHeaderAlignment.shared
    @ObservedObject private var jitState = LibraryJITState.shared
    var body: some View {
        let jit = jitState.enabled
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(LibraryHeaderAlignment.title).accessibilityAddTraits(.isHeader)
            Image(systemName: jit ? "bolt.fill" : "bolt")
                .font(.system(size: LibraryHeaderAlignment.titleFont().pointSize * 0.53, weight: .thin))
                .foregroundStyle(jit ? Color.accentColor : Color.primary)
                .contentTransition(.symbolEffect(.replace))
                .alignmentGuide(.firstTextBaseline) { d in d.height / 2 + LibraryHeaderAlignment.titleFont().capHeight / 2 }
                .accessibilityLabel(jit ? L("JIT enabled") : L("JIT not enabled"))
        }
        .font(.largeTitle.bold())
        .fixedSize()
        .offset(x: alignment.shift)
        .background(LibraryTitleAnchor())   // after the offset: marks where the text is laid out
    }
}

/// Whether JIT is available (the debugger is attached), checked every 2 s like
/// LibraryStatus. Shared by the title's bolt and the Enable JIT buttons, which
/// are disabled once it is.
final class LibraryJITState: ObservableObject {
    static let shared = LibraryJITState()
    @Published private(set) var enabled = StikJITHelper.ready
    private var timer: Timer?
    private init() {
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer, forMode: .common)   // keeps ticking while a list scrolls
        self.timer = timer
    }
    func refresh() {
        let now = StikJITHelper.ready
        guard now != enabled else { return }
        withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .default) { enabled = now }
    }
}

/// Lines the large title's first letter up with the search field below it. The
/// navigation bar's leading inset differs between iOS versions (the title sat
/// 4 pt inside the field on iOS 26.2 and level with its edge on iOS 27, before
/// the glyph's own side bearing), so the offset is measured: the field's leading
/// edge and the title's frame, both in window coordinates, less the side
/// bearing of the title's first glyph. Checked in the iOS 26.2 and iOS 27
/// simulators: the M starts on the field's edge to the pixel on both.
final class LibraryHeaderAlignment: ObservableObject {
    static let shared = LibraryHeaderAlignment()
    static let title = "EmuPC"
    @Published private(set) var shift: CGFloat = 0
    weak var field: UIView?
    weak var anchor: UIView?
    private var pending = false

    /// Called from layout passes; measures once they have finished, when the
    /// search field and the title are both at their final positions.
    func update() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { self.pending = false; self.measure(retries: 0) }
    }
    private func measure(retries: Int) {
        guard let field, let anchor, let window = field.window, anchor.window === window else { return }
        guard field.bounds.width > 0, anchor.bounds.width > 0 else {   // not laid out yet
            if retries < 20 { DispatchQueue.main.async { self.measure(retries: retries + 1) } }
            return
        }
        let fieldX = field.convert(field.bounds, to: nil).minX
        let titleX = anchor.convert(anchor.bounds, to: nil).minX
        let scale = window.screen.scale
        let target = ((fieldX - titleX - Self.inkInset()) * scale).rounded() / scale
        if abs(target - shift) > 0.01 { shift = target }
    }

    /// The title's font: the large title style, bold, at the current text size.
    static func titleFont() -> UIFont {
        let base = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .largeTitle)
        return UIFont(descriptor: base.withSymbolicTraits(.traitBold) ?? base, size: 0)
    }

    /// How far the first glyph's ink starts right of the text's origin, in the
    /// title's font.
    static func inkInset() -> CGFloat {
        let font = titleFont() as CTFont
        guard var unit = title.utf16.first else { return 0 }
        var glyph: CGGlyph = 0
        guard CTFontGetGlyphsForCharacters(font, &unit, &glyph, 1) else { return 0 }
        var rect = CGRect.zero
        CTFontGetBoundingRectsForGlyphs(font, .horizontal, &glyph, &rect, 1)
        return rect.minX
    }
}

/// Marks where the title's text is laid out (before its alignment offset).
struct LibraryTitleAnchor: UIViewRepresentable {
    func makeUIView(context: Context) -> Anchor { Anchor() }
    func updateUIView(_ view: Anchor, context: Context) {}
    final class Anchor: UIView {
        override init(frame: CGRect) { super.init(frame: frame); isUserInteractionEnabled = false }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func didMoveToWindow() { super.didMoveToWindow(); report() }
        override func layoutSubviews() { super.layoutSubviews(); report() }
        private func report() {
            guard window != nil else { return }
            LibraryHeaderAlignment.shared.anchor = self
            LibraryHeaderAlignment.shared.update()
        }
    }
}

/// A search controller whose bar reports its layout to LibraryHeaderAlignment.
final class ReportingSearchController: UISearchController {
    private lazy var reportingBar = ReportingSearchBar()
    override var searchBar: UISearchBar { reportingBar }
}
final class ReportingSearchBar: UISearchBar {
    override func layoutSubviews() {
        super.layoutSubviews()
        LibraryHeaderAlignment.shared.field = searchTextField
        LibraryHeaderAlignment.shared.update()
    }
}

/// The library's search field: the system search bar (Liquid Glass on iOS 26),
/// stacked under the navigation bar at full width, with the Madeira title and
/// the toolbar buttons on the row above it. A UISearchController on the
/// NavigationStack's own navigation item: `.searchable` shows nothing here (the
/// TabView sits inside the NavigationStack). Removed again when the library
/// goes away, so the developer screen has no search bar. Checked in the iOS
/// simulator: the title and the toolbar buttons share a centre line, and the
/// field spans the screen on both tabs.
struct LibraryNavSearch: UIViewControllerRepresentable {
    @Binding var text: String
    let placeholder: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> Host {
        let host = Host()
        host.coordinator = context.coordinator
        return host
    }
    func updateUIViewController(_ host: Host, context: Context) {
        context.coordinator.parent = self
        host.apply()
        // SwiftUI rebuilds the navigation item when the toolbar changes (the
        // library's buttons leave with the Settings tab) and can drop the search
        // controller on the way; put it back once that update has landed.
        DispatchQueue.main.async { host.apply() }
    }
    static func dismantleUIViewController(_ host: Host, coordinator: Coordinator) { host.remove() }

    final class Coordinator: NSObject, UISearchResultsUpdating, UISearchBarDelegate, UIGestureRecognizerDelegate {
        var parent: LibraryNavSearch
        let controller = ReportingSearchController(searchResultsController: nil)
        private var outsideTap: UITapGestureRecognizer?
        var bar: UISearchBar { controller.searchBar }

        init(_ parent: LibraryNavSearch) {
            self.parent = parent
            super.init()
            controller.obscuresBackgroundDuringPresentation = false
            controller.hidesNavigationBarDuringPresentation = false
            controller.searchResultsUpdater = self
            bar.delegate = self
            bar.autocapitalizationType = .none
            bar.autocorrectionType = .no
            bar.returnKeyType = .search
        }
        func updateSearchResults(for searchController: UISearchController) {
            let t = searchController.searchBar.text ?? ""
            if t != parent.text { parent.text = t }
        }
        func searchBarSearchButtonClicked(_ searchBar: UISearchBar) { searchBar.resignFirstResponder() }

        // While the field is being edited, any tap outside it closes the keyboard.
        // The tap still reaches whatever was tapped (cancelsTouchesInView = false).
        func searchBarTextDidBeginEditing(_ searchBar: UISearchBar) {
            guard outsideTap == nil, let window = searchBar.window else { return }
            let tap = UITapGestureRecognizer(target: self, action: #selector(tappedOutside))
            tap.cancelsTouchesInView = false
            tap.delegate = self
            window.addGestureRecognizer(tap)
            outsideTap = tap
        }
        func searchBarTextDidEndEditing(_ searchBar: UISearchBar) {
            if let tap = outsideTap { tap.view?.removeGestureRecognizer(tap) }
            outsideTap = nil
        }
        @objc private func tappedOutside() { bar.resignFirstResponder() }

        /// A tab switch squeezes the field a little and lets it spring back, like
        /// a Liquid Glass control answering a touch (there is no public call that
        /// plays the glass's own touch response). The system spring, on the bar's
        /// layer only, so the navigation bar's layout never sees a transform.
        /// Checked in the iOS 27 simulator (at 4%; now 1.5%): in, a slight overshoot,
        /// settled in about half a second, running alongside the toolbar's glass morph.
        func squeeze() {
            guard !UIAccessibility.isReduceMotionEnabled else { return }
            let layer = bar.layer
            let now = layer.convertTime(CACurrentMediaTime(), from: nil)
            let squeezed = 0.985, inTime = 0.12
            let back = CASpringAnimation(perceptualDuration: 0.5, bounce: 0.5)
            back.keyPath = "transform.scale"
            back.fromValue = squeezed
            back.toValue = 1
            back.beginTime = now + inTime
            back.duration = back.settlingDuration
            back.fillMode = .backwards   // holds the squeezed size until it starts
            let inward = CABasicAnimation(keyPath: "transform.scale")
            inward.fromValue = 1
            inward.toValue = squeezed
            inward.beginTime = now
            inward.duration = inTime
            inward.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(back, forKey: "madeira.search.squeeze.back")
            layer.add(inward, forKey: "madeira.search.squeeze.in")   // added last: shown over the held spring
        }
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            !(touch.view?.isDescendant(of: bar) ?? false)
        }
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }

    final class Host: UIViewController {
        weak var coordinator: Coordinator?
        private weak var owner: UIViewController?
        override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); apply() }

        func apply() {
            guard let c = coordinator else { return }
            if c.bar.text != c.parent.text { c.bar.text = c.parent.text }
            if c.bar.placeholder != c.parent.placeholder {
                if c.bar.placeholder != nil {   // a tab switch: crossfade instead of jumping
                    let fade = CATransition(); fade.type = .fade; fade.duration = 0.25
                    c.bar.searchTextField.layer.add(fade, forKey: "madeira.search.fade")
                    c.squeeze()
                }
                c.bar.placeholder = c.parent.placeholder
            }
            // The NavigationStack's own view controller owns the navigation item.
            var vc: UIViewController? = self
            while let v = vc, !(v.parent is UINavigationController) { vc = v.parent }
            guard let target = vc else { return }
            owner = target
            let item = target.navigationItem
            if item.searchController !== c.controller { item.searchController = c.controller }
            if item.preferredSearchBarPlacement != .stacked { item.preferredSearchBarPlacement = .stacked }
            if item.hidesSearchBarWhenScrolling { item.hidesSearchBarWhenScrolling = false }
            // iOS 26 otherwise moves it to the bottom of an iPhone screen, beside the tab bar.
            if #available(iOS 26.0, *), item.searchBarPlacementAllowsToolbarIntegration {
                item.searchBarPlacementAllowsToolbarIntegration = false
            }
        }
        func remove() {
            coordinator?.bar.resignFirstResponder()
            if let owner, owner.navigationItem.searchController === coordinator?.controller { owner.navigationItem.searchController = nil }
        }
    }
}

struct SteamMatch: Decodable, Identifiable {
    let id: Int
    let name: String
    let tiny_image: String?
}

/// The public Steam store: title search and store artwork for an app ID. No
/// account, credentials, or private library access.
enum SteamCatalog {
    static func search(_ text: String) async throws -> [SteamMatch] {
        var url = URLComponents(string: "https://store.steampowered.com/api/storesearch/")!
        url.queryItems = [URLQueryItem(name: "term", value: text), URLQueryItem(name: "l", value: "english"), URLQueryItem(name: "cc", value: "US")]
        var request = URLRequest(url: url.url!); request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, data.count < 2_000_000 else {
            throw LibraryError.message("Steam search is unavailable. You can still edit the title and artwork manually.")
        }
        struct Results: Decodable { var items: [SteamMatch] }
        return Array(try JSONDecoder().decode(Results.self, from: data).items.prefix(30))
    }
    /// The named capsule/hero of an owned game first (SteamArtworkNames: newer apps have no legacy path), else the legacy path.
    static func cover(_ id: Int) -> URL? {
        SteamArtworkNames.url(id, hero: false) ?? URL(string: "https://cdn.cloudflare.steamstatic.com/steam/apps/\(id)/library_600x900.jpg")
    }
    static func hero(_ id: Int) -> URL? {
        SteamArtworkNames.url(id, hero: true) ?? URL(string: "https://cdn.cloudflare.steamstatic.com/steam/apps/\(id)/library_hero.jpg")
    }
}

/// Decoded covers, so a redraw (every move on the controller home) never reads and
/// decodes the file again on the main thread; and small copies of them, which drawn
/// full screen look blurred without a live blur.
@MainActor enum ArtworkImages {
    private static let full: NSCache<NSString, UIImage> = { let c = NSCache<NSString, UIImage>(); c.totalCostLimit = 96 * 1024 * 1024; return c }()
    private static let small = NSCache<NSString, UIImage>()

    static func cover(_ name: String) -> UIImage? {
        let leaf = URL(fileURLWithPath: name).lastPathComponent
        if let hit = full.object(forKey: leaf as NSString) { return hit }
        guard let image = UIImage(contentsOfFile: LibraryModel.documents.appendingPathComponent("madeira-art/" + leaf).path) else { return nil }
        let ready = image.preparingForDisplay() ?? image
        full.setObject(ready, forKey: leaf as NSString, cost: Int(ready.size.width * ready.size.height * ready.scale * ready.scale * 4))
        return ready
    }

    /// 40 px wide: stretched over the screen it is the soft backdrop.
    static func soft(_ name: String) -> UIImage? {
        let leaf = URL(fileURLWithPath: name).lastPathComponent
        if let hit = small.object(forKey: leaf as NSString) { return hit }
        guard let image = cover(name), image.size.width > 0 else { return nil }
        let size = CGSize(width: 40, height: max(1, 40 * image.size.height / image.size.width))
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let tiny = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        small.setObject(tiny, forKey: leaf as NSString)
        return tiny
    }

    static func forget(_ name: String) {
        let leaf = URL(fileURLWithPath: name).lastPathComponent as NSString
        full.removeObject(forKey: leaf); small.removeObject(forKey: leaf)
    }
}

struct LibraryArtwork: View {
    let entry: LibraryEntry
    var backdrop = false
    /// The blurred backdrop: a small copy of a cover file stretched (no live blur), or a
    /// blurred store image when there is no file.
    var soft = false
    /// No grey fill or controller glyph behind the art (Replay's banner mosaic).
    var bare = false
    /// A cover file that decodes, or a Steam id to fetch one: what `bare` tiles need to show anything.
    static func hasArt(_ entry: LibraryEntry) -> Bool {
        if let name = entry.coverFile, ArtworkImages.cover(name) != nil { return true }
        return (entry.steamID ?? entry.steamAppID) != nil
    }
    var body: some View {
        GeometryReader { geometry in
        ZStack {
            if !bare {
                Color(uiColor: .secondarySystemFill)
                Image(systemName: entry.desktop == true ? "desktopcomputer" : "gamecontroller.fill").font(.largeTitle).foregroundStyle(.secondary)
            }
            if let name = entry.coverFile, let image = soft ? ArtworkImages.soft(name) : ArtworkImages.cover(name) {
                Image(uiImage: image).resizable().interpolation(soft ? .medium : .high).scaledToFill()
                    .frame(width: geometry.size.width, height: geometry.size.height, alignment: .center).clipped()
            } else if let id = entry.steamID ?? entry.steamAppID {   // a store match, else the Steam game itself
                AsyncImage(url: backdrop ? SteamCatalog.hero(id) : SteamCatalog.cover(id)) { image in
                    image.resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height, alignment: .center).clipped()
                        .blur(radius: soft ? 26 : 0)
                } placeholder: { Color.clear }
            }
        }
        .frame(width: geometry.size.width, height: geometry.size.height)
        .clipped().accessibilityHidden(true)
        }
    }
}

/// Which glow is drawn. `original` is the original grid's gradient glow; `new` is the zoomable grid's Metal glow (LibraryGlowView);
/// `off` is MADEIRA_LIBRARY_AMBIENT=0.
enum AmbientGlowMode: String, CaseIterable { case original, new, off }

/// The glow follows the "New library grid" setting: on, the Metal glow; off, the original one. MADEIRA_LIBRARY_AMBIENT=0
/// turns the light off in either case.
final class AmbientGlowSettings: ObservableObject {
    static let shared = AmbientGlowSettings()
    static let changed = Notification.Name("AmbientGlowSettings.changed")
    /// The library's ambient light: a glow behind every grid card that has reported its frame (only the cards the lazy grids have built). MADEIRA_LIBRARY_AMBIENT=0 turns it off.
    private static let ambient = MadeiraConfig.flag("MADEIRA_LIBRARY_AMBIENT")
    var mode: AmbientGlowMode {
        return !Self.ambient ? .off : LibraryGridArm.enabled ? .new : .original
    }
    private var observer: NSObjectProtocol?
    private init() {
        var last = LibraryGridArm.enabled
        // No queue (then a hop to main): a framework that changes defaults while
        // the main thread waits on it must not wait for the main thread here.
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: nil) { [weak self] _ in
            DispatchQueue.main.async {
                let now = LibraryGridArm.enabled
                guard now != last else { return }
                last = now
                self?.objectWillChange.send()
                NotificationCenter.default.post(name: Self.changed, object: nil)
            }
        }
    }
}

/// A pseudo-random sequence from a seed (SplitMix64), so each card's "movie" is its own
/// but stays the same for the whole run.
struct AmbientRandom {
    private var state: UInt64
    init(seed: Int) { state = UInt64(bitPattern: Int64(seed)) &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func unit() -> Double {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return Double(z >> 11) / Double(1 << 53)
    }
}

/// The light a TV's ambient LED strip throws on the wall as a film plays, for a still
/// piece of artwork, sampled around the ring of light (`samples` points, clockwise).
///
/// - Brightness: arcs of the ring flare up or fall into shadow independently, each at
///   its own place, width and strength, rising (sometimes at once, like a cut),
///   drifting and fading over two to six seconds; six at a time, a third of them
///   shadows, over a moderate base level, so the ring is never lit uniformly.
/// - Colour: the ring's colours travel. Two soft zones sweep around it, one showing
///   the artwork turned half round (its colours from the opposite side), one showing it
///   mirrored (left and right swapped), and at each scene cut they jump and change
///   strength; the whole light also drifts slightly in hue.
struct AmbientMovie {
    static let samples = 36
    struct Frame {
        var hue: Double
        var light: [Double]
        var turned: [Double]
        var mirrored: [Double]
    }
    private struct Scene { var length, level, hue, turned, turnedShift, mirrored, mirroredShift: Double }
    private struct Slot { var period, offset: Double }
    private let seed: Int
    private let scenes: [Scene]
    private let slots: [Slot]
    private let total: Double
    private let phase: Double
    private let turnSpeed: Double
    private let mirrorSpeed: Double

    init(seed: Int) {
        var r = AmbientRandom(seed: seed)
        var scenes: [Scene] = []
        for _ in 0..<12 {
            scenes.append(Scene(length: 3.2 + r.unit() * 5.0, level: 0.45 + r.unit() * 0.3, hue: (r.unit() - 0.5) * 24,
                                turned: 0.1 + r.unit() * 0.5, turnedShift: r.unit() * 2 * .pi,
                                mirrored: 0.1 + r.unit() * 0.45, mirroredShift: r.unit() * 2 * .pi))
        }
        self.scenes = scenes
        slots = (0..<6).map { _ in Slot(period: 2.0 + r.unit() * 4.5, offset: r.unit() * 10) }
        total = scenes.reduce(0) { $0 + $1.length }
        phase = r.unit() * total
        turnSpeed = (r.unit() < 0.5 ? -1 : 1) * (0.12 + r.unit() * 0.23)
        mirrorSpeed = (r.unit() < 0.5 ? -1 : 1) * (0.1 + r.unit() * 0.2)
        self.seed = seed
    }

    /// One flare or shadow on the ring, for one life of its slot.
    private func event(slot: Int, life: Int) -> (center: Double, width: Double, amount: Double, drift: Double, rise: Double) {
        var r = AmbientRandom(seed: seed &* 1_000_003 &+ slot &* 7_919 &+ life)
        let center = r.unit() * 2 * .pi
        let width = 0.25 + r.unit() * 1.5
        let amount = r.unit() < 0.35 ? -(0.2 + r.unit() * 0.3) : 0.3 + r.unit() * 0.5
        return (center, width, amount, (r.unit() - 0.5) * 1.4, 0.04 + r.unit() * 0.3)
    }

    func frame(at time: Double) -> Frame {
        let t = (time + phase).truncatingRemainder(dividingBy: total)
        var start = 0.0, i = 0
        while i < scenes.count - 1 && start + scenes[i].length <= t { start += scenes[i].length; i += 1 }
        let now = scenes[i], before = scenes[(i + scenes.count - 1) % scenes.count]
        let x = min(1, (t - start) / 0.4)            // a scene cut, eased over 0.4 s
        let k = x * x * (3 - 2 * x)
        func mix(_ a: Double, _ b: Double) -> Double { a + (b - a) * k }
        func mixAngle(_ a: Double, _ b: Double) -> Double { a + remainder(b - a, 2 * .pi) * k }
        let p = phase
        let level = mix(before.level, now.level) + 0.035 * sin(time * 1.7 + p) + 0.025 * sin(time * 3.9 + p * 1.9)
        let hue = mix(before.hue, now.hue) + 3 * sin(time * 0.35 + p)
        let turnedAt = mixAngle(before.turnedShift, now.turnedShift) + turnSpeed * time
        let mirroredAt = mixAngle(before.mirroredShift, now.mirroredShift) + mirrorSpeed * time
        let turnedStrength = mix(before.turned, now.turned), mirroredStrength = mix(before.mirrored, now.mirrored)

        var bumps: [(center: Double, width: Double, amount: Double)] = []
        for (n, slot) in slots.enumerated() {
            let lives = (time + slot.offset) / slot.period
            let f = lives - lives.rounded(.down)
            let e = event(slot: n, life: Int(lives.rounded(.down)))
            let env: Double
            if f < e.rise { let y = f / e.rise; env = y * y * (3 - 2 * y) }
            else { env = pow(1 - (f - e.rise) / (1 - e.rise), 1.6) }
            bumps.append((e.center + e.drift * f, e.width, e.amount * env))
        }

        let n = Self.samples
        var light = [Double](repeating: 0, count: n), turned = light, mirrored = light
        for s in 0..<n {
            let a = Double(s) / Double(n) * 2 * .pi
            var v = level
            for b in bumps {
                let d = remainder(a - b.center, 2 * .pi), sigma = b.width / 2
                v += b.amount * exp(-(d * d) / (2 * sigma * sigma))
            }
            light[s] = max(0.12, min(1, v))
            turned[s] = turnedStrength * pow(0.5 + 0.5 * cos(a - turnedAt), 2)
            mirrored[s] = mirroredStrength * pow(0.5 + 0.5 * cos(2 * (a - mirroredAt)), 2)
        }
        return Frame(hue: hue, light: light, turned: turned, mirrored: mirrored)
    }

    /// Values around the ring as an angular mask, closed at the seam.
    static func mask(_ values: [Double]) -> AngularGradient {
        var stops = values.enumerated().map { Gradient.Stop(color: .black.opacity($1), location: Double($0) / Double(values.count)) }
        stops.append(.init(color: .black.opacity(values[0]), location: 1))
        return AngularGradient(stops: stops, center: .center)
    }
}

/// The faint rays in a card's light: beams fanning out from the artwork's centre,
/// each its own width and brightness (seeded, so a card keeps its own). Subtle on
/// purpose: the gaps between them stay nearly as bright as the beams, and they are
/// softened, so the glow reads as light with a little texture, not as stripes.
struct AmbientRays: View {
    let seed: Int
    /// Degrees the beams are turned by; the glow sways them slowly.
    var turn: Double = 0
    /// The same beams, crisp and contrasty: the light focused down while its card is pressed.
    var sharp = false
    private static let count = 60

    var body: some View {
        let floor = sharp ? 0.1 : 0.72
        var r = AmbientRandom(seed: seed &* 31 &+ 7)
        var stops: [Gradient.Stop] = []
        var at = 0.0
        while at < 1 {
            let width = (0.5 + r.unit()) / Double(Self.count)
            let level = floor + (1 - floor) * pow(r.unit(), 0.7)
            stops.append(.init(color: .black.opacity(level), location: at))
            stops.append(.init(color: .black.opacity(level), location: min(1, at + width * 0.55)))
            at += width
        }
        stops.append(.init(color: stops[0].color, location: 1))
        return AngularGradient(stops: stops, center: .center, angle: .degrees(turn))
            .blur(radius: sharp ? 0.6 : 3)
    }
}

/// Ambient light around a card's artwork, as an LED strip behind a TV lights the wall:
/// the artwork itself, a little larger and blurred, so each edge's colours spill from
/// that edge. Three versions of it are drawn once each (drawingGroup): as it is, turned
/// half round, and mirrored, which have the same outline but the colours in other
/// places; AmbientMovie blends them around the ring and lights arcs of it, and only
/// those masks, a slight hue drift and the rays' sway move, at 30 frames a second.
/// Dark appearance adds the light (plusLighter), as light does on a dark wall; light
/// appearance tints more softly. Reduce Motion holds it still.
struct AmbientGlow: View {
    let image: Image
    let size: CGSize
    let seed: Int
    var dimmed = false
    /// The card is pressed: the light closes like a spotlight's aperture, drawing in
    /// toward the artwork with its rays turning crisp, and goes out behind the shrunken
    /// artwork; on release it opens back up slowly.
    var pressed = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var settings = AmbientGlowSettings.shared

    private func layer(_ angle: Double, _ mirror: Bool, frame: CGSize) -> some View {
        func art() -> some View {
            image.resizable().scaledToFill()
                .frame(width: size.width, height: size.height).clipped()
                .rotationEffect(.degrees(angle))
                .scaleEffect(x: mirror ? -1 : 1, y: 1)
        }
        // A soft wash on the wall, and the brighter band just past the edge where the
        // strip's light lands first.
        return ZStack {
            art().scaleEffect(1.09).blur(radius: size.width * 0.07)
            art().scaleEffect(1.03).blur(radius: size.width * 0.03).opacity(0.75)
        }
        .frame(width: frame.width, height: frame.height)
        // On a light page the blurred art's mid-tones read as grey: lifted and more
        // vivid there, it reads as coloured light.
        .saturation(dimmed ? 1.15 : (scheme == .dark ? 1.5 : 1.9))
        .brightness(scheme == .dark ? 0 : (dimmed ? 0.04 : 0.12))
        .drawingGroup()
    }

    var body: some View {
        switch settings.mode {
        case .original: originalBody
        default: EmptyView()   // the zoomable grid draws its own light (LibraryGlowView)
        }
    }


    /// The original grid's gradient glow (used when the new library grid is off).
    @ViewBuilder private var originalBody: some View {
        // Kept tight, so neighbouring cards' light stays apart in the gaps between them.
        let spread = size.width * 0.17
        let frame = CGSize(width: size.width + spread * 2, height: size.height + spread * 2)
        let movie = AmbientMovie(seed: seed)
        let dark = scheme == .dark
        // A game that is not installed throws a fainter, less vivid light.
        let strength = (dark ? 0.92 : 0.8) * (dimmed ? 0.3 : 1)
        let plain = layer(0, false, frame: frame), turned = layer(180, false, frame: frame), mirrored = layer(0, true, frame: frame)
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let f = movie.frame(at: reduceMotion ? 0 : t)
            ZStack {
                plain
                turned.mask { AmbientMovie.mask(f.turned) }
                mirrored.mask { AmbientMovie.mask(f.mirrored) }
            }
            .compositingGroup()
            .hueRotation(.degrees(f.hue))
            // In the dark the light adds to the page (plusLighter): a very bright artwork's
            // light is brought down at the top (AmbientGlow.metal) so it does not glare.
            // ml1219: off on a light page, where a knee of 0 left every pixel as it was.
            .colorEffect(ShaderLibrary.ambientKnee(.float(0.3)), isEnabled: dark)
            .mask { AmbientMovie.mask(f.light) }
            .mask {
                let turn = reduceMotion ? 0 : 1.2 * sin(t * 0.12 + Double(seed % 97))
                ZStack {
                    AmbientRays(seed: seed, turn: turn).opacity(pressed ? 0 : 1)
                    AmbientRays(seed: seed, turn: turn, sharp: true).opacity(pressed ? 1 : 0)
                }
                // The rays sharpen first, then the light draws in and goes out.
                .animation(pressed ? .easeOut(duration: 0.2) : .easeIn(duration: 0.9), value: pressed)
            }
            // Closed, the light's outer edge sits inside the shrunken artwork.
            .scaleEffect(pressed ? LibraryCardArtworkPress.pressedScale * size.width / frame.width : 1)
            .animation(pressed ? .easeInOut(duration: 0.55) : .easeInOut(duration: 1.6), value: pressed)
            .opacity(strength * (pressed ? 0 : 1))
            .animation(pressed ? .easeIn(duration: 0.6) : .easeOut(duration: 1.3), value: pressed)
            .blendMode(dark ? .plusLighter : .normal)
        }
        .frame(width: frame.width, height: frame.height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// What a card's glow is made of: the same artwork the card shows.
enum AmbientArt {
    case steam(Int)
    case library(LibraryEntry)
}

/// A grid card's artwork frame and what its glow is made of, reported up to the
/// library, which draws every glow in one layer behind all the cards
/// (AmbientGlowLayer): a card's own background would be painted over its
/// neighbours by the cards after it.
struct AmbientGlowItem: Identifiable {
    let id: String
    let seed: Int
    let art: AmbientArt
    var dimmed = false
    var pressed = false
    let bounds: Anchor<CGRect>
}

struct AmbientGlowKey: PreferenceKey {
    static let defaultValue: [AmbientGlowItem] = []
    static func reduce(value: inout [AmbientGlowItem], nextValue: () -> [AmbientGlowItem]) { value += nextValue() }
}

/// The library's ambient light: a glow behind every grid card that has reported
/// its frame (only the cards the lazy grids have built). MADEIRA_LIBRARY_AMBIENT=0
/// turns it off.
struct AmbientGlowLayer: View {
    static var enabled: Bool { AmbientGlowSettings.shared.mode != .off }
    @ObservedObject private var settings = AmbientGlowSettings.shared
    let items: [AmbientGlowItem]
    var body: some View {
        if Self.enabled {
            GeometryReader { proxy in
                var seen = Set<String>()
                let unique = items.filter { seen.insert($0.id).inserted }
                ForEach(unique) { item in AmbientGlowCard(item: item, frame: proxy[item.bounds]) }
            }
        }
    }
}

/// One card's glow, once its artwork is loaded.
private struct AmbientGlowCard: View {
    let item: AmbientGlowItem
    let frame: CGRect
    @State private var image: UIImage?
    var body: some View {
        ZStack {
            if let image = image ?? AmbientArtwork.cached(item.id) {
                AmbientGlow(image: Image(uiImage: image), size: frame.size, seed: item.seed, dimmed: item.dimmed, pressed: item.pressed)
            } else {
                Color.clear.frame(width: 1, height: 1)
            }
        }
        .position(x: frame.midX, y: frame.midY)
        .task(id: item.id) { if image == nil { image = await AmbientArtwork.load(item) } }
    }
}

/// A card's artwork for its glow: loaded once, shrunk (the glow blurs it anyway) and
/// kept, so the glow's three layers share one small bitmap instead of each decoding
/// the full artwork.
@MainActor
enum AmbientArtwork {
    private static let cache = NSCache<NSString, UIImage>()

    static func cached(_ id: String) -> UIImage? { cache.object(forKey: id as NSString) }

    static func load(_ item: AmbientGlowItem) async -> UIImage? {
        if let hit = cached(item.id) { return hit }
        var image: UIImage?
        switch item.art {
        case .steam(let appID):
            for url in SteamGamesRules.artwork(appID: appID, owned: { SteamOwnedLibrary.shared.game($0) }) {
                if let found = await fetch(url) { image = found; break }
            }
        case .library(let entry):
            if let name = entry.coverFile {
                image = UIImage(contentsOfFile: LibraryModel.documents
                    .appendingPathComponent("madeira-art/" + URL(fileURLWithPath: name).lastPathComponent).path)
            } else if let id = entry.steamID ?? entry.steamAppID, let url = SteamCatalog.cover(id) {
                image = await fetch(url)
            }
        }
        guard let image, image.size.width > 0 else { return nil }
        let size = CGSize(width: 96, height: (96 * image.size.height / image.size.width).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        cache.setObject(small, forKey: item.id as NSString)
        return small
    }

    private static func fetch(_ url: URL) async -> UIImage? {
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return UIImage(data: data)
    }
}

/// Whether the app's liquid metal is on: Settings › Appearance › Liquid metal, kept in
/// madeira.cfg as env.MADEIRA_LIQUID_METAL (off, plain Liquid Glass, unless it is 1). It
/// covers the Desktop button's fill (LiquidMetalFill) and the bars' glass (GlassSkin), and
/// applies at once, fading between the two.
@MainActor final class LiquidMetalSetting: ObservableObject {
    static let shared = LiquidMetalSetting()
    @Published var on = MadeiraConfig.flag("MADEIRA_LIQUID_METAL", fallback: false) {
        didSet {
            guard on != oldValue else { return }
            MadeiraConfig.set("env.MADEIRA_LIQUID_METAL", on ? "1" : nil)
            if on { GlassSkin.shared.start(fadeIn: true) } else { GlassSkin.shared.stop() }
        }
    }
}

/// A flowing liquid-chrome fill (LiquidMetal.metal, a SwiftUI color shader): white
/// highlights, silver and navy, rainbow dispersion at the highlights' edges and a raised
/// rim, in a capsule (a rounded box of radius half its height). Animated at 60 frames a
/// second; held still with Reduce Motion. Its callers draw their previous fill when liquid
/// metal is off (LiquidMetalSetting).
struct LiquidMetalFill: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            TimelineView(.animation(minimumInterval: 1.0 / 60, paused: reduceMotion)) { context in
                // Kept small, so the shader's float time stays precise.
                let time = Float(context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600))
                Rectangle()
                    .colorEffect(ShaderLibrary.liquidMetal(.float2(geometry.size), .float(reduceMotion ? 0 : time),
                                                           .float(Float(displayScale)), .float(scheme == .light ? 1 : 0)))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct LibraryCardPressedKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// Whether the library card this view is in is being pressed (LibraryCardButtonStyle).
    var libraryCardPressed: Bool {
        get { self[LibraryCardPressedKey.self] }
        set { self[LibraryCardPressedKey.self] = newValue }
    }
}

/// The grid cards' button style: no highlight of its own; the card's artwork shows the
/// press (LibraryCardArtworkPress) and its ambient light closes around it.
struct LibraryCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.environment(\.libraryCardPressed, configuration.isPressed)
    }
}

extension View {
    /// A library card's button style: a grid card shows its press on its artwork
    /// (LibraryCardButtonStyle); a list row keeps the plain style.
    @ViewBuilder func libraryCardButtonStyle(grid: Bool) -> some View {
        if grid { buttonStyle(LibraryCardButtonStyle()) } else { buttonStyle(.plain) }
    }
}

/// A grid card's artwork: shrinks while its card is pressed and springs back on
/// release, and reports its frame (unscaled) and its press to the library's ambient
/// light (AmbientGlowLayer).
struct LibraryCardArtworkPress: ViewModifier {
    static let pressedScale: CGFloat = 0.94
    @Environment(\.libraryCardPressed) private var pressed
    let glow: (_ pressed: Bool, _ bounds: Anchor<CGRect>) -> AmbientGlowItem
    func body(content: Content) -> some View {
        content
            .scaleEffect(pressed ? Self.pressedScale : 1)
            .animation(pressed ? .spring(response: 0.26, dampingFraction: 0.86) : .spring(response: 0.42, dampingFraction: 0.58),
                       value: pressed)
            .anchorPreference(key: AmbientGlowKey.self, value: .bounds) { [glow(pressed, $0)] }
    }
}

struct LibraryBadges: View {
    let entry: LibraryEntry
    /// A state pill after the format pills (a Steam game's "Update").
    var note: String? = nil
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) { format; size }
            VStack(alignment: .leading, spacing: 4) { format; size }
        }
    }
    private var format: some View {
        HStack(spacing: 4) {
            ForEach(Self.formatTexts(entry, note: note), id: \.self) { badge($0) }
        }
    }
    @ViewBuilder private var size: some View {
        if let text = Self.sizeText(entry) { badge(text) }
    }
    /// The format pills' texts, in order (also the zoomable grid's measured labels). No bitness or graphics API pills: both were
    /// read from the program before it ran and were often wrong.
    static func formatTexts(_ entry: LibraryEntry, note: String?) -> [String] {
        var texts: [String] = []
        if entry.isBatch { texts.append("Batch") }   // ml1163
        if let note { texts.append(note) }
        return texts
    }
    static func sizeText(_ entry: LibraryEntry) -> String? {
        entry.folderBytes.map { String(format: $0 < 1_000_000_000 ? "%.2f GB" : "%.1f GB", Double($0) / 1_000_000_000) }
    }
    @ViewBuilder private func badge(_ text: String) -> some View {
        if text == "Update" {
            // EmuPC: an update stands out (tinted, with an arrow) instead of a grey pill like the size.
            Label(text, systemImage: "arrow.down.circle.fill").labelStyle(.titleAndIcon)
                .font(.caption2.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                .padding(.horizontal, 6).padding(.vertical, 4)
                .foregroundStyle(Color.accentColor)
                .background(Color.accentColor.opacity(0.16), in: Capsule())
        } else {
            Text(text).font(.caption2.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
                .padding(.horizontal, 5).padding(.vertical, 4)
                .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }
}

/// JIT and Memory+ at the top of Settings, each with a green check or a red cross (the
/// developer interface's badges), and "Ready to play" beside them once both are there.
/// Checked every 2 s.
struct LibraryStatus: View {
    @State private var jit = false
    @State private var memory = false
    let ticks = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                badge("JIT", jit)
                badge("Memory+", memory)
                if jit && memory {
                    Text("Ready to play").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                        .padding(.leading, 4)
                }
            }
            if !memory {
                Text("Memory+ requires the Increased Memory Limit entitlement in this signed copy of EmuPC. Enabling JIT does not grant it. Check that your signing tool enables this capability for EmuPC, then sign and install the updated app without deleting your existing installation.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { update() }.onReceive(ticks) { _ in update() }
    }
    private func badge(_ label: String, _ enabled: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: enabled ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(enabled ? Color.green : Color.red)
            Text(label).foregroundStyle(enabled ? .primary : .secondary)
        }
        .font(.footnote)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background((enabled ? Color.green : Color.red).opacity(0.1), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityElement(children: .ignore).accessibilityLabel("\(label): \(enabled ? "enabled" : "unavailable")")
    }
    private func update() { jit = StikJITHelper.ready; memory = EntitlementStatus.check().increasedMemory }
}

/// A section title with a count; with `collapsed` set, tapping the title
/// collapses or expands the section (the state is the caller's, persisted).
struct LibrarySectionHeader<Trailing: View>: View {
    let title: String
    var count: Int?
    var collapsed: Binding<Bool>? = nil
    @ViewBuilder var trailing: Trailing
    var body: some View {
        if let collapsed {
            HStack(alignment: .center, spacing: 10) {
                Button {
                    withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .spring(response: 0.28, dampingFraction: 0.82)) { collapsed.wrappedValue.toggle() }
                } label: {
                    HStack(alignment: .center, spacing: 8) {
                        Text(title).font(.title3.weight(.heavy))
                        if let count, count > 0 {
                            Text("\(count)")
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(.ultraThinMaterial, in: Capsule())
                                .overlay(Capsule().stroke(.primary.opacity(0.14), lineWidth: 0.8))
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(collapsed.wrappedValue ? 0 : 90))
                            .frame(width: 24, height: 24)
                            .background(.ultraThinMaterial, in: Circle())
                            .overlay(Circle().stroke(.primary.opacity(0.12), lineWidth: 0.8))
                    }.contentShape(Rectangle()).frame(minHeight: 44)
                }.buttonStyle(.plain)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityValue(collapsed.wrappedValue ? "Collapsed" : "Expanded")
                Spacer()
                trailing
            }
        } else {
            HStack(alignment: .center, spacing: 8) {
                Text(title).font(.title3.weight(.heavy))
                if let count, count > 0 {
                    Text("\(count)")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(.primary.opacity(0.14), lineWidth: 0.8))
                }
                Spacer()
                trailing
            }.accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
        }
    }
}

/// The library's store tabs: with Group by Platform, a segmented control at the top of the
/// page shows one store's section at a time (Steam, the games you added, GOG, itch.io, Epic
/// Games, EA app) or All of them. Only the sections the page would show get a tab, and with
/// fewer than two there are none. env.MADEIRA_LIBRARY_TABS = 0: no tabs, every section on one page.
enum LibraryStoreTab: String, CaseIterable, Identifiable {
    case all, steam, other, gog, itch, epic, ea, amazon
    var id: String { rawValue }
    static let key = "madeiraLibraryStoreTab"
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_LIBRARY_TABS") }

    /// Short, so every segment fits across a phone.
    var title: String {
        switch self {
        case .all: return L("All")
        case .steam: return "Steam"
        case .other: return L("Other")
        case .gog: return "GOG"
        case .itch: return "itch.io"
        case .epic: return "Epic"
        case .ea: return "EA"
        case .amazon: return "Amazon"
        }
    }

    /// All, then a tab for each section the page shows; none with fewer than two sections.
    /// `steam` is whether the page has a Steam section.
    @MainActor static func available(steam: Bool) -> [LibraryStoreTab] {
        guard enabled else { return [] }
        var tabs: [LibraryStoreTab] = []
        if steam { tabs.append(.steam) }
        tabs.append(.other)
        if GOGLibrary.enabled { tabs.append(.gog) }
        if ItchLibrary.enabled { tabs.append(.itch) }
        if EpicLibrary.enabled { tabs.append(.epic) }
        if EALibrary.enabled { tabs.append(.ea) }
        if AmazonLibrary.enabled { tabs.append(.amazon) }
        return tabs.count < 2 ? [] : [.all] + tabs
    }

    /// The stored tab, or All when it is not offered (its store was turned off).
    static func current(_ stored: String, in tabs: [LibraryStoreTab]) -> LibraryStoreTab {
        guard let tab = LibraryStoreTab(rawValue: stored), tabs.contains(tab) else { return .all }
        return tab
    }

    func shows(_ section: LibraryStoreTab) -> Bool { self == .all || self == section }
}

/// EmuPC 2.0: SteamOS × visionOS Liquid Glass store filter pill bar (no outer clipped box).
struct LibraryStoreTabBar: View {
    let tabs: [LibraryStoreTab]
    @Binding var selection: String
    @ObservedObject private var theme = ThemeSettings.shared
    @Namespace private var pill

    private var picked: Binding<LibraryStoreTab> {
        Binding(get: { LibraryStoreTab.current(selection, in: tabs) },
                set: { tab in withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .spring(response: 0.28, dampingFraction: 0.84)) { selection = tab.rawValue } })
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(tabs) { tab in
                    let on = picked.wrappedValue == tab
                    Button { UISound.shared.play(.move); picked.wrappedValue = tab } label: {
                        Text(tab.title)
                            .font(.subheadline.weight(on ? .bold : .semibold))
                            .lineLimit(1).fixedSize()
                            .padding(.horizontal, 15).padding(.vertical, 8)
                            .foregroundStyle(on ? theme.accent.onAccent : Color.primary.opacity(0.88))
                            .contentTransition(.interpolate)
                            .background {
                                // EmuPC: one selection pill that slides between the stores.
                                Capsule()
                                    .fill(.ultraThinMaterial)
                                    .overlay(Capsule().stroke(.white.opacity(0.16), lineWidth: 0.9))
                                if on {
                                    Capsule()
                                        .fill(theme.accent.color)
                                        .overlay(Capsule().stroke(.white.opacity(0.45), lineWidth: 1))
                                        .matchedGeometryEffect(id: "storePill", in: pill)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .sensoryFeedback(.selection, trigger: on)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            .padding(.vertical, 4)
        }
        .scrollClipDisabled()
        .accessibilityLabel("Store")
    }
}

/// A section's cards or rows in the library's layout ("cards", "compact",
/// "list" or "compactList"): every section of the library page uses it.
struct LibraryCells<Item: Identifiable, Cell: View>: View {
    let items: [Item]
    let layout: String
    let width: CGFloat
    @ViewBuilder let cell: (_ item: Item, _ list: Bool, _ dense: Bool) -> Cell
    var body: some View {
        if layout == "list" || layout == "compactList" {
            let dense = layout == "compactList"
            LazyVStack(spacing: dense ? 4 : 8) { ForEach(items) { item in cell(item, true, dense) } }
        } else {
            let compact = layout == "compact"
            let width = max(1, min(self.width, 1100) - 32)
            let count = max(1, Int((width + 12) / (compact ? 110 : 154)))
            let cardWidth = min(compact ? 115.0 : 164.0, (width - CGFloat(count - 1) * 12) / CGFloat(count))
            // The width the cards leave goes into the gaps (up to 34 pt), so the grid
            // nearly spans the margins and each card's ambient light keeps to its own space.
            let gap = count > 1 ? max(12, min(34, (width - CGFloat(count) * cardWidth) / CGFloat(count - 1))) : 12
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(cardWidth), spacing: gap, alignment: .top), count: count), alignment: .center, spacing: 18) {
                ForEach(items) { item in cell(item, false, false) }
            }.frame(maxWidth: .infinity, alignment: .center)
        }
    }
}

// MARK: - Group by rules (Foundation only; tests/host/check-library-groups.py compiles this part)

/// The library's Group by choice: "platform" is the sections (LibraryView);
/// "played" groups by when a game was last played, "installed" into Installed
/// and Not installed, and "none" is one grid. Those three list the games you
/// added and Steam's games together, each group in the library's Sort by order.
enum LibraryGrouping {
    enum Source: Hashable {
        case entry(UUID), steam(Int)
        var key: String {
            switch self {
            case .entry(let id): return "entry:" + id.uuidString
            case .steam(let appID): return "steam:\(appID)"
            }
        }
    }

    /// One game of any source, as far as the groups and the sort need it.
    struct Game: Identifiable, Equatable {
        let source: Source
        var title: String
        /// On disk; a Steam game being downloaded counts, as under the Steam title.
        var installed: Bool
        var lastPlayed: Date?
        var bytes: Int64?
        /// Its library entry's place in the library file (later is newer); nil without one.
        var position: Int?
        var id: Source { source }
    }

    struct Group: Identifiable, Equatable {
        let id: String
        /// nil: no header (Group by None).
        let title: String?
        var games: [Game]
    }

    /// Sort by ("played", "name", "added" or "size") as the library sorts the games
    /// you added: a game without a library entry sorts as never played, of unknown
    /// size and, for "added", after the games that have one; ties go by name.
    static func sorted(_ games: [Game], by sort: String) -> [Game] {
        games.sorted { a, b in
            switch sort {
            case "played":
                if a.lastPlayed != b.lastPlayed { return (a.lastPlayed ?? .distantPast) > (b.lastPlayed ?? .distantPast) }
            case "added":
                if a.position != b.position { return (a.position ?? -1) > (b.position ?? -1) }
            case "size":
                if a.bytes != b.bytes { return (a.bytes ?? -1) > (b.bytes ?? -1) }
            default:
                break
            }
            let order = a.title.localizedStandardCompare(b.title)
            return order == .orderedSame ? a.source.key < b.source.key : order == .orderedAscending
        }
    }

    /// The groups of a Group by choice other than "platform", in page order,
    /// without empty ones. Last played: today, the past 7 and 30 days (counted
    /// from the start of today), earlier, then never played.
    static func groups(_ games: [Game], by grouping: String, sort: String,
                       now: Date = Date(), calendar: Calendar = .current) -> [Group] {
        let games = sorted(games, by: sort)
        var groups: [Group]
        switch grouping {
        case "played":
            let today = calendar.startOfDay(for: now)
            let week = calendar.date(byAdding: .day, value: -6, to: today) ?? today
            let month = calendar.date(byAdding: .day, value: -29, to: today) ?? today
            groups = [Group(id: "today", title: L("Today"), games: []), Group(id: "week", title: L("Past 7 days"), games: []),
                      Group(id: "month", title: L("Past 30 days"), games: []), Group(id: "earlier", title: L("Earlier"), games: []),
                      Group(id: "never", title: L("Never played"), games: [])]
            for game in games {
                let index: Int
                if let played = game.lastPlayed {
                    index = played >= today ? 0 : played >= week ? 1 : played >= month ? 2 : 3
                } else {
                    index = 4
                }
                groups[index].games.append(game)
            }
        case "installed":
            groups = [Group(id: "installed", title: "Installed", games: games.filter(\.installed)),
                      Group(id: "notInstalled", title: "Not installed", games: games.filter { !$0.installed })]
        default:
            groups = [Group(id: "all", title: nil, games: games)]
        }
        return groups.filter { !$0.games.isEmpty }
    }

    /// The collapsed groups' ids, stored comma-separated ("played.today,installed.notInstalled").
    static func collapsed(_ stored: String) -> Set<String> {
        Set(stored.split(separator: ",").map(String.init))
    }

    static func storing(_ collapsed: Set<String>) -> String { collapsed.sorted().joined(separator: ",") }
}

// MARK: - Group by view

extension LibraryGrouping.Game {
    /// A game you added; `position` is its index in LibraryModel.entries.
    init(entry: LibraryEntry, position: Int) {
        self.init(source: .entry(entry.id), title: entry.title, installed: true,
                  lastPlayed: entry.lastPlayed, bytes: entry.folderBytes, position: position)
    }
}

/// The library page under a Group by other than Platform: the games you added
/// and Steam's games in one set of groups (LibraryGrouping). A card opens as in
/// its own section: a game you added or an installed Steam game its Game details
/// page, any other Steam game its download sheet. Not installed Steam games are
/// listed only while signed in.
struct LibraryGroupedGames<LocalCell: View>: View {
    let grouping: String
    let search: String
    var layout = "cards"
    var sort = "played"
    var width: CGFloat = 390
    /// Opens a game's Game details page (LibraryView's details sheet).
    let open: (LibraryEntry) -> Void
    /// A game you added: LibraryView's own card, with its controller focus.
    @ViewBuilder let localCell: (_ entry: LibraryEntry, _ list: Bool, _ dense: Bool) -> LocalCell
    @ObservedObject private var library = LibraryModel.shared
    @ObservedObject private var steamGames = SteamGamesModel.shared
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("madeiraLibraryCollapsedGroups") private var collapsedGroups = ""
    @State private var steamSheet: SteamSelection?

    private struct SteamSelection: Identifiable { let id: Int }

    private struct Sources {
        var games: [LibraryGrouping.Game] = []
        var entries: [UUID: LibraryEntry] = [:]
        var steam: [Int: SteamGamesRules.Item] = [:]
    }

    private var sources: Sources {
        var result = Sources()
        let query = search.trimmingCharacters(in: .whitespaces)
        var steamEntries: [Int: (position: Int, entry: LibraryEntry)] = [:]
        for (position, entry) in library.entries.enumerated() where entry.desktop != true && entry.listedInLibrary {
            if let appID = entry.steamAppID { steamEntries[appID] = (position, entry) }
            else if query.isEmpty || entry.title.localizedCaseInsensitiveContains(query) {
                result.entries[entry.id] = entry
                result.games.append(LibraryGrouping.Game(entry: entry, position: position))
            }
        }
        if SteamGamesSection.shown {
            let enabled = SteamOwnedLibrary.enabled
            let downloading = Set(steam.downloads.keys)
            for item in SteamGamesRules.items(installed: steamGames.games, owned: enabled ? steam.owned : [], search: query) {
                let installed = item.installed != nil || downloading.contains(item.id)
                guard installed || (enabled && steam.signedIn) else { continue }
                let recorded = steamEntries[item.id]
                let steamPlayed = steam.playtime[item.id].flatMap {
                    $0.lastPlayed > 0 ? Date(timeIntervalSince1970: TimeInterval($0.lastPlayed)) : nil
                }
                result.steam[item.id] = item
                result.games.append(LibraryGrouping.Game(source: .steam(item.id), title: item.name, installed: installed,
                                                         lastPlayed: [recorded?.entry.lastPlayed, steamPlayed].compactMap { $0 }.max(),
                                                         bytes: recorded?.entry.folderBytes, position: recorded?.position))
            }
        }
        return result
    }

    var body: some View {
        let sources = self.sources
        let groups = LibraryGrouping.groups(sources.games, by: grouping, sort: sort)
        let collapsed = LibraryGrouping.collapsed(collapsedGroups)
        VStack(alignment: .leading, spacing: 24) {
            if groups.isEmpty {
                if search.isEmpty {
                    ContentUnavailableView("Make yourself at home", systemImage: "gamecontroller", description: Text("Copy a game's folder into EmuPC › wine › drive_c with the Files app, then tap + and choose its .exe."))
                } else {
                    Text("No games match your search.").foregroundStyle(.secondary)
                }
            }
            ForEach(groups) { group in
                let key = grouping + "." + group.id
                VStack(alignment: .leading, spacing: 14) {
                    if let title = group.title {
                        LibrarySectionHeader(title: title, count: group.games.count,
                                             collapsed: SteamGamesSection.collapsible ? collapsedBinding(key) : nil) { EmptyView() }
                    }
                    if !(collapsed.contains(key) && SteamGamesSection.collapsible) {
                        LibraryCells(items: group.games, layout: layout, width: width) { game, list, dense in
                            cell(game, sources, list: list, dense: dense)
                        }
                    }
                }
            }
        }
        // As the Steam section does: the library reappears after every session.
        .onAppear {
            steamGames.refresh()
            if SteamOwnedLibrary.enabled { steam.start(); steam.reconcileSession() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { steamGames.refresh(); if SteamOwnedLibrary.enabled { steam.reconcileSession() } }
        }
        .sheet(item: $steamSheet) { selection in
            SteamGameSheet(appID: selection.id) { entry in
                // Let the download sheet finish dismissing before presenting the details page.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { open(entry) }
            }
        }
        .alert("Steam", isPresented: Binding(get: { steam.error != nil }, set: { if !$0 { steam.error = nil } })) {
            Button("OK", role: .cancel) { steam.error = nil }
        } message: { Text(steam.error ?? "") }
    }

    private func collapsedBinding(_ key: String) -> Binding<Bool> {
        Binding(get: { LibraryGrouping.collapsed(collapsedGroups).contains(key) }, set: { on in
            var set = LibraryGrouping.collapsed(collapsedGroups)
            if on { set.insert(key) } else { set.remove(key) }
            collapsedGroups = LibraryGrouping.storing(set)
        })
    }

    @ViewBuilder private func cell(_ game: LibraryGrouping.Game, _ sources: Sources, list: Bool, dense: Bool) -> some View {
        switch game.source {
        case .entry(let id):
            if let entry = sources.entries[id] { localCell(entry, list, dense).modifier(GameDeleteMenu(entry: entry)) }
        case .steam(let appID):
            if let item = sources.steam[appID] {
                Button {
                    if let installed = item.installed { open(library.steamEntry(installed, title: item.name)) }
                    else { steamSheet = SteamSelection(id: appID) }
                } label: { SteamGameCell(item: item, list: list, dense: dense) }
                    .libraryCardButtonStyle(grid: !list)
                    .modifier(GameDeleteMenu(entry: item.installed.map { library.steamEntry($0, title: item.name) }))
            }
        }
    }
}

struct LibraryView: View {
    @ObservedObject private var model = LibraryModel.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var liquidMetal = LiquidMetalSetting.shared
    var play: (LibraryEntry) -> Void
    var enableJIT: () -> Void
    @ObservedObject private var jitState = LibraryJITState.shared
    /// Madeira Dock's start, for Settings › Steam (Onboarding.swift).
    var startDock: (DockGame, Bool) -> Void = { _, _ in }
    /// First-run setup (Onboarding.swift).
    @ObservedObject private var onboarding = OnboardingModel.shared
    @ObservedObject private var jit = JITCoordinator.shared
    /// The library's error is a JIT connection problem with a fix to offer.
    private var jitProblem: JITCoordinator.ConnectionProblem? {
        jit.connectionProblem.flatMap { model.error == $0.message ? $0 : nil }
    }
    @State private var browser = false
    /// Steam Friends and chat, from the library's toolbar (SteamChat.swift).
    @State private var steamFriends = false
    @State private var selected: LibraryEntry?
    @State private var search = ""
    /// The Settings tab's own search text, kept apart from the library's.
    @State private var settingsSearch = ""
    /// The Download games tab's search text.
    @State private var downloadSearch = ""
    /// EmuPC: the Mods tab's search (ModsTab.swift).
    @State private var modsSearch = ""
    @State private var focused: UUID?
    @ObservedObject private var controller = LibraryController.shared
    @ObservedObject private var input = InputSettings.shared
    @State private var tab = 0
    // The interface the next start uses (FrontendChoice).
    @State private var developerUI = !FrontendChoice.preferNew
    @State private var restartNotice = false
    @State private var settingsSheet: SettingsSheet?
    @State private var settingsRefresh = 0
    @AppStorage("madeiraLibraryLayout") private var layout = "cards"
    /// The new grid (LibraryGridPage.swift): off by default, and its stored size (a position on the levels).
    @AppStorage(LibraryGridArm.key) private var zoomableGrid = false
    @AppStorage(GridZoomHapticPlayer.key) private var zoomHaptics = true
    @AppStorage(LibraryGridSize.key) private var gridPosition: Double = -1
    @AppStorage("madeiraLibrarySort") private var sort = "played"
    @AppStorage("madeiraLibraryGroup") private var group = "platform"
    @AppStorage("madeiraLibraryCollapsedGroups") private var collapsedGroups = ""
    // Collapsed state of the Other games section (MADEIRA_LIBRARY_COLLAPSE=0: no collapsing).
    @AppStorage("madeiraLibraryHideOthers") private var hideOthers = false
    // The store tab shown with Group by Platform (LibraryStoreTab).
    @AppStorage(LibraryStoreTab.key) private var storeTab = LibraryStoreTab.all.rawValue
    private var storeTabs: [LibraryStoreTab] {
        group == "platform" ? LibraryStoreTab.available(steam: MadeiraDock.enabled && (SteamGamesSection.shown || SteamGamesSection.hasInstalled)) : []
    }
    private var currentTab: LibraryStoreTab { LibraryStoreTab.current(storeTab, in: storeTabs) }
    // The sections follow the Steam section's games and sign-in (SteamGames.swift).
    @ObservedObject private var steamGames = SteamGamesModel.shared
    @ObservedObject private var steamLibrary = SteamOwnedLibrary.shared
    private var entries: [LibraryEntry] {
        // Steam games are listed in their own section (SteamGames.swift).
        let visible = model.entries.filter { $0.desktop != true && $0.listedInLibrary && $0.steamAppID == nil && $0.epicAppName == nil && $0.gogProductID == nil && $0.itchGameID == nil && $0.eaOfferID == nil && $0.amazonProductID == nil && (search.isEmpty || $0.title.localizedCaseInsensitiveContains(search)) }
        if sort == "added" { return visible.reversed() }
        return visible.sorted {
            if sort == "played", $0.lastPlayed != $1.lastPlayed { return ($0.lastPlayed ?? .distantPast) > ($1.lastPlayed ?? .distantPast) }
            if sort == "size", $0.folderBytes != $1.folderBytes { return ($0.folderBytes ?? -1) > ($1.folderBytes ?? -1) }
            return $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }
    /// The games you added in the page's order, for the controller's focus. Grouping
    /// and sorting go game by game, so their order among the Steam games is the
    /// order without them.
    private var focusOrder: [LibraryEntry] {
        guard group != "platform" else { return currentTab.shows(.other) ? entries : [] }
        // A library file edited by hand (or written by a fork) may repeat an id: keep the first.
        let positions = Dictionary(model.entries.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let games = entries.map { LibraryGrouping.Game(entry: $0, position: positions[$0.id] ?? 0) }
        let collapsed = SteamGamesSection.collapsible ? LibraryGrouping.collapsed(collapsedGroups) : []
        return LibraryGrouping.groups(games, by: group, sort: sort)
            .filter { !collapsed.contains(group + "." + $0.id) }
            .flatMap(\.games).compactMap { game in
                if case .entry(let id) = game.source { return byID[id] }
                return nil
            }
    }
    var body: some View {
        // The system tab bar: on iOS 26 it is the floating Liquid Glass bar whose
        // glass selection slides between the tabs and follows a drag. Icons only; the
        // names stay for VoiceOver.
        TabView(selection: Binding(get: { tab }, set: { switchTab(to: $0) })) {
            // The card layouts: the zoomable page or the original one (LibraryGridArm).
            // EmuPC 2.0: subtle dark ambient canvas behind the library so the animated
            // cover shine (LibraryGridGlow / AmbientGlowLayer) stands out richly.
            Group { if LibraryGridArm.zoomable(setting: zoomableGrid, layout: layout) { zoomableLibrary } else { library } }
                .background {
                    if colorScheme == .dark {
                        AmbientGlassBackdrop()
                    } else {
                        Color(uiColor: .systemGroupedBackground).ignoresSafeArea()
                    }
                }
                .tabItem { Image(systemName: "square.grid.2x2.fill").accessibilityLabel("Library") }
                .toolbar(CompactTabs.on ? .hidden : .automatic, for: .tabBar)
                .tag(0)
            // Download games (DownloadGames.swift): Steam downloads and games from a link or Files.
            DownloadGamesView(search: downloadSearch) { entry in
                // The details sheet hangs off the Library page, so show that tab first.
                switchTab(to: 0)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { selected = entry }
            }
                .tabItem { Image(systemName: "arrow.down.circle.fill").accessibilityLabel("Download games") }
                .toolbar(CompactTabs.on ? .hidden : .automatic, for: .tabBar)
                .tag(2)
            // EmuPC: mods for the library's games (ModsTab.swift).
            ModsTabView(search: modsSearch)
                .tabItem { Image(systemName: "puzzlepiece.extension.fill").accessibilityLabel("Mods") }
                .toolbar(CompactTabs.on ? .hidden : .automatic, for: .tabBar)
                .tag(3)
            settingsTab
                .tabItem { Image(systemName: "gearshape.fill").accessibilityLabel("Settings") }
                .toolbar(CompactTabs.on ? .hidden : .automatic, for: .tabBar)
                .tag(1)
        }
        // EmuPC issue #4: on a near-square iPhone (iPhone Duo) iOS moves the tab bar
        // into the navigation bar's side rail, where its buttons don't answer taps.
        // There, EmuPC draws its own tab buttons at the bottom instead.
        .overlay(alignment: .bottom) {
            // The toolbar's buttons sit in that same rail, so they come down here too.
            if CompactTabs.on {
                HStack(spacing: 8) {
                    if tab == 0 { libraryOptionsMenu.modifier(CompactBarButton()) }
                    if tab == 0, SteamSignIn.isSignedIn {
                        SteamFriendsButton { steamFriends = true }.modifier(CompactBarButton())
                    }
                    if tab == 1 {
                        Button(action: enableJIT) { Image(systemName: "bolt.fill") }
                            .disabled(jitState.enabled)
                            .accessibilityLabel("Enable JIT")
                            .modifier(CompactBarButton())
                    }
                    CompactTabBar(tab: tab) { switchTab(to: $0) }
                    if tab == 0 {
                        Button { browser = true } label: { Image(systemName: "plus") }
                            .accessibilityLabel("Add executable")
                            .modifier(CompactBarButton())
                    }
                }
                .padding(.bottom, 8)
            }
        }
        // EmuPC: the iOS 26/27 tab bar shrinks while scrolling down and comes back on the way up.
        .modifier(TabBarMinimizes(on: !CompactTabs.on))
        .onAppear { CompactTabs.installTouchLog() }
        // The system search field (Liquid Glass on iOS 26) in the title's place, left
        // of the library's buttons, on both tabs; each tab keeps its own text.
        .background {
            if tab != 0 {
                LibraryNavSearch(text: tab == 2 ? $downloadSearch : tab == 3 ? $modsSearch : $settingsSearch,
                                 placeholder: tab == 2 ? L("Search games to download") : tab == 3 ? "Search your games" : L("Search settings"))
                    .frame(width: 0, height: 0)
            }
        }
        // Each tab is hosted by the tab bar controller, so a toolbar set inside a tab
        // would not reach the navigation bar: the library's lives here.
        // The title is a large leading toolbar item, level with the library's
        // buttons like an App Store tab title; the bar's centred one is cleared.
        // The trailing glass group changes with the tab (switchTab animates it),
        // which iOS 26 draws as a Liquid Glass morph between the two.
        .navigationTitle("")
        .toolbar {
            // EmuPC: on the Library the title and search sit under the game banner (LibraryTitleSearchRow).
            if tab != 0 { LibraryLargeTitle() }
            // EmuPC issue #4: on the iPhone Duo these buttons are in the bottom bar instead.
            if !CompactTabs.on { if tab == 0 { libraryToolbar } else if tab == 1 { settingsToolbar } }
        }
        // On the tab view, not inside one tab's page: an alert attached to the Library
        // page cannot present while Settings is showing, so an error raised there (its
        // Enable JIT, for one) waited until the Library tab came back.
        .alert(jitProblem == nil ? L("Library") : L("Couldn't Enable JIT"),
               isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            if let jitProblem { jitConnectionActions(jitProblem, retry: enableJIT) { model.error = nil } }
            Button("OK", role: .cancel) { model.error = nil }
        } message: { Text(model.error ?? "") }
        // Signing that runs out: the refresh, and the offer when it could not run (SigningRefresh.swift).
        .modifier(SigningRefreshOffer())
        // A setup opened from Files, a chat or a madeira://setup link (GameSetupShare.swift).
        .modifier(GameSetupInboxPresenter())
        // Replay: your year of play (PlayReplay.swift).
        .modifier(PlayReplayPresenter())
        .sheet(isPresented: $steamFriends) { SteamFriendsView() }
        .onAppear {
            // An ended desktop session's surface never stays over the library.
            EndedSessionSurface.install(); EndedSessionSurface.hide(reason: "library-appeared")
            // First-run setup opens once on a new install.
            onboarding.presentIfNeeded()
        }
        .onAppear {
            LogStore.shared.log("[library-sections] native-steam=\(SteamOwnedLibrary.enabled ? 1 : 0) sections=\(SteamGamesSection.shown ? 1 : 0) collapse=\(SteamGamesSection.collapsible ? 1 : 0)")
        }
        // ml1216: a session replaces the library (ContentView), and the skin's run-loop
        // observer, display link and view walks kept running on the main thread through
        // the whole game. Stop with the library; it starts again when the library returns
        // on either tab (start() does nothing while liquid metal is off).
        .onAppear { GlassSkin.shared.start() }
        .onDisappear { GlassSkin.shared.stop() }
        .onReceive(controller.commands) { command in
            if selected == nil, !browser, !onboarding.presented, command == "tab" || command == "tabBack" { switchTab(to: tab == 0 ? 2 : tab == 2 ? 1 : 0) }
        }
    }
    @ToolbarContentBuilder private var libraryToolbar: some ToolbarContent {
        if SteamSignIn.isSignedIn {
            ToolbarItem(placement: .topBarTrailing) { SteamFriendsButton { steamFriends = true } }
        }
        ToolbarItem(placement: .topBarTrailing) { libraryOptionsMenu }
        ToolbarItem(placement: .topBarTrailing) { Button { browser = true } label: { Label("Add executable", systemImage: "plus") } }
    }
    /// Layout, group and sort: in the toolbar, or in the iPhone Duo's bottom bar (CompactTabs).
    private var libraryOptionsMenu: some View {
    Menu {
        if PlayReplay.enabled {
            Button { PlayReplay.shared.open() } label: { Label("Your Replay", systemImage: "sparkles") }
            Divider()
        }
        if zoomableGrid {
            // The new grid is sized by pinching, so the layout menu has no card sizes: one "Cards" entry
            // stands for the grid (either stored size), and the pinched size is kept.
            Picker("Library layout", selection: Binding(
                get: { layout == "compact" ? "cards" : layout },
                set: { picked in
                    if picked == "cards", layout == "cards" || layout == "compact" { return }
                    layout = picked
                })) {
                Label("Cards", systemImage: "square.grid.2x2").tag("cards")
                Label("List", systemImage: "list.bullet").tag("list")
                Label("Compact list", systemImage: "list.dash").tag("compactList")
            }
        } else {
            // Cards and Compact cards also reset the zoomable grid's pinched size.
            Picker("Library layout", selection: Binding(get: { layout }, set: { layout = $0; gridPosition = -1 })) {
                Label("Cards", systemImage: "square.grid.2x2").tag("cards")
                Label("Compact cards", systemImage: "square.grid.3x3").tag("compact")
                Label("List", systemImage: "list.bullet").tag("list")
                Label("Compact list", systemImage: "list.dash").tag("compactList")
            }
        }
        Picker("Group by", selection: $group) {
            Label("Last played", systemImage: "clock.arrow.circlepath").tag("played")
            Label("Installed", systemImage: "arrow.down.circle").tag("installed")
            Label("Platform", systemImage: "square.stack").tag("platform")
            Label("None", systemImage: "square.grid.2x2").tag("none")
        }.pickerStyle(.menu)
        Picker("Sort by", selection: $sort) {
            Label("Last played", systemImage: "clock").tag("played")
            Label("Name", systemImage: "textformat.abc").tag("name")
            Label("Recently added", systemImage: "plus").tag("added")
            Label("Folder size", systemImage: "internaldrive").tag("size")
        }
    } label: { Label("Library options", systemImage: "line.3.horizontal.decrease") }
    }
    @ToolbarContentBuilder private var settingsToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button(action: enableJIT) {
                HStack(spacing: 6) {
                    Text("Enable JIT")
                    Image(systemName: "bolt.fill").accessibilityHidden(true)
                }
            }
            .disabled(jitState.enabled)
        }
    }
    private func switchTab(to newTab: Int) {
        guard newTab != tab else { return }
        withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .default) { tab = newTab }
    }
    /// Settings search: a section shows when the search is empty or matches one of its words.
    private func settingsShow(_ words: String...) -> Bool {
        let q = settingsSearch.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || words.contains { $0.localizedCaseInsensitiveContains(q) || q.localizedCaseInsensitiveContains($0) }
    }
    /// The Display and Memory and sync settings, on the long page and as pages.
    static var runtimeSettingsShown: Bool { MadeiraConfig.flag("MADEIRA_RUNTIME_SETTINGS") }
    /// The Settings tab: its pages (SettingsPages.swift), or, while the search field holds
    /// text or with env.MADEIRA_SETTINGS_PAGES = 0, the one long page below.
    @ViewBuilder private var settingsTab: some View {
        if SettingsPages.enabled, settingsSearch.trimmingCharacters(in: .whitespaces).isEmpty {
            SettingsPagesList(startDock: startDock)
        } else {
            settings
        }
    }
    private var settings: some View {
        Form {
            // The status sits on the page, not in a card; JIT is enabled from the
            // toolbar's Enable JIT button.
            if settingsShow("ready to play", "JIT", "Memory+", "StikDebug", "status") {
                Section { LibraryStatus().listRowBackground(Color.clear) }
            }
            if settingsShow("JIT", "StikDebug", "built-in", "pairing", "LocalDevVPN") {
                JITSettingsSection()
            }
            if SigningRefresh.enabled, settingsShow("signing", "expires", "refresh", "Apple", "sign-in", "7 days") { SigningSettingsSection() }
            if settingsShow("diagnostics", "extended logging", "logging", "log", "help", "Claude") {
                Section {
                    Toggle("Extended logging", isOn: $input.diagnostics)
                    // ClaudeHelp.swift: the fixes guide, logs and madeira.cfg to a chat.
                    ClaudeHelpButton(entry: nil)
                } header: { Text("Diagnostics") } footer: {
                    Text("Get Help from Claude shares a guide to known fixes, the last logs and madeira.cfg. For one game's config too, use the button on its Game details page.")
                }
            }
            if settingsShow("pointer", "mouse", "cursor", "touch", "trackpad", "sensitivity") {
                Section("Pointer") { LibraryPointerSettings() }
            }
            if settingsShow("interface", "controller", "touch", "home", "console") {
                InterfaceSettingsSection()
            }
            if settingsShow("profile", "name", "avatar", "picture", "photo") {
                ProfileSettingsSection()
            }
            if settingsShow("theme", "accent", "colour", "color", "background", "startup", "animation") {
                ThemeSettingsSection()
                ButtonLayoutSettingsSection()
            }
            if settingsShow("Wi-Fi controllers", "controller", "phone", "multiplayer", "QR", "player") {
                RemotePadSettingsSection()
            }
            if settingsShow("test a controller", "controller", "gamepad", "buttons", "Bluetooth") {
                ControllerTestSection()
            }
            if settingsShow("Steam Controller", "controller", "Bluetooth", "Valve") {
                SteamControllerSettingsSection()
            }
            if settingsShow("external display", "AirPlay", "TV", "monitor", "HDMI", "mirroring") {
                ExternalDisplaySettingsSection()
            }
            if settingsShow("auto-fit", "memory", "RAM", "closed", "crash", "textures") {
                AutoFitSettingsSection()
            }
            if settingsShow("instant replay", "clip", "record", "video", "Photos") {
                InstantReplaySettingsSection()
            }
            if LaptopMode.shared.foldable, settingsShow("laptop mode", "fold", "Duo", "hinge") {
                LaptopModeSettingsSection()
            }
            if settingsShow("heat guard", "thermal", "hot", "temperature", "FPS") {
                HeatGuardSettingsSection()
            }
            if settingsShow("music", "audio", "sound", "spotify", "apple music") {
                MusicSettingsSection()
            }
            if GraphicsSettings.shown, settingsShow("graphics", "Direct3D", "D3D9", "D3D10", "D3D11", "D3D12", "DXMT", "wined3d",
                                                    "vkd3d", "DXVK", "Vulkan", "MoltenVK", "KosmicKrisp") {
                GraphicsSettings(refresh: settingsRefresh)
            }
            if MadeiraConfig.flag("MADEIRA_RUNTIME_SETTINGS") {
                if settingsShow("display", "refresh", "rate", "ProMotion", "120 Hz") { DisplayRateSettings() }
                if settingsShow("memory", "JIT pool", "pool", "video memory", "VRAM", "swap", "coverage", "madsync", "sync", "eco", "all settings") {
                    RuntimeMemorySyncSettings(open: { settingsSheet = $0 }, refresh: settingsRefresh)
                }
            }
            if SteamSettingsSection.shown, settingsShow("Steam", "Dock", "sign in", "account", "setup") {
                SteamSettingsSection(open: { settingsSheet = $0 })
            }
            if GOGLibrary.enabled, settingsShow("GOG", "GOG Galaxy", "sign in", "account") {
                GOGSettingsSection(open: { settingsSheet = $0 })
            }
            if ItchLibrary.enabled, settingsShow("itch.io", "itch", "API key", "sign in", "account") { ItchSettingsSection() }
            if EpicLibrary.enabled, settingsShow("Epic", "Epic Games", "sign in", "account") {
                EpicSettingsSection(open: { settingsSheet = $0 })
            }
            if EALibrary.enabled, settingsShow("EA", "EA app", "Origin", "sign in", "account") {
                EASettingsSection(open: { settingsSheet = $0 })
            }
            if AmazonLibrary.enabled, settingsShow("Amazon", "Amazon Games", "Prime Gaming", "Prime", "sign in", "account") {
                AmazonSettingsSection(open: { settingsSheet = $0 })
            }
            if settingsShow(".NET", "Mono", "Wine Mono", "framework", "download") { WineMonoSettingsSection() }
            if VCRedistModel.enabled, settingsShow("Visual C++", "C++", "runtime", "redist", "vcredist", "download") { VCRedistSettingsSection() }
            if settingsShow("Gecko", "Wine Gecko", "web", "HTML", "Internet Explorer", "download") { WineGeckoSettingsSection() }
            if settingsShow("saves", "backup", "restore", "save games") { SavesSection() }
            if settingsShow("external", "drive", "USB", "SSD", "storage") { ExternalDrivesSection() }
            if settingsShow("appearance", "liquid metal", "metal", "glass") {
                Section {
                    Toggle("Liquid metal", isOn: $liquidMetal.on)
                } header: { Text("Appearance") } footer: {
                    Text("Flowing chrome on the bars and the Desktop button. Off, they use the system's Liquid Glass.")
                }
            }
            if settingsShow("appearance", "grid", "library", "new", "zoom", "pinch", "haptics", "cards") {
                Section {
                    Toggle("New library grid", isOn: $zoomableGrid)
                    if zoomableGrid {
                        Toggle("Zoom haptics", isOn: $zoomHaptics)
                    }
                } footer: {
                    Text("Pinch the library's cards to change how many fit across. Off, the cards use the original grid. Zoom haptics click as the pinch crosses a size.")
                }
            }
            if settingsShow("interface", "developer") {
                Section {
                    Toggle("Developer interface (diagnostics only)", isOn: Binding(get: { developerUI }, set: { on in
                        developerUI = on; FrontendChoice.choose(new: !on); restartNotice = true
                    }))
                } header: { Text("Interface") } footer: {
                    Text("The developer interface is EmuPC's original diagnostic screen. The change applies after EmuPC restarts.")
                }
                Section {
                    Button("Add graphics tests to the library") { GraphicsTests.add(to: model) }
                } footer: {
                    Text("Adds two small 32-bit test programs, Test: OpenGL and Test: Direct3D 8, as games. Each draws for a few seconds, checks its own picture and writes a log like any game.")
                }
            }
            // Search: the matching options of All settings, editable here.
            if !settingsSearch.trimmingCharacters(in: .whitespaces).isEmpty {
                SettingsSearchResults(query: settingsSearch.trimmingCharacters(in: .whitespaces), refresh: settingsRefresh)
            }
            // Credits, last on the Settings page.
            if settingsShow("credits", "thanks", "Will Faust", "Nick", "125hz", "Jfishin", "Jesse", "JesseLovelace", "Dan Perks", "danperks", "bahacan16", "spitefulowl", "meshoklv", "TheHadesc") {
                SettingsCreditsSection()
            }
        }
        .scrollContentBackground(colorScheme == .dark ? .hidden : .automatic)
        // The status row has no section header, so the grouped list's default top margin left a tall
        // empty band under the search field (same as the download store); pull it up.
        .contentMargins(.top, 4, for: .scrollContent)
        .background {
            if colorScheme == .dark { AmbientGlassBackdrop() }
        }
        .alert("Restart EmuPC", isPresented: $restartNotice) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Close EmuPC from the app switcher and open it again to switch interfaces.")
        }
        // The Settings sheets hang off the Form, never off one of its rows: a Form
        // may rebuild its rows while a sheet slides up over it, and a sheet whose
        // owning row is rebuilt closes again at once.
        .sheet(item: $settingsSheet, onDismiss: { settingsRefresh += 1 }) { sheet in
            switch sheet {
            case .allSettings: AllSettingsView()
            case .steamSignIn: SteamSignInView()
            case .gogSignIn: GOGSignInView()
            case .epicSignIn: EpicSignInView()
            case .amazonSignIn: AmazonSignInView()
            case .eaSignIn: EASignInView()
            case .dock: MadeiraDockView(start: startDock)
            case .steamFriends: SteamFriendsView()
            }
        }
    }
    private var library: some View {
        GeometryReader { viewport in
        ScrollViewReader { reader in
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                // EmuPC: the last game played, edge to edge at the top, then the other recent ones.
                if search.isEmpty {
                    LibraryHome(width: viewport.size.width, play: play) { selected = $0 }
                        .padding(.top, -16)
                }
                LibraryTitleSearchRow(search: $search)
                if !storeTabs.isEmpty { LibraryStoreTabBar(tabs: storeTabs, selection: $storeTab) }
                desktopButton
                // Games installed on this iPhone as their own apps (PhoneGames.swift).
                if search.isEmpty { PhoneGamesRow() }
                // The library's sections, as in the fork: Steam (installed and downloading
                // Steam games, then Not installed), then Other games, the games you added.
                // Steam games start through Madeira Dock (SteamGames.swift); an installed one
                // opens its Game details page like any library game. Without the Steam
                // section the games you added are one grid.
                // Installed Steam games first, then the games you added, then the
                // account's Not installed games. With nothing installed (or
                // downloading) the games you added are the top section and the
                // whole Steam section, sign-in included, follows them.
                // Any other Group by choice lists every game in one set of groups.
                if group != "platform" {
                    LibraryGroupedGames(grouping: group, search: search, layout: layout, sort: sort, width: viewport.size.width,
                                        open: { selected = $0 }) { entry, list, dense in
                        libraryItem(entry, list: list, dense: dense)
                    }
                } else {
                // A store tab shows only its own section (LibraryStoreTab).
                let tab = currentTab
                let steamFirst = MadeiraDock.enabled && SteamGamesSection.hasInstalled
                if steamFirst && tab.shows(.steam) {
                    SteamGamesSection(search: search, layout: layout, sort: sort, width: viewport.size.width,
                                      part: .installed, open: { selected = $0 })
                }
                if SteamGamesSection.shown {
                    if tab.shows(.other) {
                        VStack(alignment: .leading, spacing: 14) {
                            // Games are added with the + in the navigation bar.
                            LibrarySectionHeader(title: L("Other games"), count: entries.count,
                                                 collapsed: SteamGamesSection.collapsible ? $hideOthers : nil) { EmptyView() }
                            if hideOthers && SteamGamesSection.collapsible {
                                EmptyView()
                            } else if entries.isEmpty {
                                Text(search.isEmpty
                                     ? "Copy a game's folder into EmuPC › wine › drive_c with the Files app, then tap + and choose its .exe."
                                     : L("No other games match your search."))
                                    .foregroundStyle(.secondary)
                            } else {
                                cells(entries, width: viewport.size.width)
                            }
                        }
                    }
                    if MadeiraDock.enabled && tab.shows(.steam) {
                        SteamGamesSection(search: search, layout: layout, sort: sort, width: viewport.size.width,
                                          part: steamFirst ? .notInstalled : .all, open: { selected = $0 })
                    }
                } else if !tab.shows(.other) {
                    EmptyView()
                } else if model.entries.filter({ $0.desktop != true && $0.listedInLibrary && $0.steamAppID == nil && $0.epicAppName == nil && $0.gogProductID == nil && $0.itchGameID == nil && $0.eaOfferID == nil && $0.amazonProductID == nil }).isEmpty {
                    ContentUnavailableView("Make yourself at home", systemImage: "gamecontroller", description: Text("Copy a game's folder into EmuPC › wine › drive_c with the Files app, then tap + and choose its .exe."))
                } else {
                    cells(entries, width: viewport.size.width)
                }
                // The account's GOG games (GOGGames.swift): installed ones open their
                // Game details page, the others their download sheet.
                if GOGLibrary.enabled && tab.shows(.gog) {
                    GOGGamesSection(search: search, layout: layout, width: viewport.size.width, open: { selected = $0 })
                }
                // The account's itch.io games (ItchGames.swift), the same way.
                if ItchLibrary.enabled && tab.shows(.itch) {
                    ItchGamesSection(search: search, layout: layout, width: viewport.size.width, open: { selected = $0 })
                }
                // The account's Epic Games games (EpicGames.swift): installed ones open their
                // Game details page, the others their download sheet.
                if EpicLibrary.enabled && tab.shows(.epic) {
                    EpicGamesSection(search: search, layout: layout, width: viewport.size.width, open: { selected = $0 })
                }
                // The account's EA app games (EAGames.swift): installed ones open their
                // Game details page, the others their download sheet.
                if EALibrary.enabled && tab.shows(.ea) {
                    EAGamesSection(search: search, layout: layout, width: viewport.size.width, open: { selected = $0 })
                }
                // The account's Amazon Games games (AmazonGames.swift), the same way.
                if AmazonLibrary.enabled && tab.shows(.amazon) {
                    AmazonGamesSection(search: search, layout: layout, width: viewport.size.width, open: { selected = $0 })
                }
                }
            }
            // Ambient light behind the grid cards, in the content's own space so it scrolls with them.
            .backgroundPreferenceValue(AmbientGlowKey.self) { AmbientGlowLayer(items: $0) }
            .padding(16).frame(maxWidth: 1100).frame(maxWidth: .infinity)
            // EmuPC: cards, list, sort, grouping and store tab changes move into place instead of jumping.
            .animation(UIAccessibility.isReduceMotionEnabled ? nil : .smooth(duration: 0.32), value: layout)
            .animation(UIAccessibility.isReduceMotionEnabled ? nil : .smooth(duration: 0.32), value: sort)
            .animation(UIAccessibility.isReduceMotionEnabled ? nil : .smooth(duration: 0.32), value: group)
            .animation(UIAccessibility.isReduceMotionEnabled ? nil : .smooth(duration: 0.32), value: storeTab)
        }
        .refreshable { await SteamGamesSection.refresh() }
        .onReceive(controller.commands) { command in
            guard tab == 0, selected == nil, !browser, !onboarding.presented else { return }
            let items = focusOrder
            let ids = [LibraryEntry.desktopID] + items.map(\.id)
            let index = ids.firstIndex(where: { $0 == focused }) ?? 0
            if command == "add" { browser = true }
            else if command == "accept" {
                if index == 0 { selected = model.entries.first(where: { $0.desktop == true }) ?? .desktopEntry }
                else { selected = items[index - 1] }
            }
            else if ["left", "right", "up", "down"].contains(command) {
                let delta = command == "left" || command == "up" ? -1 : 1
                withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .easeOut(duration: 0.18)) { focused = ids[(index + delta + ids.count) % ids.count] }
            }
        }
        .modifier(LibrarySheets(model: model, browser: $browser, selected: $selected, play: play, jit: jit))
        .onChange(of: scenePhase) { _, phase in if phase == .active { model.refreshFlag() } }
        .onAppear {
            if focused == nil { focused = LibraryEntry.desktopID }
            GlassSkin.shared.start()   // liquid metal on the navigation bar's glass pills
        }
        .onChange(of: focused) { _, id in
            if let id { withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .easeInOut(duration: 0.2)) { reader.scrollTo(id, anchor: .center) } }
        }
        }
        }
    }
    /// The Desktop button at the top of the page (both grids).
    private var desktopButton: some View {
        HStack {
            Button { selected = model.entries.first(where: { $0.desktop == true }) ?? .desktopEntry } label: {
                if liquidMetal.on {
                    // On the chrome's middle band (dark, or light in light mode), with a soft
                    // halo of the other tone for the moments a highlight passes under it.
                    let light = colorScheme == .light
                    Label("Desktop", systemImage: "desktopcomputer")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(light ? .black : .white)
                        .shadow(color: (light ? Color.white : .black).opacity(0.75), radius: 2.5)
                        .padding(.horizontal, 14).frame(minHeight: 44)
                        .background(LiquidMetalFill())
                        // ml1217: the fill does not hit-test, so without this only the
                        // glyphs took a tap (the plain fill's Capsule did).
                        .contentShape(Capsule())
                } else {
                    Label("Desktop", systemImage: "desktopcomputer")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16).frame(minHeight: 44)
                        .homeGlass()
                        .contentShape(Capsule())
                }
            }.buttonStyle(.plain)
                .animation(UIAccessibility.isReduceMotionEnabled ? nil : .easeInOut(duration: 0.4), value: liquidMetal.on)
                .id(LibraryEntry.desktopID)
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(focused == LibraryEntry.desktopID && controller.connected ? Color.cyan : .clear, lineWidth: 3))
            // ml2021: Valve's client in Big Picture, beside the Desktop, once Steam is installed in the prefix;
            // only in builds with MADEIRA_BIG_PICTURE_UI (LibraryEntry.bigPictureShown).
#if MADEIRA_BIG_PICTURE_UI
            if LibraryEntry.steamClientInstalled {
                Button { selected = model.entries.first(where: { $0.bigPicture == true }) ?? .bigPictureEntry } label: {
                    if liquidMetal.on {
                        let light = colorScheme == .light
                        Label("Big Picture", systemImage: "gamecontroller")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(light ? .black : .white)
                            .shadow(color: (light ? Color.white : .black).opacity(0.75), radius: 2.5)
                            .padding(.horizontal, 14).frame(minHeight: 44)
                            .background(LiquidMetalFill())
                            .contentShape(Capsule())
                    } else {
                        Label("Big Picture", systemImage: "gamecontroller")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 16).frame(minHeight: 44)
                            .homeGlass()
                            .contentShape(Capsule())
                    }
                }.buttonStyle(.plain)
                    .animation(UIAccessibility.isReduceMotionEnabled ? nil : .easeInOut(duration: 0.4), value: liquidMetal.on)
                    .id(LibraryEntry.bigPictureID)
                    .accessibilityHint("Steam's gamepad interface in the Wine desktop")
            }
#endif
        }
    }
    /// The zoomable page (LibraryGridPage.swift): the card layouts as one pinchable collection view, with the same sheets and rules as `library`.
    private var zoomableLibrary: some View {
        LibraryGridPage(search: search, sort: sort, group: group, layout: $layout, others: entries,
                        hideOthers: $hideOthers, focused: controller.connected ? focused : nil,
                        open: { selected = $0 },
                        desktop: { AnyView(VStack(alignment: .leading, spacing: 16) {
                            desktopButton; PhoneGamesRow()
                        }) },
                        hero: { AnyView(VStack(alignment: .leading, spacing: 18) {
                            // EmuPC: the last game played, edge to edge at the top (LibraryHome),
                            // then the title and search, moved off the art.
                            LibraryHome(width: UIScreen.main.bounds.width, play: play) { selected = $0 }
                            LibraryTitleSearchRow(search: $search)
                        }.padding(.bottom, 14)) })
        .onReceive(controller.commands) { command in
            guard tab == 0, selected == nil, !browser, !onboarding.presented else { return }
            let items = focusOrder
            let ids = [LibraryEntry.desktopID] + items.map(\.id)
            let index = ids.firstIndex(where: { $0 == focused }) ?? 0
            if command == "add" { browser = true }
            else if command == "accept" {
                if index == 0 { selected = model.entries.first(where: { $0.desktop == true }) ?? .desktopEntry }
                else { selected = items[index - 1] }
            }
            else if ["left", "right", "up", "down"].contains(command) {
                let delta = command == "left" || command == "up" ? -1 : 1
                withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .easeOut(duration: 0.18)) { focused = ids[(index + delta + ids.count) % ids.count] }
            }
        }
        .modifier(LibrarySheets(model: model, browser: $browser, selected: $selected, play: play, jit: jit))
        .onChange(of: scenePhase) { _, phase in if phase == .active { model.refreshFlag() } }
        .onAppear {
            if focused == nil { focused = LibraryEntry.desktopID }
            GlassSkin.shared.start()
        }
    }
    private func cells(_ items: [LibraryEntry], width viewportWidth: CGFloat) -> some View {
        LibraryCells(items: items, layout: layout, width: viewportWidth) { entry, list, dense in
            libraryItem(entry, list: list, dense: dense)
        }
    }
    private func libraryItem(_ entry: LibraryEntry, list: Bool, dense: Bool = false) -> some View {
        Button { selected = entry } label: {
            Group {
                if list && dense {
                    // One short row per game.
                    HStack(spacing: 10) {
                        LibraryArtwork(entry: entry).frame(width: 28, height: 42).clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        Text(entry.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Spacer(minLength: 6)
                        LibraryBadges(entry: entry).foregroundStyle(.secondary).fixedSize()
                    }.padding(.horizontal, 8).padding(.vertical, 5)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else if list {
                    HStack(spacing: 14) {
                        LibraryArtwork(entry: entry).frame(width: 48, height: 72).clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        VStack(alignment: .leading, spacing: 8) {
                            Text(entry.title).font(.headline).lineLimit(2); LibraryBadges(entry: entry).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    }.padding(10).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        LibraryArtwork(entry: entry).aspectRatio(2.0 / 3.0, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .modifier(LibraryCardArtworkPress { pressed, bounds in
                                AmbientGlowItem(id: "entry-\(entry.id)", seed: entry.id.hashValue, art: .library(entry), pressed: pressed, bounds: bounds)
                            })
                        Text(entry.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                        LibraryBadges(entry: entry).foregroundStyle(.secondary)
                    }.padding(4)
                }
            }.foregroundStyle(.primary)
        }.libraryCardButtonStyle(grid: !list)
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(focused == entry.id && controller.connected ? Color.accentColor : .clear, lineWidth: 2))
            .id(entry.id)
            .task(id: entry.id, priority: .utility) { await model.refreshMetadata(entry.id) }
    }
}

/// The library page's sheets (both grids): Add executable, and Game details, which
/// closes when a session, an error or a notice takes over.
private struct LibrarySheets: ViewModifier {
    @ObservedObject var model: LibraryModel
    @Binding var browser: Bool
    @Binding var selected: LibraryEntry?
    var play: (LibraryEntry) -> Void
    @ObservedObject var jit: JITCoordinator
    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $browser) {
                NavigationStack { ExecutableBrowser(folder: LibraryModel.drive) { entry in
                    // madeira-bcd: the page shows the entry as stored, with its recommended settings.
                    model.save(entry); browser = false; selected = model.entries.first { $0.id == entry.id } ?? entry
                } }
            }
            .sheet(item: $selected) { entry in
                // EmuPC: a simple game page first; its Advanced settings open the full details page.
                LibraryGamePage(entry: entry, play: { profile in
                    play(profile)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
                        if selected?.id == entry.id, model.startingJIT != entry.id { selected = nil }
                    }
                }, advanced: { entry in
                // The details page stays up until the session's starting screen takes over (or an error needs the library's alert).
                LibraryDetail(entry: entry, play: { profile in
                    play(profile)
                    // Not while Play is still enabling JIT: the session's start, an error, or
                    // JIT setup closes the page then.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
                        if selected?.id == entry.id, model.startingJIT != entry.id { selected = nil }
                    }
                })
                })
            }
            .onChange(of: model.current) { _, current in if current != nil { selected = nil } }
            .onChange(of: model.error) { _, error in if error != nil { selected = nil } }
            .onChange(of: model.restartNotice) { _, notice in if notice != nil { selected = nil } }
            .onChange(of: model.jitNotice) { _, notice in if notice != nil { selected = nil } }
            .onChange(of: model.cloudNotice) { _, notice in if notice != nil { selected = nil } }
            .onChange(of: jit.showSetup) { _, show in if show { selected = nil } }
            .onChange(of: model.showDetail) { _, id in
                guard let id else { return }
                model.showDetail = nil
                selected = model.entries.first { $0.id == id }
            }
    }
}

/// EmuPC: the page a game opens to: its art, Play, and what a player wants to know.
/// Everything technical is one tap away under Advanced settings (LibraryDetail).
struct LibraryGamePage<Advanced: View>: View {
    let entry: LibraryEntry
    var play: (LibraryEntry) -> Void
    @ViewBuilder var advanced: (LibraryEntry) -> Advanced
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var model = LibraryModel.shared
    @ObservedObject private var theme = ThemeSettings.shared
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @State private var showAdvanced = false
    @State private var appeared = false
    /// The page's own height: the sheet is that tall (a pop-up, not a full-screen page),
    /// and full height once Advanced settings opens.
    @State private var pageHeight: CGFloat = 0

    var body: some View {
        Group {
            if showAdvanced {
                advanced(entry).transition(.move(edge: .trailing))
            } else {
                page.transition(.move(edge: .leading))
            }
        }
        .presentationDetents(showAdvanced || pageHeight < 100 ? [.large] : [.height(pageHeight)])
    }

    private var source: String {
        entry.steamAppID != nil ? "Steam" : entry.gogID != nil ? "GOG" : entry.epicAppName != nil ? "Epic Games"
            : entry.eaOfferID != nil ? "EA" : entry.itchGameID != nil ? "itch.io" : "PC"
    }

    private var page: some View {
        let mods = ModLibrary.shared.mods(entry)
        let playtime = entry.steamAppID.flatMap { steam.playtime[$0]?.played }
        return ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                // The game's wide art, edge to edge, fading into the page; the cover over its edge.
                ZStack(alignment: .bottomLeading) {
                    // A fixed-size frame with the art inside it: a fill image as the frame itself
                    // made the page wider than the screen and pushed everything off its edge.
                    Color.clear.frame(height: 230).frame(maxWidth: .infinity)
                        .overlay {
                            if let id = entry.steamAppID {
                                AsyncImage(url: SteamCatalog.hero(id)) { $0.resizable().scaledToFill() } placeholder: { LibraryArtwork(entry: entry, backdrop: true) }
                            } else {
                                LibraryArtwork(entry: entry, backdrop: true)
                            }
                        }
                        .clipped()
                    .mask(LinearGradient(stops: [.init(color: .black, location: 0.6), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
                    HStack(alignment: .bottom, spacing: 16) {
                        LibraryArtwork(entry: entry)
                            .frame(width: 104, height: 156)
                            .background(Color(white: 0.15))
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .shadow(color: .black.opacity(0.35), radius: 12, y: 6)
                            .scaleEffect(appeared ? 1 : 0.9).opacity(appeared ? 1 : 0)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(source.uppercased()).font(.caption.weight(.heavy)).tracking(0.6).foregroundStyle(.secondary)
                            Text(entry.title).font(.title2.weight(.bold)).lineLimit(2).minimumScaleFactor(0.8)
                            if let played = entry.lastPlayed {
                                Text("Played \(played.formatted(.relative(presentation: .named)))").font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.bottom, 6)
                    }
                    .padding(.horizontal, 20)
                    .offset(y: 60)
                }
                .padding(.bottom, 60)

                Button {
                    UISound.shared.play(.launch)
                    play(entry)
                } label: {
                    HStack(spacing: 10) {
                        if model.startingJIT == entry.id { ProgressView().tint(.white); Text("Starting…") }
                        else { Image(systemName: "play.fill"); Text("Play") }
                    }
                    .font(.title3.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 34)
                }
                .modifier(EmuGlassButton(prominent: true)).tint(theme.accent.color)
                .controlSize(.large)
                .padding(.horizontal, 20)
                .sensoryFeedback(.impact(weight: .medium), trigger: model.startingJIT)

                HStack(spacing: 10) {
                    fact("Played", playtime ?? (entry.lastPlayed.map { $0.formatted(.relative(presentation: .named)) } ?? "Not yet"), "clock.fill")
                    fact("Size", entry.folderBytes.flatMap { $0 > 0 ? ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) : nil } ?? "—", "internaldrive.fill")
                    fact("Mods", mods.isEmpty ? "None" : "\(mods.filter(\.enabled).count) on", "puzzlepiece.extension.fill")
                }
                .padding(.horizontal, 20)

                VStack(spacing: 0) {
                    row("Advanced settings", "Graphics, compatibility, files and logs", "slider.horizontal.3", .gray) {
                        withAnimation(.snappy(duration: 0.3)) { showAdvanced = true }
                    }
                }
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .padding(.horizontal, 20)
            }
            .padding(.bottom, 30)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pageHeight = $0 }
        }
        .ignoresSafeArea(edges: .top)
        .background(Color(uiColor: .systemGroupedBackground))
        .overlay(alignment: .topTrailing) {
            Button { dismiss() } label: { Image(systemName: "xmark").font(.headline) }
                .modifier(EmuGlassButton(prominent: false))
                .padding(16)
                .accessibilityLabel("Close")
        }
        .presentationDragIndicator(.visible)
        .onAppear { withAnimation(.spring(response: 0.5, dampingFraction: 0.8).delay(0.05)) { appeared = true } }
    }

    private func fact(_ label: String, _ value: String, _ symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(label, systemImage: symbol).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(value).font(.headline).lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func row(_ title: String, _ subtitle: String, _ symbol: String, _ color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: symbol).font(.body.weight(.semibold)).foregroundStyle(.white)
                    .frame(width: 32, height: 32).background(color, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body.weight(.medium)).foregroundStyle(.primary)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct ExecutableBrowser: View {
    let folder: URL
    var select: (LibraryEntry) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var files: [URL] = []
    @State private var error: String?
    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            ForEach(files, id: \.path) { file in
                if file.hasDirectoryPath {
                    NavigationLink { ExecutableBrowser(folder: file, select: select) } label: { Label(file.lastPathComponent, systemImage: "folder") }
                } else {
                    Button { do { select(try LibraryModel.inspect(file)) } catch { self.error = error.localizedDescription } } label: {
                        Label(file.lastPathComponent, systemImage: file.pathExtension.lowercased() == "exe" ? "app.dashed" : "terminal")
                    }
                }
            }
            if files.isEmpty && error == nil { Text("No executables here. Copy files into Madeira/wine/drive_c using Files.").foregroundStyle(.secondary) }
        }.navigationTitle(folder.lastPathComponent)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        .task {
            do {
                // ml1163: .bat and .cmd files are listed too (they run through cmd.exe).
                files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)
                    // External drives are linked in as symlinks: list them as folders.
                    .map { url in
                        let isDir = (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                        return URL(fileURLWithPath: url.path, isDirectory: isDir == true)
                    }
                    .filter { ($0.hasDirectoryPath || LibraryModel.programExtensions.contains($0.pathExtension.lowercased())) && LibraryModel.relativeToDrive($0) != nil }
                    .sorted { if $0.hasDirectoryPath != $1.hasDirectoryPath { return $0.hasDirectoryPath }; return $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct LibraryPlayStyle: ButtonStyle {
    var pending: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.padding(.horizontal, 18).padding(.vertical, 10)
            .foregroundStyle(.white)
            .background(pending || configuration.isPressed ? Color(uiColor: .darkGray) : .accentColor,
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.955 : 1)
            .animation(.spring(response: 0.3, dampingFraction: 0.5), value: configuration.isPressed)
    }
}

struct LibraryDetail: View {
    @State internal var entry: LibraryEntry
    var play: (LibraryEntry) -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var model = LibraryModel.shared
    @State private var importCover = false
    /// Bumped when ResolutionChoices.screen changes (a foldable folds), so the Resolution picker rebuilds.
    @State private var screenRevision = 0
    /// madeira-bcd: this game's own switches as the fork stores them (reloadBCD).
    @State private var bcd = BCDGameValues()
    @State private var findCover = false
    @State private var remove = false
    /// madeira-bcd: Madeira's recommended settings for this game, nil for none
    /// (GameRecommendations.swift), and the question before Reset to Recommended.
    @State private var recommended: GameRecommendation?
    @State private var confirmReset = false
    @State private var leaving = false
    @State private var error: String?
    @State private var copiedLink = false
    @State private var addingShortcut = false
    /// Share Setup and Apply Shared Setup (GameSetupShare.swift).
    @State private var shareSetup = false
    @State private var askSetupSource = false
    @State private var importSetup = false
    @State private var setupToApply: GameSetupInbox.Pending?
    @State private var setupError: String?
    /// Where Play is on screen: the starting screen grows out of it (LaunchCurtain).
    @State private var playFrame: CGRect = .zero
    /// Settings › Sync engine, read when the details open: the fastsync switches
    /// below only apply while it is Fastsync.
    @State private var syncEngine = SyncEngine.current
    /// madeira-bcd: one storage for a game's own options -- where the fork keeps
    /// them and BCDLaunch exports them at every launch (library, Madeira Dock,
    /// Home Screen shortcuts): AVX, NVIDIA and Wine's C++ runtime in LibraryPrefs,
    /// the game's config lines in its GameProfiles.swift file. This page's
    /// controls read and write them; the entry fields upstream keeps for the
    /// same options (avx, reportNVIDIA, config) are moved into them once.
    private func reloadBCD() {
        bcd = BCDGameValues(windowsPath: entry.windowsPath)
        bcd.unityIL2CPP = BCDLaunch.isUnityIL2CPP(entry)
    }
    private func migrateEntryOptions() {
        let path = entry.windowsPath
        let file = GameProfile(windowsPath: path)
        var moved: [String] = []
        // Exact repeats an older build left in the game's file (EmuPC issue #9: the OpenGL
        // line seven times) go; the first copy stays where it was.
        do {
            var seen = Set<String>(), dropped = 0
            let lines = file.text.components(separatedBy: "\n").filter {
                let line = $0.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("env.") || line.hasPrefix("fex.") else { return true }
                if seen.insert(line).inserted { return true }
                dropped += 1; return false
            }
            if dropped > 0 {
                file.text = lines.joined(separator: "\n")
                LogStore.shared.log("[bcd] \(entry.title): removed \(dropped) repeated line(s) from the game's settings")
            }
        }
        if entry.avx == true { LibraryPrefs.setAVX(true, for: path); moved.append("avx") }
        if entry.reportNVIDIA == true { LibraryPrefs.setNvidia(true, for: path); moved.append("nvidia") }
        if let config = entry.config, !config.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // The entry's lines first, the file's after: a key both set keeps the file's value.
            // A line the file already holds is not added again, and lines earlier builds
            // wrote (OpenGLGames.oldTraces) leave the file: OpenGLGames.apply puts its line
            // back into entry.config after every move, which once stacked it up 7 times.
            let fileLines = file.text.components(separatedBy: "\n").filter { !OpenGLGames.oldTraces.contains($0.trimmingCharacters(in: .whitespaces)) }
            let have = Set(fileLines.map { $0.trimmingCharacters(in: .whitespaces) })
            let adding = config.components(separatedBy: "\n").filter {
                let line = $0.trimmingCharacters(in: .whitespaces)
                return !line.isEmpty && !have.contains(line) && !OpenGLGames.oldTraces.contains(line)
            }
            let kept = fileLines.joined(separator: "\n")
            let text = adding.isEmpty ? kept : adding.joined(separator: "\n") + "\n" + kept
            if text != file.text { file.text = text }
            moved.append("config")
        }
        guard !moved.isEmpty else { return }
        entry.avx = nil; entry.reportNVIDIA = nil; entry.config = nil
        model.save(entry)
        LogStore.shared.log("[bcd] \(entry.title): moved \(moved.joined(separator: ",")) into the game's own settings")
    }
    /// madeira-bcd: a game seen for the first time gets Madeira's recommended settings,
    /// which this page then shows (GameRecommendationsApply.swift).
    private func prepareRecommendation() {
        recommended = GameRecommendations.recommendation(for: entry)
        // A copy the library has not stored (a Steam game's first page) is a new entry.
        let isNew = !model.entries.contains { $0.id == entry.id }
        if GameRecommendations.prepare(&entry, new: isNew) { model.save(entry) }
    }
    /// Reset to Recommended: the recommendation's config and switches, written at once.
    private func resetToRecommended() {
        recommended = GameRecommendations.reset(&entry)
        model.save(entry)
        reloadBCD()
    }
    /// Apply Shared Setup: reads the setup, then shows what it holds before applying.
    private func readSetup(_ read: () throws -> GameSetup) {
        do { setupToApply = GameSetupInbox.Pending(setup: try read()) }
        catch { setupError = error.localizedDescription }
    }
    /// "None", or how many keys this game's own config sets.
    static func configSummary(_ config: String?) -> String {
        let count = MadeiraConfig.parse(config ?? "").count
        return count == 0 ? "None" : count == 1 ? "1 setting" : "\(count) settings"
    }
    private func start() {
        guard !leaving else { return }
        // A Steam game starts through Madeira Dock (ContentView.launchLibraryEntry)
        // once its files are complete and Dock can sign in; "The game" once its
        // program is chosen (no client or sign-in involved).
        // A GOG game starts once its files are complete (GOGLibrary).
        if let product = entry.gogProductID {
            if GOGLibrary.shared.downloads[product] != nil {
                error = L("This game's download has not finished. Resume it and wait for it to complete before playing."); return
            }
            if GOGLibrary.shared.installed[product] == nil {
                error = L("This GOG game is no longer installed. Install it again from the GOG section."); return
            }
        }
        // An itch.io game starts once its files are complete (ItchLibrary).
        if let game = entry.itchGameID {
            if ItchLibrary.shared.downloads[game] != nil {
                error = L("This game's download has not finished. Resume it and wait for it to complete before playing."); return
            }
            if ItchLibrary.shared.installed[game] == nil {
                error = L("This itch.io game is no longer installed. Install it again from the itch.io section."); return
            }
        }
        // An EA game starts once its files are complete and the account is signed in
        // (EALibrary.prepareLaunch gets its licence and the EA app's environment).
        if let offer = entry.eaOfferID {
            if EALibrary.shared.downloads[offer] != nil {
                error = "This game's download has not finished. Resume it and wait for it to complete before playing."; return
            }
            if EALibrary.shared.installed[offer] == nil {
                error = "This EA game is no longer installed. Install it again from the EA app section."; return
            }
            if !EALibrary.shared.signedIn {
                error = "Sign in to EA in Settings › EA app first. An EA game needs the sign-in to get its licence and start."; return
            }
        }
        // An Epic game starts once its files are complete (EpicLibrary).
        if let app = entry.epicAppName {
            if EpicLibrary.shared.downloads[app] != nil {
                error = L("This game's download has not finished. Resume it and wait for it to complete before playing."); return
            }
            if EpicLibrary.shared.installed[app] == nil {
                error = L("Epic Games no longer lists this game as installed. Install it again from the Epic Games section."); return
            }
        }
        // An Amazon game starts once its files are complete (AmazonLibrary).
        if let product = entry.amazonProductID {
            if AmazonLibrary.shared.downloads[product] != nil {
                error = L("This game's download has not finished. Resume it and wait for it to complete before playing."); return
            }
            if AmazonLibrary.shared.installed[product] == nil {
                error = "This Amazon game is no longer installed. Install it again from the Amazon Games section."; return
            }
        }
        if let appID = entry.steamAppID {
            if SteamOwnedLibrary.shared.downloads[appID] != nil {
                error = L("This game's update has not finished. Resume it and wait for it to complete before playing."); return
            }
            let installed = SteamGamesModel.shared.games.first { $0.id == appID }?.installed ?? false
            if entry.startsSteamGameDirectly {
                if let blocker = SteamDirectStart.blocker(installed: installed, program: entry.steamProgram) { error = blocker; return }
            } else if let blocker = SteamGamesRules.blocker(installed: installed, client: MadeiraDock.clientInstalled, signedIn: SteamSignIn.isSignedIn) {
                error = blocker; return
            }
        }
        leaving = true
        let steamCover = entry.coverFile == nil ? entry.steamAppID : nil
        LaunchCurtain.shared.begin(from: playFrame, appID: steamCover, artwork: steamCover.flatMap { id in
            SteamGamesRules.artwork(appID: id) { SteamOwnedLibrary.shared.game($0) }.first
        })
        model.prepare(entry)
        let profile = entry
        // Give the pressed state a display turn before saving and handing off.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            model.save(profile); play(profile)
        }
    }
    /// A Steam game without a chosen cover shows Steam's store artwork.
    @ViewBuilder private func artwork(backdrop: Bool) -> some View {
        if let appID = entry.steamAppID, entry.coverFile == nil {
            SteamGameArtwork(appID: appID)
        } else {
            LibraryArtwork(entry: entry, backdrop: backdrop)
        }
    }
    /// The pages the details page links to (iOS Settings style), each with its own Form.
    enum Page: Hashable {
        case display, controls, launch, compatibility, steam, cloud, achievements, gog, itch, library, iniFiles, advanced
        /// EmuPC: the game's mods (GameMods.swift).
        case mods
        var title: String {
            switch self {
            case .display: return "Display"
            case .controls: return "Controls"
            case .launch: return "Launch"
            case .compatibility: return "Compatibility"
            case .steam: return "Steam"
            case .cloud: return "Steam Cloud"
            case .workshop: return "Steam Workshop"
            case .gog: return "GOG"
            case .itch: return "itch.io"
            case .achievements: return "Achievements"
            case .library: return "Library details"
            case .iniFiles: return "Settings files"
            case .mods: return "Mods"
            case .advanced: return "Advanced"
            }
        }
        var symbol: String {
            switch self {
            case .display: return "display"
            case .controls: return "gamecontroller"
            case .launch: return "terminal"
            case .compatibility: return "cpu"
            case .steam: return "shippingbox"
            case .cloud: return "icloud"
            case .workshop: return "square.stack.3d.up"
            case .gog: return "bag"
            case .itch: return "bag"
            case .achievements: return "trophy"
            case .library: return "info.circle"
            case .iniFiles: return "doc.text"
            case .mods: return "puzzlepiece.extension"
            case .advanced: return "wrench.and.screwdriver"
            }
        }
        /// A Steam game's Steam Workshop items (SteamWorkshop.swift).
        case workshop
    }
    @State private var path: [Page] = []
    /// The rows of the details page, in groups. The Desktop entry has no launch options
    /// or library details; a Steam game has its Steam pages.
    private var pageGroups: [[Page]] {
        let launch = entry.usesLaunchOptions || entry.desktop != true
        let steam: [Page] = entry.steamAppID == nil ? (entry.gogProductID != nil ? [.gog] : entry.itchGameID != nil ? [.itch] : [])
            : (SteamOwnedLibrary.cloudEnabled ? [.steam, .cloud, .achievements] : [.steam, .achievements])
                + (SteamOwnedLibrary.workshopEnabled && Self.showsWorkshop(entry.steamAppID) ? [.workshop] : [])
        let tuning: [Page] = launch ? [.display, .controls, .launch, .compatibility] : [.display, .controls, .compatibility]
        let more: [Page] = entry.desktop == true ? [.advanced] : [.library, .mods, .iniFiles, .advanced]
        return [tuning, steam, more].filter { !$0.isEmpty }
    }
    /// Steam Workshop is offered unless Steam says the game has none
    /// (SteamOwnedGame.workshop; unknown in older caches).
    @MainActor private static func showsWorkshop(_ appID: Int?) -> Bool {
        guard let appID else { return false }
        return SteamOwnedLibrary.shared.game(appID)?.workshop != false
    }
    /// The value a page's row shows, when one setting sums it up.
    private func summary(_ page: Page) -> String? {
        switch page {
        case .display: return entry.metalFXUpscale.map { "\(entry.launchResolution) · MetalFX \($0 == 2 ? "2" : "1.5")×" } ?? entry.launchResolution
        case .controls: return entry.controllerMode == "keys" ? "Keyboard and mouse" : entry.controllerMode == "dinput" ? "XInput and DirectInput" : entry.controllerMode == "hid" ? "PlayStation controller (HID)" : nil
        case .launch: return entry.usesLaunchOptions ? (entry.runsInDesktop ? L("Wine desktop") : L("Directly")) : nil
        case .steam: return entry.startsSteamGameDirectly ? "The game" : "Madeira Dock"
        case .advanced: return Self.configSummary(bcd.configText)   // madeira-bcd: the game's own config file
        case .iniFiles:
            let count = GameIniFiles.files(entry.windowsPath).count
            return count == 0 ? nil : count == 1 ? "1 file" : "\(count) files"
        case .mods:
            let mods = GameMods.list(entry)
            let on = mods.filter(\.enabled).count
            return mods.isEmpty ? nil : "\(on) on"
        default: return nil
        }
    }

    @ViewBuilder private func page(_ page: Page) -> some View {
        Form {
            switch page {
            case .display: displayPage
            case .controls: controlsPage
            case .launch: launchPage
            case .compatibility: compatibilityPage
            case .steam: steamPage
            case .cloud: if let appID = entry.steamAppID { SteamCloudSection(appID: appID) }
            case .workshop:
                if let appID = entry.steamAppID, appID > 0, appID <= Int(UInt32.max) {
                    SteamWorkshopSections(appID: UInt32(appID), title: entry.title)
                }
            case .gog: GOGEntrySection(entry: $entry) { leaving = true; dismiss() }
            case .itch: ItchEntrySection(entry: $entry) { leaving = true; dismiss() }
            case .achievements: if let appID = entry.steamAppID { SteamAchievementsSection(appID: appID) }
            case .library: libraryPage
            case .iniFiles: GameIniFilesSection(windowsPath: entry.windowsPath, gameFolder: iniGameFolder)
            case .mods: GameModsSection(entry: entry)
            case .advanced: advancedPage
            }
        }
        .navigationTitle(page.title).navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private var displayPage: some View {
        Section {
            // The Windows screen the game renders for (and the Desktop's size).
            // ml1172: this device's choices (ResolutionChoices), grouped.
            let groups = ResolutionChoices.groups()
            let metalFX = ResolutionChoices.metalFX(in: groups)
            Picker("Resolution", selection: $entry.resolution) {
                // Foldables: on a foldable, the default that follows the screen the game starts on.
                if ResolutionChoices.severalScreens || entry.resolution == ResolutionChoices.screenToken {
                    Text("Default for this screen (\(ResolutionChoices.resolve(ResolutionChoices.screenToken).replacingOccurrences(of: "x", with: "×")))")
                        .tag(ResolutionChoices.screenToken)
                }
                if entry.resolution == ResolutionChoices.screen720Token {
                    Text("720 lines on this screen (\(ResolutionChoices.resolve(ResolutionChoices.screen720Token).replacingOccurrences(of: "x", with: "×")))")
                        .tag(ResolutionChoices.screen720Token)
                }
                ForEach(groups, id: \.title) { group in
                    Section(group.title) {
                        ForEach(group.choices, id: \.value) { Text($0.label).tag($0.value) }
                    }
                }
                // The screen's shape at 480 lines, which MetalFX 1.5× brings to 720.
                if let shape = metalFX, entry.metalFXUpscale == 1.5 || entry.resolution == shape.value {
                    Text(shape.label).tag(shape.value)
                }
                // A size none of them has, so the picker never shows a blank choice.
                if entry.resolution != metalFX?.value, let saved = ResolutionChoices.extra(entry.resolution, in: groups, note: "saved") {
                    Text(saved.label).tag(entry.resolution)
                }
            }
            .id(screenRevision)
            .onReceive(NotificationCenter.default.publisher(for: ResolutionChoices.screenChanged).receive(on: RunLoop.main)) { _ in
                screenRevision &+= 1
            }
            Picker("Aspect & scaling", selection: Binding(get: { entry.displayMode.rawValue }, set: { entry.display = $0 })) {
                ForEach(DisplayMode.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
            }
            // Every setting here is the Desktop's too: its programs present through
            // the same path, and its launch applies them like a game's
            // (applyEnvironment, gameConfigText). check-frontend holds the parity.
            // EmuPC: resolution and MetalFX together (GameTuning.swift).
            Picker("Graphics preset", selection: Binding(get: { GraphicsPreset.current(entry)?.rawValue ?? "custom" },
                                                         set: { GraphicsPreset(rawValue: $0)?.apply(to: &entry) })) {
                ForEach(GraphicsPreset.allCases) { Text($0.label).tag($0.rawValue) }
                if GraphicsPreset.current(entry) == nil { Text("Custom").tag("custom") }
            }
            if UnrealFix.isUnreal(entry) {
                Toggle("DirectX 11 (Unreal Engine)", isOn: Binding(get: { UnrealFix.enabled(entry) }, set: { _ in UnrealFix.toggle(&entry) }))
            }
            Picker("MetalFX upscaling", selection: $entry.metalFXUpscale) {
                Text("Off").tag(Double?.none)
                Text("1.5×").tag(Double?.some(1.5))
                Text("2×").tag(Double?.some(2))
            }
            Toggle("Frame generation (experimental)", isOn: Binding(get: { entry.frameGeneration ?? false }, set: { entry.frameGeneration = $0 ? true : nil }))
            if entry.frameGeneration == true {
                Text("Adds a generated frame between real ones. More latency; the FPS limit is ignored.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: { Text("Display") } footer: {
            Text("MetalFX renders at the resolution above and upscales it (Direct3D 11 and 12).")
        }
    }

    @ViewBuilder private var controlsPage: some View {
        Section("On screen") {
            if GamepadInput.keyboardMouseAvailable {
                ControllerModeChoice(mode: $entry.controllerMode)
                if entry.controllerMode == "dinput" {
                    Text("For older games that read the pad through DirectInput.").font(.caption).foregroundStyle(.secondary)
                }
                if entry.controllerMode == "hid" {
                    Text("A PlayStation pad reaches the game as a DualSense it reads directly, for games that miss it as an Xbox pad (many Unity games). Other pads stay on XInput. Applies at the next launch.").font(.caption).foregroundStyle(.secondary)
                }
                if entry.controllerMode == "keys" {
                    Text("The pad acts as keyboard and mouse. Change keys in Controller binds.").font(.caption).foregroundStyle(.secondary)
                    NavigationLink("Controller binds") {
                        Form { ControllerBindsPage(binds: $entry.controllerBinds, mouseVertical: $entry.padMouseVertical) }
                            .navigationTitle("Controller binds")
                            .toolbar {
                                Button("Reset") { entry.controllerBinds = nil; entry.padMouseVertical = nil }
                                    .disabled(entry.controllerBinds == nil && entry.padMouseVertical == nil)
                            }
                    }
                }
            }
            if GamepadInput.enabled {
                NavigationLink("Gyro aim & turbo") {
                    Form { PadAssistPage(settings: $entry.padAssist) }
                        .navigationTitle("Gyro aim & turbo")
                        .toolbar { Button("Reset") { entry.padAssist = nil }.disabled(entry.padAssist == nil) }
                }
            }
            LabeledContent("Control opacity") {
                Slider(value: Binding(get: { entry.controlOpacity ?? 0.7 }, set: { entry.controlOpacity = $0 }), in: 0.15...1)
            }
            LabeledContent("Control size") {
                Slider(value: Binding(get: { entry.controlSize ?? 1 }, set: { entry.controlSize = $0 }), in: 0.5...2)
            }
            Text("Edit buttons from the in-game menu.").font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var launchPage: some View {
        // ml1163: how the program starts. Not for the Desktop entry, nor for a Steam
        // game started through Madeira Dock, whose desktop and command are Dock's:
        // there these choices would do nothing.
        if entry.usesLaunchOptions {
            Section {
                Picker("Start", selection: Binding(get: { entry.runsInDesktop ? "desktop" : "direct" }, set: {
                    entry.launchMode = $0 == "desktop" ? "desktop" : nil
                })) {
                    Text("Directly").tag("direct")
                    Text("In the Wine desktop").tag("desktop")
                }
                TextField("Working folder (default: the program's folder)", text: Binding(get: { entry.workingDirectory ?? "" }, set: {
                    entry.workingDirectory = $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0
                })).autocorrectionDisabled().textInputAutocapitalization(.never).font(.body.monospaced())
                Toggle("Start Windows services first", isOn: Binding(get: { entry.startServices == true }, set: {
                    entry.startServices = $0 ? true : nil
                }))
            } header: { Text("Launch") } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("The working folder is a C:\\ path. Services are for launchers that need them.")
                    if !entry.runsInDesktop && (entry.isBatch || entry.startServices == true) {
                        // Wine stops with its first process (the ml1163 open risk).
                        Text("A batch file that exits closes the game. Start it in the Wine desktop.")
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
        // A Steam game starts with Steam's own launch option through Madeira Dock.
        if entry.desktop != true {
            Section {
                TextField("Launch arguments", text: $entry.arguments.plainLaunchArguments, axis: .vertical)
                    .font(.body.monospaced()).lineLimit(1...4)
                    .autocorrectionDisabled().textInputAutocapitalization(.never).smartPunctuationOff()
                LaunchFlagChips(arguments: $entry.arguments)
                // What the next start runs (ml1163: in the Wine desktop, a batch file or
                // the services batch, what starts the program).
                Text(entry.commandPreview)
                    .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            } header: { Text("Launch arguments") } footer: {
                Text(entry.steamAppID == nil ? L("Passed on every start. Above: the full command.") : L("Steam adds these to the selected launch option on every start."))
            }
        }
        ButtonLayoutGameSection(layout: $entry.buttonLayout)   // EmuPC (GameTuning.swift)
    }

    @ViewBuilder private var compatibilityPage: some View {
        Section {
            Picker(selection: $entry.x87Precision) {
                Text("Automatic").tag(LibraryEntry.X87Precision.automatic)
                Text("Reduced (faster)").tag(LibraryEntry.X87Precision.reduced)
                Text("Full (accurate)").tag(LibraryEntry.X87Precision.full)
            } label: {
                compatLabel(L("x87 precision"), L("Automatic is fast for 32-bit games and accurate for 64-bit ones. Full can halve a 32-bit game's frame rate."))
            }
            // EmuPC: FEX without x86 memory ordering for this game (applyEnvironment).
            Toggle(isOn: Binding(get: { entry.fastCPU ?? false }, set: { entry.fastCPU = $0 ? true : nil })) {
                compatLabel("Fast CPU mode", "Faster in CPU-bound games; can crash")
            }
            Toggle(isOn: Binding(get: { entry.largeReservations ?? false }, set: { entry.largeReservations = $0 ? true : nil })) {
                compatLabel(L("Large memory reservations"), L("For requests of 64 GB or more. Backs up to 16 GB by default."))
            }
            // Only x64 programs can load it, and only a build that carries Mesa has it.
            if entry.bits != 32, OpenGLGames.hasMesa {
                Toggle(isOn: Binding(get: { entry.newerOpenGL ?? false }, set: { entry.newerOpenGL = $0 ? true : nil })) {
                    compatLabel(L("Newer OpenGL (experimental)"), L("OpenGL 3.3 and later, for games that report an unsupported OpenGL version or stay black"))
                }
            }
            // madeira-bcd: AVX, NVIDIA and Wine's C++ runtime are LibraryPrefs, which
            // BCDLaunch exports at every launch (reloadBCD / migrateEntryOptions).
            Toggle(isOn: Binding(get: { bcd.avx }, set: { on in bcd.avx = on; LibraryPrefs.setAVX(on, for: entry.windowsPath) })) {
                compatLabel(L("AVX and AVX2"), L("For games that quit with c000001d"))
            }
            // Exported for this game only when chosen (applyEnvironment).
            Picker("CPU cores reported", selection: Binding(get: { entry.cpuCount ?? 0 }, set: { entry.cpuCount = $0 == 0 ? nil : $0 })) {
                Text("Automatic").tag(0)
                ForEach([1, 2, 4, 6], id: \.self) { Text("\($0)").tag($0) }
            }
            // Hidden: an old build's switch the D3D9 path no longer needs. A game that has a limit still exports it, and
            // keeps the picker so it can go back to Application default.
            if entry.anisotropyLimit != nil {
                Picker("D3D9 anisotropic filtering", selection: Binding(get: { entry.anisotropyLimit ?? 0 }, set: { entry.anisotropyLimit = $0 == 0 ? nil : $0 })) {
                    Text("Application default").tag(0)
                    ForEach([1, 2, 4, 8], id: \.self) { Text("Up to \($0)×").tag($0) }
                }
            }
            // GPUCards.swift: a chosen card replaces the two NVIDIA switches below.
            Picker(selection: Binding(get: { bcd.gpuCard }, set: { id in bcd.gpuCard = id; LibraryPrefs.setGPUCard(id, for: entry.windowsPath) })) {
                Text("Automatic").tag("")
                ForEach(GPUCards.all, id: \.id) { Text($0.title).tag($0.id) }
            } label: {
                compatLabel("Graphics card the game sees", "For games that refuse this GPU or only run on cards they know")
            }
            Group {
                Toggle(isOn: Binding(get: { bcd.nvidia }, set: { on in bcd.nvidia = on; LibraryPrefs.setNvidia(on, for: entry.windowsPath) })) {
                    compatLabel("Report an NVIDIA GPU", "For \"no graphics card\" errors")
                }
                Toggle(isOn: Binding(get: { bcd.olderNvidia }, set: { on in bcd.olderNvidia = on; LibraryPrefs.setOlderNvidia(on, for: entry.windowsPath) })) {
                    compatLabel("Older NVIDIA card (Direct3D 9)", "For older games that crash with this GPU, like Fallout 3 and New Vegas")
                }
            }
            .disabled(GPUCards.card(bcd.gpuCard) != nil)
            Toggle(isOn: Binding(get: { bcd.wineVCRT }, set: { on in bcd.wineVCRT = on; LibraryPrefs.setWineVCRT(on, for: entry.windowsPath) })) {
                compatLabel(L("Wine's C++ runtime"), L("Instead of the game's msvcp/vcruntime"))
            }
            // Japanese locale (LibraryPrefs.japanese, BCDLaunch.applyExtras, WineProcessBridge.m).
            Toggle(isOn: Binding(get: { bcd.japanese }, set: { on in bcd.japanese = on; LibraryPrefs.setJapanese(on, for: entry.windowsPath) })) {
                compatLabel(L("Japanese locale"), L("For Japanese games and visual novels whose text shows as squares or gibberish, or that do not start"))
            }
            // madeira-bcd: MADEIRA_REAL_SUSPEND for this game (BCDLaunch.realSuspend).
            Picker(selection: Binding(get: { bcd.realSuspend.map { $0 ? 1 : 2 } ?? 0 },
                                      set: { v in bcd.realSuspend = v == 0 ? nil : v == 1; LibraryPrefs.setRealSuspend(bcd.realSuspend, for: entry.windowsPath) })) {
                Text("Automatic").tag(0)
                Text("On").tag(1)
                Text("Off").tag(2)
            } label: {
                compatLabel(L("Pause threads fully"), L("For Unity games that crash while loading, like Megabonk. Can make other games freeze"))
            }
            // Fastsync-only switches: shown for every game, usable only while
            // Settings › Sync engine is Fastsync.
            Group {
                Toggle("Fast synchronization", isOn: Binding(get: { entry.fastSync ?? true }, set: { entry.fastSync = $0 }))
                Toggle("Fast semaphore waits (experimental)",
                       isOn: Binding(get: { entry.semaphoreFastPath ?? false }, set: { entry.semaphoreFastPath = $0 }))
            }
            .disabled(syncEngine != .fastsync)
            if syncEngine != .fastsync {
                Text("Choose Fastsync in Settings › Memory & sync to use these.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: { Text("Compatibility & performance") } footer: {
            Text("Applies at the next launch.")
        }
    }
    private func compatLabel(_ title: String, _ note: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(note).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var steamPage: some View {
        // A Steam game's start, update, repair and Uninstall (SteamGames.swift).
        if entry.steamAppID != nil {
            SteamEntrySection(entry: $entry) { leaving = true; dismiss() }
            Section {
                Text(entry.launchWindowsPath).font(.caption.monospaced()).textSelection(.enabled)
                if entry.startsSteamGameDirectly, !entry.launchArguments.isEmpty {
                    Text(entry.launchArguments).font(.caption.monospaced()).textSelection(.enabled)
                }
            } header: { Text("Executable") }
            if model.entries.contains(where: { $0.id == entry.id }) { GameMoveSection(entry: $entry) }
        }
    }

    @ViewBuilder private var libraryPage: some View {
        if entry.desktop != true { Section("Library details") {
            TextField("Title", text: $entry.title)
            Button("Find on Steam", systemImage: "magnifyingglass") { findCover = true }
            Button("Choose cover image", systemImage: "photo") { importCover = true }
            if entry.coverFile != nil { Button((entry.steamAppID ?? entry.steamID) != nil ? L("Use Steam artwork") : L("Remove cover image")) { entry.coverFile = nil } }
        } }
        // A link that starts this game from a Home Screen icon (SavesAndShortcuts.swift).
        if entry.desktop != true {
            Section {
                Button {
                    addingShortcut = true
                    Task {
                        await GameIcons.ensure(entry)
                        addingShortcut = false
                        if let url = URL(string: "shortcuts://") { await UIApplication.shared.open(url) }
                    }
                } label: {
                    HStack {
                        Label("Add to Home Screen", systemImage: "plus.app")
                        if addingShortcut { Spacer(); ProgressView() }
                    }
                }
                .disabled(addingShortcut)
                Button {
                    UIPasteboard.general.string = ShortcutRouter.link(for: entry.windowsPath)
                    copiedLink = true
                } label: {
                    Label(copiedLink ? L("Link copied") : L("Copy Home Screen shortcut link"),
                          systemImage: copiedLink ? "checkmark" : "link")
                }
            } header: { Text("Home Screen") } footer: {
                Text("Opens Shortcuts. Make a new shortcut with EmuPC's Open Game action and pick \(entry.title) (or use the ready-made \"Play \(entry.title) in EmuPC\" under EmuPC). Then Share › Add to Home Screen, tap the icon › Choose File › EmuPC › Icons › \(GameIcons.url(forTitle: entry.title).lastPathComponent).")
            }
        }
        if entry.steamAppID == nil && entry.desktop != true {
            Section("Executable") { Text(entry.windowsPath).font(.caption.monospaced()).textSelection(.enabled) }
            if model.entries.contains(where: { $0.id == entry.id }) { GameMoveSection(entry: $entry) }
        }
        // EmuPC: every game can be deleted, its files with it when Madeira
        // installed them (GameDeletion).
        if entry.id != LibraryEntry.desktopID {
            Section { Button("Delete game", role: .destructive) { remove = true } } footer: {
                Text(GameDeletion.shared.summary(entry))
            }
        }
        if let error { Section { Text(error).foregroundStyle(.red) } }
    }

    /// The game's folder under drive_c, where Settings files looks for .ini files.
    private var iniGameFolder: String {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: LibraryModel.drive.appendingPathComponent(entry.relativePath).path, isDirectory: &isDirectory)
        return GameIniFiles.gameFolder(relativePath: entry.relativePath, isDirectory: exists && isDirectory.boolValue)
    }

    @ViewBuilder private var advancedPage: some View {
        AutoFitGameSection(entry: entry) {
            if let saved = model.entries.first(where: { $0.id == entry.id }) { entry = saved }
            reloadBCD()
        }
        Section {
            Toggle("Live logs", isOn: $entry.liveLogs)
            // madeira-bcd: this game's config is its own GameProfiles.swift file
            // (Application Support/GameConfigs/<hash>.cfg), the file every launch of
            // the game exports as MADEIRA_CFG_GAME. Lines an entry saved in upstream's
            // `config` field are moved into it when the page opens (migrateEntryOptions).
            NavigationLink {
                LibraryGameConfigEditor(text: Binding(get: { bcd.configText }, set: { text in
                    bcd.configText = text
                    GameProfile(windowsPath: entry.windowsPath).text = text
                }))
                .onDisappear { reloadBCD() }
            } label: {
                LabeledContent("This game's config", value: Self.configSummary(bcd.configText))
            }
        } header: { Text("Advanced") } footer: {
            Text("Per-game madeira.cfg lines; they override the global file.")
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                Section {
                    HStack(spacing: 20) {
                        artwork(backdrop: false).frame(width: 120, height: 180).clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        VStack(alignment: .leading, spacing: 12) {
                            Text(entry.title).font(.title2.bold())
                            LibraryBadges(entry: entry)
                            if let appID = entry.steamAppID, let summary = SteamOwnedLibrary.shared.playtime[appID]?.summary {
                                Text(summary).font(.subheadline).foregroundStyle(.secondary)
                            } else if let played = entry.lastPlayed {
                                Text("Last played \(played.formatted(.relative(presentation: .named)))").font(.subheadline).foregroundStyle(.secondary)
                            }
                            // A game Valve's client starts (Madeira Dock): can it start without a connection?
                            if DockOffline.enabled, let appID = entry.steamAppID, !entry.startsSteamGameDirectly {
                                DockOfflineMark(appID: appID)
                            }
                            Button(action: start) {
                                HStack(spacing: 10) {
                                    // Enabling JIT can take seconds with nothing else on screen.
                                    if model.startingJIT == entry.id {
                                        ProgressView().tint(.white)
                                        Text("Starting JIT").fontWeight(.semibold)
                                    } else {
                                        Image(systemName: "play.fill"); Text("Play").fontWeight(.semibold)
                                    }
                                }.frame(minWidth: 100, minHeight: 30)
                            }
                            .buttonStyle(LibraryPlayStyle(pending: leaving)).disabled(leaving)
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { playFrame = $0 }
                        }
                    }.padding(.vertical, 24)
                        .listRowBackground(
                            artwork(backdrop: true).blur(radius: 4)
                                .overlay(Color(uiColor: .secondarySystemGroupedBackground).opacity(0.48))
                                .overlay(alignment: .bottom) {
                                    LinearGradient(colors: [.clear, Color(uiColor: .secondarySystemGroupedBackground)], startPoint: .top, endPoint: .bottom).frame(height: 70)
                                }.clipped()
                        )
                }
                // A Play error sits under Play.
                if let error { Section { Text(error).foregroundStyle(.red) } }
                // A running update blocks Play: its progress shows here too.
                if let appID = entry.steamAppID, let download = SteamOwnedLibrary.shared.downloads[appID] {
                    Section { SteamDownloadStatus(download: download) }
                }
                if let appName = entry.epicAppName {
                    EpicEntrySection(entry: $entry) { leaving = true; dismiss() }
                    EpicCloudSection(appName: appName)
                }
                if entry.eaOfferID != nil {
                    EAEntrySection(entry: $entry) { leaving = true; dismiss() }
                }
                if entry.amazonProductID != nil {
                    AmazonEntrySection(entry: $entry) { leaving = true; dismiss() }
                }
                Section {
                    FPSChoice(mode: $entry.fpsMode)
                    Toggle("Performance overlay", isOn: $entry.performance)
                    Toggle("Touch controls", isOn: $entry.touchControls)
                }
                ForEach(Array(pageGroups.enumerated()), id: \.offset) { _, group in
                    Section {
                        ForEach(group, id: \.self) { item in
                            NavigationLink(value: item) {
                                if let value = summary(item) {
                                    LabeledContent { Text(value).lineLimit(1) } label: { Label(item.title, systemImage: item.symbol) }
                                } else {
                                    Label(item.title, systemImage: item.symbol)
                                }
                            }
                        }
                    }
                }
                // EmuPC: how the game runs for other players, and Report how it runs (GameReports.swift).
                if entry.desktop != true { GameReportsSection(entry: entry) }
                // EmuPC: setups other players shared for this game (CommunitySetups.swift).
                if entry.desktop != true {
                    CommunitySetupsSection(entry: entry) { shared in readSetup { try GameSetup(text: shared.setup) } }
                }
                // madeira-bcd: always last, for every entry, the Desktop too (GameRecommendationsApply.swift).
                Section {
                    Button("Share Setup", systemImage: "square.and.arrow.up") { model.save(entry); shareSetup = true }
                    Button("Apply Shared Setup", systemImage: "square.and.arrow.down") { askSetupSource = true }
                        .confirmationDialog("Apply a shared setup", isPresented: $askSetupSource, titleVisibility: .visible) {
                            Button("Choose a File") { importSetup = true }
                            Button("Paste from Clipboard") { readSetup { try GameSetup(text: UIPasteboard.general.string ?? "") } }
                        }
                    Button("Copy Settings", systemImage: "doc.on.doc") {
                        let configText = entry.config ?? ""
                        UIPasteboard.general.string = configText.isEmpty ? "# Default configuration" : configText
                    }
                    // ClaudeHelp.swift: the fixes guide, the logs and this game's config to a chat.
                    ClaudeHelpButton(entry: entry)
                    Button("Reset to Recommended", systemImage: "arrow.counterclockwise") { confirmReset = true }
                        .confirmationDialog(GameRecommendations.question(recommended, desktop: entry.desktop == true),
                                            isPresented: $confirmReset, titleVisibility: .visible) {
                            Button("Reset", role: .destructive) { resetToRecommended() }
                        }
                } footer: {
                    Text(GameRecommendations.note(recommended, desktop: entry.desktop == true))
                }
                .fileImporter(isPresented: $importSetup,
                              allowedContentTypes: [GameSetup.contentType, .json, .plainText, .data]) { result in
                    readSetup { try GameSetup.read(file: try result.get()) }
                }
            }
            .navigationTitle("Game details").navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: Page.self) { item in page(item) }
            .toolbarBackground(.regularMaterial, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { model.save(entry); dismiss() } } }
            .task {
                if entry.graphicsAPI == nil, entry.desktop != true, let url = try? LibraryModel.executable(entry.relativePath) { entry.graphicsAPI = LibraryModel.graphicsImports(url) }
            }
            // Play's checks read the installed games and Dock's client state, which the
            // Steam page refreshed when it was on this page.
            .onAppear { if entry.steamAppID != nil { MadeiraDockModel.shared.refresh(); SteamGamesModel.shared.refresh() } }
            // madeira-bcd: the game's own switches and config file, and its recommended settings.
            .onAppear {
                migrateEntryOptions()
                prepareRecommendation()
                reloadBCD()
            }
        }
        .sheet(isPresented: $shareSetup) { GameSetupShareSheet(entry: entry) }
        .sheet(item: $setupToApply) { pending in
            GameSetupApplySheet(setup: pending.setup, gameTitle: entry.title,
                                otherGame: pending.setup.match(steamAppID: entry.steamAppID, program: GameSetup.programName(entry)) == 0) { controls, ini in
                do {
                    try pending.setup.apply(to: &entry, controls: controls, iniFiles: ini)
                    model.save(entry)
                    reloadBCD()
                } catch {
                    setupError = "This setup could not be applied: \(error.localizedDescription)"
                }
            }
        }
        .alert("Shared setup", isPresented: Binding(get: { setupError != nil }, set: { if !$0 { setupError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(setupError ?? "") }
        .sheet(isPresented: $findCover) { SteamSearchView(query: entry.title) { match in entry.steamID = match.id; entry.title = match.name; entry.coverFile = nil } }
        .fileImporter(isPresented: $importCover, allowedContentTypes: [.image]) { result in
            do {
                let url = try result.get(); let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                let attrs = try url.resourceValues(forKeys: [.fileSizeKey])
                guard (attrs.fileSize ?? Int.max) <= 20_000_000 else { throw LibraryError.message(L("Choose an image smaller than 20 MB.")) }
                let data = try Data(contentsOf: url)
                guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 1200, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary),
                      let jpeg = UIImage(cgImage: thumbnail).jpegData(compressionQuality: 0.85) else { throw LibraryError.message(L("This image could not be opened.")) }
                let dir = LibraryModel.documents.appendingPathComponent("madeira-art", isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let name = entry.id.uuidString + ".jpg"; try jpeg.write(to: dir.appendingPathComponent(name), options: .atomic)
                LibraryCoverCache.Source.coverFileChanged(named: name); entry.coverFile = name
            } catch { self.error = error.localizedDescription }
        }
        .confirmationDialog("Delete \(entry.title)?", isPresented: $remove, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { leaving = true; GameDeletion.shared.delete(entry); dismiss() }
        } message: { Text(GameDeletion.shared.summary(entry)) }
        .onDisappear { if !leaving { model.save(entry) } }
        .onReceive(LibraryController.shared.commands) { command in
            guard !leaving, !findCover, !importCover, !remove, !confirmReset else { return }
            if command == "back" {
                if path.isEmpty { model.save(entry); dismiss() } else { path.removeLast() }
            }
            if command == "accept", path.isEmpty { start() }
        }
    }
}

/// madeira-bcd: a game's own options as the fork stores them (LibraryDetail):
/// LibraryPrefs' switches and the GameProfiles.swift file's lines.
struct BCDGameValues {
    var avx = false, nvidia = false, olderNvidia = false, wineVCRT = false, japanese = false
    var gpuCard = ""
    var realSuspend: Bool? = nil, unityIL2CPP = false
    var configText = ""
    init() {}
    init(windowsPath: String) {
        avx = LibraryPrefs.avx(windowsPath)
        nvidia = LibraryPrefs.nvidia(windowsPath)
        olderNvidia = LibraryPrefs.olderNvidia(windowsPath)
        gpuCard = LibraryPrefs.gpuCard(windowsPath) ?? ""
        wineVCRT = LibraryPrefs.wineVCRT(windowsPath)
        japanese = LibraryPrefs.japanese(windowsPath)
        realSuspend = LibraryPrefs.realSuspend(windowsPath)
        configText = GameProfile(windowsPath: windowsPath).text
    }
}

/// Game details › This game's config: the game's own lines in madeira.cfg's
/// syntax, applied at its next start. madeira-bcd: LibraryDetail binds it to the
/// game's GameProfiles.swift file (Application Support/GameConfigs), which every
/// launch exports as MADEIRA_CFG_GAME (BCDLaunch, MadeiraConfig.applyGame).
struct LibraryGameConfigEditor: View {
    @Binding var text: String
    var body: some View {
        Form {
            Section {
                TextEditor(text: $text)
                    .font(.caption.monospaced()).frame(minHeight: 260)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
            } footer: {
                Text("One key = value per line, as in madeira.cfg; lines starting with # are comments. Examples: fence-chain = 6, dxmt = d3d11.mipClampBC=1, env.FEX_MULTIBLOCK = 1.")
            }
        }
        .navigationTitle("This game's config").navigationBarTitleDisplayMode(.inline)
    }
}

/// Game details › Find on Steam: searches the public store by title; choosing
/// a result gives the entry that app's name and store artwork.
struct SteamSearchView: View {
    @State internal var query: String
    var select: (SteamMatch) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var results: [SteamMatch] = []
    @State private var error: String?
    @State private var loading = false
    @State private var submitted = ""
    var body: some View {
        NavigationStack {
            List {
                if loading { ProgressView("Searching Steam…") }
                if let error { Text(error).foregroundStyle(.secondary) }
                ForEach(results) { match in
                    Button { select(match); dismiss() } label: {
                        HStack {
                            AsyncImage(url: URL(string: match.tiny_image ?? "")) { $0.resizable().scaledToFit() } placeholder: { Image(systemName: "gamecontroller") }.frame(width: 70, height: 40)
                            Text(match.name).foregroundStyle(.primary)
                        }
                    }
                }
            }.navigationTitle("Find on Steam")
            .searchable(text: $query, prompt: "Title").onSubmit(of: .search) { submitted = query }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear { submitted = query }
            .task(id: submitted) {
                guard !submitted.trimmingCharacters(in: .whitespaces).isEmpty else { return }
                loading = true; error = nil
                do { let found = try await SteamCatalog.search(submitted); try Task.checkCancellation(); results = found; if found.isEmpty { error = L("No matches. Try a different title.") } }
                catch is CancellationError { return }
                catch { self.error = error.localizedDescription }
                loading = false
            }
        }
    }
}

/// Keyboard-and-mouse mode: one row per controller input with a menu of what it
/// does, saved to the game. Used as a page of the Session menu (live: the driver
/// takes each change at once) and as a sheet from Game details. Rows the player
/// has not changed show the layout's or the template's action and are not stored.
struct ControllerBindsPage: View {
    @Binding var binds: [String: ControlAction]?
    /// Vertical speed of the right-stick mouse, 1 = as horizontal; nil = 1.
    @Binding var mouseVertical: Double?
    /// The active layout's own bindings, so an unchanged row shows what really
    /// happens in this session; Game details passes none.
    var controls: [TouchControl] = []

    private static let groups: [(String, [String])] = [
        ("Sticks", ["LS", "RS"]),
        ("Face", ["A", "B", "X", "Y"]),
        ("Bumpers & triggers", ["LB", "RB", "LT", "RT"]),
        ("D-pad", ["D↑", "D↓", "D←", "D→"]),
        ("System", ["Menu", "View", "L3", "R3"]),
    ]

    var body: some View {
        ForEach(Self.groups, id: \.0) { group in
            Section(group.0) {
                ForEach(group.1, id: \.self) { name in row(name) }
            }
        }
        if effective("RS").stickKeys == nil {
            Section("Right stick as mouse") {
                LabeledContent("Vertical speed") {
                    HStack {
                        Slider(value: Binding(get: { mouseVertical ?? 1 }, set: { mouseVertical = abs($0 - 1) < 0.01 ? nil : $0 }), in: 0.25...1.5, step: 0.05)
                        Text("\(Int(((mouseVertical ?? 1) * 100).rounded()))%").font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
                    }
                }
                Text("Relative to horizontal. Games scale the camera's pitch and yaw differently from a mouse; lower this if the view climbs faster than it turns.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        Section {
            Button("Reset all to defaults", role: .destructive) { reset() }
                .disabled(!changed)
            Text("Defaults: left stick WASD, right stick mouse, RT and LT click, D-pad arrows, A Space, B Ctrl, X E, Y R, LB Q, RB F, L3 Shift, R3 C, Start Esc, Select Tab. A touch control's own controller binding (control editor) applies when a row is at its default.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// Anything to reset: a bound row or a vertical speed other than 1.
    var changed: Bool { !(binds ?? [:]).isEmpty || mouseVertical != nil }
    func reset() { binds = nil; mouseVertical = nil }

    /// What the input does in this session: the table's entry, else the layout's, else the template's.
    private func effective(_ name: String) -> ControlAction {
        let fromLayout = PadBindings.build(controls: controls)
        return binds?[name] ?? (name == "LS" ? fromLayout.leftStick : name == "RS" ? fromLayout.rightStick : fromLayout.buttons[name] ?? .none)
    }

    private func row(_ name: String) -> some View {
        let effective = effective(name)
        let changed = binds?[name] != nil
        return LabeledContent(PadBindings.displayName(name)) {
            Menu {
                if name == "LS" || name == "RS" {
                    pick(name, name == "RS" ? "Mouse" : "Nothing", .none)
                    pick(name, "WASD", .joystickWASD)
                    pick(name, "Arrow keys", .joystickArrows)
                } else {
                    pick(name, "Left click", .mouseLeft)
                    pick(name, "Right click", .mouseRight)
                    Menu("Letters") { ForEach(0x41...0x5A, id: \.self) { vk in pick(name, String(UnicodeScalar(UInt8(vk))), .key(Int32(vk))) } }
                    Menu("Numbers") { ForEach(0x30...0x39, id: \.self) { vk in pick(name, String(UnicodeScalar(UInt8(vk))), .key(Int32(vk))) } }
                    Menu("Function keys") { ForEach(0...11, id: \.self) { i in pick(name, "F\(i + 1)", .key(Int32(0x70 + i))) } }
                    Menu("Modifiers & editing") {
                        pick(name, "Escape", .key(0x1B)); pick(name, "Tab", .key(0x09)); pick(name, "Shift", .key(0x10))
                        pick(name, "Ctrl", .key(0x11)); pick(name, "Alt", .key(0x12)); pick(name, "Space", .key(0x20))
                        pick(name, "Enter", .key(0x0D)); pick(name, "Backspace", .key(0x08)); pick(name, "Caps Lock", .key(0x14))
                    }
                    Menu("Navigation") {
                        pick(name, "↑", .key(0x26)); pick(name, "↓", .key(0x28)); pick(name, "←", .key(0x25)); pick(name, "→", .key(0x27))
                        pick(name, "Insert", .key(0x2D)); pick(name, "Delete", .key(0x2E)); pick(name, "Home", .key(0x24))
                        pick(name, "End", .key(0x23)); pick(name, "Page Up", .key(0x21)); pick(name, "Page Down", .key(0x22))
                    }
                    Menu("Symbols") {
                        pick(name, "-", .key(0xBD)); pick(name, "=", .key(0xBB)); pick(name, "[", .key(0xDB)); pick(name, "]", .key(0xDD))
                        pick(name, "\\", .key(0xDC)); pick(name, ";", .key(0xBA)); pick(name, "'", .key(0xDE)); pick(name, ",", .key(0xBC))
                        pick(name, ".", .key(0xBE)); pick(name, "/", .key(0xBF)); pick(name, "`", .key(0xC0))
                    }
                    Menu("Numpad") {
                        ForEach(0...9, id: \.self) { i in pick(name, "Numpad \(i)", .key(Int32(0x60 + i))) }
                        pick(name, "Numpad *", .key(0x6A)); pick(name, "Numpad +", .key(0x6B)); pick(name, "Numpad −", .key(0x6D))
                        pick(name, "Numpad .", .key(0x6E)); pick(name, "Numpad /", .key(0x6F))
                    }
                    pick(name, "Show keyboard", .keyboardToggle)
                    pick(name, "Nothing", .none)
                }
                if changed {
                    Divider()
                    Button("Default") { binds?[name] = nil; if binds?.isEmpty == true { binds = nil } }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(Self.describe(effective, input: name))
                        .foregroundStyle(changed ? .primary : .secondary)
                    Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func pick(_ name: String, _ title: String, _ action: ControlAction) -> some View {
        Button(title) {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            var table = binds ?? [:]
            table[name] = action
            binds = table
        }
    }

    /// Row text for an action, in the words the menu uses.
    static func describe(_ action: ControlAction, input: String) -> String {
        switch action {
        case .none:            return input == "RS" ? "Mouse" : "Nothing"
        case .mouseLeft:       return "Left click"
        case .mouseRight:      return "Right click"
        case .joystickWASD:    return "WASD"
        case .joystickArrows:  return "Arrow keys"
        case .keyboardToggle:  return "Show keyboard"
        case .pad(let n):      return n
        case .key(let vk):     return keyName(vk)
        }
    }
    static func keyName(_ vk: Int32) -> String {
        switch vk {
        case 0x20: return "Space"
        case 0x0D: return "Enter"
        case 0x09: return "Tab"
        case 0x1B: return "Escape"
        case 0x10: return "Shift"
        case 0x11: return "Ctrl"
        case 0x12: return "Alt"
        case 0x08: return "Backspace"
        case 0x14: return "Caps Lock"
        case 0x2D: return "Insert"
        case 0x2E: return "Delete"
        case 0x24: return "Home"
        case 0x23: return "End"
        case 0x21: return "Page Up"
        case 0x22: return "Page Down"
        case 0x70...0x7B: return "F\(vk - 0x6F)"
        case 0x60...0x69: return "Numpad \(vk - 0x60)"
        case 0x6A: return "Numpad *"
        case 0x6B: return "Numpad +"
        case 0x6D: return "Numpad −"
        case 0x6E: return "Numpad ."
        case 0x6F: return "Numpad /"
        default:   return ControlAction.keyLabel(vk)
        }
    }
}

/// Game details: whether a Steam game that Valve's client starts (Madeira Dock)
/// can start without a connection (DockOffline.Mark). Steam's offline sign-in
/// belongs to the account: once Valve's client has reported that it can sign the
/// account in offline, every installed game can start that way, and the client
/// answers the license question from the list it cached. Only a game whose
/// per-user program Steam prepares on its first start still needs that one start
/// online. Tapping the line explains it; an offline start is always Steam's
/// decision at that moment.
struct DockOfflineMark: View {
    let appID: Int
    @State private var explain = false
    /// The game's install record lists per-user executables (read once; it scans the library).
    @State private var preparedOnline = false
    var body: some View {
        let mark = DockOffline.mark(appID, preparedOnline: preparedOnline)
        let ready: Bool = { if case .ready = mark { return true } else { return false } }()
        Button { explain = true } label: {
            // Not a Label: inside a Form row a Label takes the list's wide icon column,
            // which leaves the text far from its symbol.
            HStack(spacing: 5) {
                Image(systemName: ready ? "checkmark.circle.fill" : "wifi.exclamationmark")
                Text(Self.line(mark))
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(ready ? Color.green : Color.secondary)
        }
        .buttonStyle(.plain)
        .task { preparedOnline = MadeiraDock.games(drive: MadeiraDock.drive).first { $0.id == appID }?.customExecutables ?? false }
        .alert(ready ? L("Can be played offline") : L("Not ready for offline play yet"), isPresented: $explain) {
            Button("OK", role: .cancel) {}
        } message: { Text(Self.explanation(mark)) }
    }
    static func line(_ mark: DockOffline.Mark) -> String {
        switch mark {
        case .ready: return L("Can be played offline")
        case .needsFirstStart: return L("Start once online to play offline")
        case .needsOnline: return L("Start a game online to play offline")
        }
    }
    static func explanation(_ mark: DockOffline.Mark) -> String {
        switch mark {
        case .ready(let saved):
            return "Steam signed in online on this device on \(saved.formatted(date: .abbreviated, time: .omitted)) and can now sign this account in without a connection. With no internet, EmuPC asks Steam to start the game offline; Steam checks its saved sign-in and its saved list of your licenses each time. Its offline sign-in expires after a while, so start a game online now and then. A game that needs its own servers still needs them."
        case .needsFirstStart:
            return "Steam can sign this account in offline, but it prepares this game's program for your account the first time it starts, and that needs a connection. Start this game once while you are online."
        case .needsOnline:
            return "Steam has not saved an offline sign-in on this device yet. Start any Steam game once while you are online; after that, installed games can start without a connection."
        }
    }
}

/// Game details and the Session menu: how a physical controller reaches the game.
struct ControllerModeChoice: View {
    @Binding var mode: String?
    var body: some View {
        LabeledContent("Controller") {
            Picker("Controller", selection: Binding(get: { mode ?? "" }, set: { mode = $0.isEmpty ? nil : $0 })) {
                Text("Game's own support").tag("")
                Text("XInput and DirectInput").tag("dinput")
                Text("PlayStation controller (HID)").tag("hid")
                Text("Keyboard and mouse").tag("keys")
            }.pickerStyle(.menu).labelsHidden()
        }
    }
}

/// Game details › Launch arguments: one chip per common flag, highlighted when
/// the arguments contain it; a tap adds or removes it. -dx9 to -dx12 exclude each
/// other, as do -windowed and -fullscreen. Quoted arguments are kept whole.
struct LaunchFlagChips: View {
    @Binding var arguments: String
    static let flags = ["-dx11", "-dx12", "-dx10", "-dx9", "-windowed", "-fullscreen", "-nosplash", "-ansimalloc"]

    /// The arguments split at unquoted spaces and tabs, quotes kept.
    static func tokens(_ text: String) -> [String] {
        var out: [String] = [], current = "", quoted = false
        for character in text {
            if character == "\"" { quoted.toggle() }
            if !quoted && (character == " " || character == "\t") {
                if !current.isEmpty { out.append(current); current = "" }
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { out.append(current) }
        return out
    }
    static func contains(_ text: String, _ flag: String) -> Bool {
        tokens(text).contains { $0.caseInsensitiveCompare(flag) == .orderedSame }
    }
    static func toggled(_ text: String, _ flag: String) -> String {
        var parts = tokens(text)
        if contains(text, flag) {
            parts.removeAll { $0.caseInsensitiveCompare(flag) == .orderedSame }
        } else {
            let renderers = ["-dx9", "-dx10", "-dx11", "-dx12"]
            if renderers.contains(flag) { parts.removeAll { renderers.contains($0.lowercased()) } }
            if flag == "-windowed" { parts.removeAll { $0.lowercased() == "-fullscreen" } }
            if flag == "-fullscreen" { parts.removeAll { $0.lowercased() == "-windowed" } }
            parts.append(flag)
        }
        return parts.joined(separator: " ")
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Self.flags, id: \.self) { flag in
                    let on = Self.contains(arguments, flag)
                    Button(flag) { arguments = Self.toggled(arguments, flag) }
                        .buttonStyle(.bordered).tint(on ? Color.accentColor : Color.gray)
                        .font(.caption.monospaced())
                        .accessibilityValue(on ? L("On") : L("Off"))
                }
            }
        }
    }
}

struct FPSChoice: View {
    @Binding var mode: Int
    var body: some View {
        HStack { Text("FPS limit"); Spacer(); Picker("FPS limit", selection: $mode) {
            // 30 needs DXMT's 30 FPS cap (ProMotionIntent.has30Cap); a saved 30 stays selectable.
            if ProMotionIntent.has30Cap || mode == 3 { Text("30 FPS").tag(3) }
            // 40 needs DXMT's 40 FPS cap and a 120 Hz panel (ProMotionIntent.has40Cap).
            if ProMotionIntent.has40Cap || mode == 4 { Text("40 FPS").tag(4) }
            Text("60 FPS").tag(1); Text("Display maximum").tag(0); Text("Uncapped").tag(2)
        }.labelsHidden().pickerStyle(.menu) }
    }
}

/// Holding the display at its maximum refresh rate in the 60 FPS limit
/// (madeira.cfg env.MADEIRA_PROMOTE = 1, off by default; see ProMotionIntent).
/// Applies from the next session start or FPS limit change.
struct DisplayRateSettings: View {
    @State private var hold = ProMotionIntent.holdMaximum

    var body: some View {
        Section {
            Toggle("Hold the display at its maximum rate", isOn: Binding(get: { hold }, set: { on in
                hold = on
                MadeiraConfig.set("env.MADEIRA_PROMOTE", on ? "1" : nil)
                LogStore.shared.log("[runtime-settings] promote=\(on ? 1 : 0)")
            }))
        } header: { Text("Display") } footer: {
            Text("Off by default. On a 120 Hz display, keeps the panel at 120 Hz during a game's 60 FPS limit so a frame that misses one refresh waits 8 ms instead of 17 ms. Uses more power.")
        }
    }
}

/// One row of Settings › Credits: a person, their GitHub account and what they did.
struct MadeiraCredit: View {
    let name: String
    let handle: String
    let role: String
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(name).font(.body.weight(.semibold))
                if let url = URL(string: "https://github.com/\(handle)") {
                    Link("@\(handle)", destination: url).font(.subheadline)
                }
            }
            Text(role).font(.subheadline).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// Settings › Memory & sync: the JIT pool (madeira.cfg pool), the video memory
/// budget (vram-mb), the file-backed swap tier (swap-mb, off by default, and
/// env.MADEIRA_SWAP_COVERAGE, which allocations it backs) and the in-process sync
/// engine (SyncEngine: fastsync by default, madsync or Wine's own). All are read when Madeira starts,
/// so changes apply after a restart. "All settings" opens every other option.
/// MADEIRA_RUNTIME_SETTINGS=0 hides this section.
/// A sheet opened from Settings; LibraryView presents it from the Form itself.
enum SettingsSheet: String, Identifiable {
    case allSettings, steamSignIn, gogSignIn, epicSignIn, eaSignIn, amazonSignIn, dock, steamFriends
    var id: String { rawValue }
}

/// The in-process synchronisation engine, one per session. Fastsync is the default:
/// madeira.cfg with neither inproc-sync nor env.MADEIRA_FASTSYNC, for which the app
/// exports MADEIRA_FASTSYNC=auto (WineProcessBridge.m). Madsync is inproc-sync = 1;
/// Wine standard sync is inproc-sync = 0 without a fastsync value, as it was written
/// while madsync was the default. Mirrors madeira_cfg_sync_engine (build/madeira_cfg.h).
/// Wine reads both once per app run, and never runs fastsync while madsync is on.
enum SyncEngine: String, CaseIterable, Identifiable {
    case madsync, fastsync, wine
    var id: String { rawValue }
    var label: String {
        switch self {
        case .madsync: return "Madsync"
        case .fastsync: return L("Fastsync (default)")
        case .wine: return L("Wine standard sync")
        }
    }
    /// The MADEIRA_FASTSYNC values Wine treats as "fastsync on" (sync.c, event.c).
    static let fastsyncValues: Set<String> = ["1", "on", "yes", "auto", "cells"]
    static var current: SyncEngine {
        let inproc = MadeiraConfig.get("inproc-sync")
        if inproc != nil && MadeiraConfig.bool("inproc-sync", default: false) { return .madsync }
        if let fast = MadeiraConfig.get("env.MADEIRA_FASTSYNC") { return fastsyncValues.contains(fast) ? .fastsync : .wine }
        return inproc == nil ? .fastsync : .wine
    }
    static func apply(_ engine: SyncEngine) {
        switch engine {
        case .madsync: MadeiraConfig.set("inproc-sync", "1"); MadeiraConfig.set("env.MADEIRA_FASTSYNC", nil)
        case .fastsync: MadeiraConfig.set("inproc-sync", nil); MadeiraConfig.set("env.MADEIRA_FASTSYNC", nil)
        case .wine: MadeiraConfig.set("inproc-sync", "0"); MadeiraConfig.set("env.MADEIRA_FASTSYNC", nil)
        }
    }
}

/// Runs the extension memory experiment (MemoryHostTest.m): whether memory
/// created by the MadeiraMemoryHost extension stays off Madeira's footprint.
/// Results in Documents/memhost-test.txt and the log.
struct MemoryHostTestRow: View {
    @State private var running = false
    @State private var last = ""
    var body: some View {
        Button {
            running = true
            last = "Starting…"
            MadeiraMemoryHostTest({ line in
                LogStore.shared.log("[memhost] \(line)")
                DispatchQueue.main.async { last = line }
            }, {
                DispatchQueue.main.async { running = false }
            })
        } label: {
            Label(running ? "Testing extension memory…" : "Test extension memory", systemImage: "memorychip")
        }
        .disabled(running)
        if !last.isEmpty {
            Text(last).font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct RuntimeMemorySyncSettings: View {
    /// Opens a Settings sheet (LibraryView owns the presentation).
    var open: (SettingsSheet) -> Void = { _ in }
    /// Bumped when a Settings sheet closes, so the rows re-read madeira.cfg.
    var refresh = 0
    /// The keys this section and Settings › Graphics own; All settings and the Settings
    /// search leave them out.
    static let featuredKeys: Set<String> = Set(["pool", "vram-mb", "swap-mb", "env.MADEIRA_SWAP_COVERAGE", "donor-pool-mb", "swap-wow64",
                                                "inproc-sync", "env.MADEIRA_FASTSYNC", "eco"]).union(GraphicsSettings.featuredKeys)
    // ml1241: 256 (the launch's lower bound) for the pool, 512 and 1024 for video memory
    // (winemetal accepts vram-mb >= 256), at the user's request.
    static let poolChoices = [0, 256, 512, 640, 768, 1024, 1152]          // 0 = the standard 896 MB
    static let vramChoices = [0, 512, 1024, 1536, 2048, 3072, 4096, 4352, 4608, 5120, 6144]   // 0 = automatic
    static let swapChoices = [0, 1024, 2048, 3072, 4096]
    static let donorPoolChoices = [0, 2048, 4096, 6144]   // ml1150: the donor pool, 512 MB regions
    /// The stored value "" (no key) and "classic" are the same rules, unless
    /// madeira.cfg has swap-mode = 2 (then no key means broad, ml1257).
    static let coverageChoices: [(String, String)] = [
        ("", L("Large allocations (8 MB+)")), ("blocks", L("All allocations of 1 MB+")), ("wide", L("1 MB+ and overflow")),
        ("broad", L("Whole reservations 4 MB+ (broad)")),
    ]
    @State private var poolMB = Self.intKey("pool")
    @State private var vramMB = Self.intKey("vram-mb")
    @State private var swapMB = Self.intKey("swap-mb")
    @State private var donorPoolMB = Self.intKey("donor-pool-mb")
    @State private var coverage = Self.currentCoverage()
    @State private var wow64 = MadeiraConfig.get("swap-wow64") ?? ""
    static let wow64Choices: [(String, String)] = [
        ("", "Donor RAM only"), ("1", "Donor RAM, then the swap file"), ("2", "Never tiered (RAM only)"),
    ]
    @State private var engine = SyncEngine.current
    @State private var eco = MadeiraConfig.bool("eco", default: false)
    @State private var changed = false

    /// The configured value in MB, shown as itself even when it is not one of the choices.
    static func intKey(_ key: String) -> Int { Int(MadeiraConfig.get(key) ?? "") ?? 0 }
    static func currentCoverage() -> String {
        let v = (MadeiraConfig.get("env.MADEIRA_SWAP_COVERAGE") ?? "").lowercased()
        if v.isEmpty { return swapModeBroad ? "broad" : "" }
        return v == "classic" ? "" : v
    }
    /// ml1257: madeira.cfg swap-mode = 2 selects broad coverage when
    /// env.MADEIRA_SWAP_COVERAGE is unset (virtual_ios.c ios_swap_config).
    static var swapModeBroad: Bool { (Int(MadeiraConfig.get("swap-mode") ?? "") ?? 1) >= 2 }
    static func gb(_ mb: Int) -> String {
        String(format: "%g GB", Double(mb) / 1024)   // 1.5, 4, 4.25 ...
    }

    private func mbPicker(_ title: String, key: String, value: Binding<Int>, choices: [Int],
                          zero: String, label: @escaping (Int) -> String) -> some View {
        Picker(title, selection: Binding(get: { value.wrappedValue }, set: { mb in
            value.wrappedValue = mb; changed = true
            MadeiraConfig.set(key, mb > 0 ? String(mb) : nil)
            LogStore.shared.log("[runtime-settings] \(key)=\(mb)")
        })) {
            ForEach(choices, id: \.self) { mb in Text(mb == 0 ? zero : label(mb)).tag(mb) }
            if !choices.contains(value.wrappedValue) { Text("\(value.wrappedValue) MB").tag(value.wrappedValue) }
        }
    }

    var body: some View {
        Section {
            mbPicker(L("JIT pool"), key: "pool", value: $poolMB, choices: Self.poolChoices,
                     zero: L("Default (896 MB)"), label: { "\($0) MB" })
            mbPicker(L("Video memory"), key: "vram-mb", value: $vramMB, choices: Self.vramChoices,
                     zero: L("Automatic"), label: Self.gb)
            mbPicker(L("Swap tier"), key: "swap-mb", value: $swapMB, choices: Self.swapChoices,
                     zero: L("Off"), label: Self.gb)
            Picker("Swap coverage", selection: Binding(get: { coverage }, set: { mode in
                coverage = mode; changed = true
                // With swap-mode = 2 no key means broad, so classic is written out.
                MadeiraConfig.set("env.MADEIRA_SWAP_COVERAGE", mode.isEmpty ? (Self.swapModeBroad ? "classic" : nil) : mode)
                LogStore.shared.log("[runtime-settings] swap-coverage=\(mode.isEmpty ? "classic" : mode)")
            })) {
                ForEach(Self.coverageChoices, id: \.0) { Text($0.1).tag($0.0) }
                if !Self.coverageChoices.contains(where: { $0.0 == coverage }) { Text(coverage).tag(coverage) }
            }
            .disabled(swapMB == 0)
            mbPicker("Donor pool", key: "donor-pool-mb", value: $donorPoolMB, choices: Self.donorPoolChoices,
                     zero: "Off", label: Self.gb)
                .disabled(swapMB == 0)
            // ml2021: a 32-bit program's memory takes donor RAM but never the swap file unless asked
            // (madeira.cfg swap-wow64, virtual_ios.c ios_swap_wow64_policy).
            Picker("32-bit programs", selection: Binding(get: { wow64 }, set: { choice in
                wow64 = choice; changed = true
                MadeiraConfig.set("swap-wow64", choice.isEmpty ? nil : choice)
                LogStore.shared.log("[runtime-settings] swap-wow64=\(choice.isEmpty ? "donor" : choice)")
            })) {
                ForEach(Self.wow64Choices, id: \.0) { Text($0.1).tag($0.0) }
                if !Self.wow64Choices.contains(where: { $0.0 == wow64 }) { Text(wow64).tag(wow64) }
            }
            .disabled(swapMB == 0)
            Picker("Sync engine", selection: Binding(get: { engine }, set: { choice in
                engine = choice; changed = true
                SyncEngine.apply(choice)
                LogStore.shared.log("[runtime-settings] sync-engine=\(choice.rawValue)")
            })) {
                ForEach(SyncEngine.allCases) { Text($0.label).tag($0) }
            }
            Toggle("Eco mode", isOn: Binding(get: { eco }, set: { on in
                eco = on; changed = true
                MadeiraConfig.set("eco", on ? "1" : nil)
                LogStore.shared.log("[runtime-settings] eco=\(on ? 1 : 0)")
            }))
            Button { open(.allSettings) } label: {
                Label("All settings (\(ConfigCatalog.generated.count - Self.featuredKeys.count) more)", systemImage: "slider.horizontal.3")
            }
            MemoryHostTestRow()
        } header: { Text("Memory & sync") } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("JIT pool is the memory reserved at launch for translated x86 code (256 to 1152 MB; below 512 MB, large games can run out of room for it).")
                Text("Video memory is how much graphics memory games are told they have. Automatic sizes it from the memory free at launch. Too high can get EmuPC closed for using too much memory; too low makes games keep reloading textures.")
                Text("Swap tier moves game data to a file on this device's storage when memory runs short, up to the chosen size, at some speed cost. Coverage decides which allocations it moves: large ones only (8 MB and up, the default), every allocation of 1 MB and up, or those plus allocations that overflow the game's address range. Broad backs every new reservation of 4 MB and up (madeira.cfg swap-min-mb moves the floor) as it is made, so the small commits games make inside it are covered too, and the swap tier size limits the storage it uses. Wider coverage saves more memory but can slow a game down.")
                Text("Donor pool gives the swap tier RAM that does not count against EmuPC's memory limit: memory donated by EmuPC's helper extension, which creates it, hands it over and exits, used before the swap file while the phone has memory to spare. It stops taking more when iOS reports memory pressure. Experimental; needs the swap tier on.")
                Text("Sync engine: Fastsync (the default) handles events and semaphores in-process; its per-game options are in each game's details. Madsync is the older in-process engine. Wine standard sync uses neither. Only one engine runs at a time.")
                Text("Eco mode starts every game with its threads at a low priority, which saves power but makes games run slower. Off by default. It is meant for loading screens: Eco mode in the in-game menu turns it on and off while a game runs.")
                if changed { Text("Restart EmuPC (close it from the app switcher) for these changes to apply.").foregroundStyle(.orange) }
            }
        }
        .onChange(of: refresh) { _, _ in
            poolMB = Self.intKey("pool"); vramMB = Self.intKey("vram-mb"); swapMB = Self.intKey("swap-mb"); donorPoolMB = Self.intKey("donor-pool-mb")
            coverage = Self.currentCoverage(); wow64 = MadeiraConfig.get("swap-wow64") ?? ""; engine = SyncEngine.current
            eco = MadeiraConfig.bool("eco", default: false)
        }
    }
}

struct LibraryPointerSettings: View {
    @ObservedObject private var input = InputSettings.shared
    /// Absolute, Relative or Touch; `touchMode` and `relative` stay mutually exclusive.
    private var mode: Binding<String> {
        Binding(get: { input.touchMode ? "touch" : (input.relative ? "relative" : "absolute") }, set: { value in
            input.touchMode = value == "touch"; input.relative = value == "relative"
            fputs("[frontend-pointer] mode=\(value)\n", stderr)
        })
    }
    var body: some View {
        Picker("Pointer mode", selection: mode) {
            Text("Absolute").tag("absolute"); Text("Relative").tag("relative"); Text("Touch").tag("touch")
        }.pickerStyle(.segmented)
        Text(input.touchMode ? L("Tap the screen to position and click. Hold and move to drag. Two fingers: right click or scroll.")
             : (input.relative ? L("Drag to send relative mouse movement for mouse-look. Tap to click.") : L("Drag the pointer like a trackpad. Tap to click.")))
            .font(.caption).foregroundStyle(.secondary)
        // A Bluetooth or USB mouse does nothing on iPhone until AssistiveTouch
        // is on (iOS routes pointer devices only through it); nothing says so.
        if UIDevice.current.userInterfaceIdiom == .phone {
            Text("Using a mouse? Turn on AssistiveTouch (Settings > Accessibility > Touch), then reopen EmuPC.")
                .font(.caption).foregroundStyle(.secondary)
        }
        LabeledContent("Touch sensitivity") {
            Slider(value: input.relative ? $input.sensRel : $input.sensAbs, in: 0.1...8)
        }
    }
}

/// Settings › Graphics: the Direct3D 9, 11 and 12 routes and the Vulkan driver as plain
/// controls for madeira.cfg d3d9, d3d11, d3d12 and vulkan (read at each session start by
/// ContentView.swift and WineProcessBridge.m; docs/BUILDING.md 6b, 6c and 6d). Default
/// removes the key. The rows show the global file only: a game's own config lines
/// still win for that game. While the section is shown All settings leaves these
/// keys out (RuntimeMemorySyncSettings.featuredKeys); MADEIRA_GRAPHICS_SETTINGS=0
/// hides the section and puts them back in All settings.
struct GraphicsSettings: View {
    static let shown = MadeiraConfig.flag("MADEIRA_GRAPHICS_SETTINGS")   // 0: no Settings › Graphics section; d3d9, d3d11, d3d12 and vulkan are back in All settings
    static let keys: Set<String> = ["d3d9", "d3d11", "d3d12", "vulkan"]
    static let glBackendKey = "gl-backend"
    /// The keys All settings and the Settings search leave to this section.
    static var featuredKeys: Set<String> { shown ? keys : [] }
    /// Bumped when a Settings sheet closes, so the rows re-read madeira.cfg.
    var refresh = 0

    static let d3d9Choices: [(String, String)] = [
        ("", L("DXMT (default)")), ("native", L("DXMT native frontend (32-bit)")), ("wined3d", L("Wine wined3d on OpenGL (Zink)")),
    ]
    static let d3d11Choices: [(String, String)] = [("", L("DXMT (default)")), ("dxvk", L("DXVK on Vulkan (experimental)"))]
    static let d3d12Choices: [(String, String)] = [("", L("madeira-d3d12 (default)")), ("vkd3d", "vkd3d-proton on Vulkan")]
    static let vulkanChoices: [(String, String)] = [("", L("Automatic")), ("moltenvk", "MoltenVK"), ("kosmickrisp", "KosmicKrisp")]

    static func bundled(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: Bundle.main.bundleURL.appendingPathComponent(path).path)
    }
    /// gl/libvulkan_kosmickrisp.dylib (docs/KOSMICKRISP.md); without it vulkan = kosmickrisp keeps Vulkan off.
    static let hasKosmicKrisp = bundled("gl/libvulkan_kosmickrisp.dylib")
    /// vkd3d-proton's DLLs are git-ignored build products (build/vkd3d-proton/build.sh).
    static let hasVkd3d = bundled("vulkan/arm64ec-windows/d3d12.dll") && bundled("vulkan/arm64ec-windows/d3d12core.dll")
    /// DXVK's DLLs are git-ignored build products too (build/dxvk/build.sh, docs/DXVK.md).
    static let hasDxvk = ["d3d11", "d3d10core", "dxgi"].allSatisfy { bundled("vulkan/arm64ec-windows/dxvk-\($0).dll") }
    /// The Zink OpenGL backend's library; without it the default backend is OpenGL ES, where wined3d finds no context.
    static let hasZink = bundled("gl/libOSMesa.dylib")
    /// KosmicKrisp takes the first Metal 4 device: iOS 26 with an A14 or newer.
    static let metal4: Bool = {
        #if targetEnvironment(simulator)
        return false
        #else
        if #available(iOS 26.0, *) { return MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) ?? false }
        return false
        #endif
    }()

    /// The stored value, trimmed and lowercased, "" when unset; d3d9 "emulated" is the default.
    static func current(_ key: String) -> String {
        let v = (MadeiraConfig.get(key) ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        return key == "d3d9" && v == "emulated" ? "" : v
    }
    static var anySet: Bool { keys.contains { MadeiraConfig.get($0) != nil } }

    @State private var d3d9 = Self.current("d3d9")
    @State private var d3d11 = Self.current("d3d11")
    @State private var d3d12 = Self.current("d3d12")
    @State private var vulkan = Self.current("vulkan")
    @State private var anySet = Self.anySet

    private func reload() {
        d3d9 = Self.current("d3d9"); d3d11 = Self.current("d3d11"); d3d12 = Self.current("d3d12")
        vulkan = Self.current("vulkan")
        anySet = Self.anySet
    }

    private func write(_ key: String, _ value: String?) {
        MadeiraConfig.set(key, value)
        anySet = Self.anySet
        LogStore.shared.log("[graphics-settings] \(key)=\(value ?? "(default)")")
    }

    /// A menu picker over `choices`; a stored value that is not one of them stays selectable as itself.
    private func choicePicker(_ title: String, key: String, value: Binding<String>, choices: [(String, String)],
                              other: (String) -> String = { "Other (\($0))" }) -> some View {
        Picker(title, selection: Binding(get: { value.wrappedValue }, set: { choice in
            value.wrappedValue = choice
            write(key, choice.isEmpty ? nil : choice)
        })) {
            ForEach(choices, id: \.0) { Text($0.1).tag($0.0) }
            if !choices.contains(where: { $0.0 == value.wrappedValue }) { Text(other(value.wrappedValue)).tag(value.wrappedValue) }
        }
    }

    private func note(_ text: String, warning: Bool = false) -> some View {
        Text(text).font(.caption).foregroundStyle(warning ? Color.orange : Color.secondary)
    }

    private var d3d9Note: String {
        switch d3d9 {
        case "": return L("DXMT draws Direct3D 9 on Metal; 32-bit games run its frontend through the x86 translator.")
        case "native": return L("32-bit games run DXMT's Direct3D 9 frontend as native ARM64 code; 64-bit games are unchanged.")
        case "wined3d": return L("Experimental: 32- and 64-bit games use Wine's own Direct3D 9 on OpenGL, which needs the Zink OpenGL backend.")
        default: return L("A value EmuPC does not know; Direct3D 9 games use DXMT.")
        }
    }
    private var d3d11Note: String {
        switch d3d11 {
        case "": return L("DXMT draws Direct3D 10 and 11 on Metal.")
        case "dxvk": return L("Experimental, 64-bit games only: Direct3D 10/11 and DXGI run through DXVK on Vulkan (MoltenVK unless a Vulkan driver is chosen below). Direct3D 12 then uses vkd3d-proton.")
        default: return L("A value EmuPC does not know; Direct3D 10/11 games use DXMT.")
        }
    }
    private var d3d12Note: String {
        switch d3d12 {
        case "" where d3d11 == "dxvk": return L("With DXVK chosen above, Direct3D 12 games use vkd3d-proton on Vulkan: DXVK's DXGI shows only Vulkan devices.")
        case "": return L("Direct3D 12 games run on madeira-d3d12, EmuPC's own Direct3D 12 on Metal.")
        case "vkd3d": return L("Experimental, 64-bit games only: Direct3D 12 runs through vkd3d-proton on Vulkan (MoltenVK unless a Vulkan driver is chosen below).")
        default: return L("A developer value; Direct3D 12 games run on madeira-d3d12.")
        }
    }
    private var vulkanNote: String {
        switch vulkan {
        case "": return L("Off, so games find no Vulkan, unless DXVK or vkd3d-proton is chosen above, which turns on MoltenVK.")
        case "moltenvk": return L("64-bit games get Vulkan through MoltenVK, the driver the Zink OpenGL backend also uses.")
        case "kosmickrisp": return L("Experimental: 64-bit games get Vulkan through Mesa's KosmicKrisp driver. Needs iOS 26 and an A14 chip or newer.")
        case "off", "0": return L("Off: games find no Vulkan, and DXVK and vkd3d-proton are not used even when chosen above.")
        default: return L("A Vulkan library named by path in madeira.cfg.")
        }
    }

    var body: some View {
        Section {
            choicePicker(L("Direct3D 9"), key: "d3d9", value: $d3d9, choices: Self.d3d9Choices)
            note(d3d9Note)
            if d3d9 == "wined3d" {
                let backend = (MadeiraConfig.get(Self.glBackendKey) ?? "").lowercased()
                if !Self.hasZink || (!backend.isEmpty && backend != "zink") {
                    note(Self.hasZink ? "madeira.cfg sets gl-backend = \(backend); wined3d needs gl-backend = zink."
                                      : L("This build has no Zink OpenGL backend (gl/ folder), so wined3d cannot start."), warning: true)
                }
            }

            choicePicker(L("Direct3D 10/11"), key: "d3d11", value: $d3d11,
                         choices: Self.hasDxvk || d3d11 == "dxvk" ? Self.d3d11Choices : Array(Self.d3d11Choices.prefix(1)))
            note(d3d11Note)
            if !Self.hasDxvk { note(L("DXVK is not in this build."), warning: d3d11 == "dxvk") }
            if d3d11 == "dxvk" && !d3d12.isEmpty && d3d12 != "vkd3d" {
                note("Direct3D 12 is set to \(d3d12); with DXVK only vkd3d-proton can show Direct3D 12 games.", warning: true)
            }

            choicePicker(L("Direct3D 12"), key: "d3d12", value: $d3d12,
                         choices: Self.hasVkd3d || d3d12 == "vkd3d" ? Self.d3d12Choices : Array(Self.d3d12Choices.prefix(1)))
            note(d3d12Note)
            if !Self.hasVkd3d { note(L("vkd3d-proton is not in this build."), warning: d3d12 == "vkd3d") }

            choicePicker(L("Vulkan driver"), key: "vulkan", value: $vulkan,
                         choices: Self.hasKosmicKrisp || vulkan == "kosmickrisp" ? Self.vulkanChoices : Array(Self.vulkanChoices.prefix(2)),
                         other: { $0 == "off" || $0 == "0" ? L("Off") : L("Custom library") })
            note(vulkanNote)
            if !Self.hasKosmicKrisp {
                note(L("KosmicKrisp is not in this build (no gl/libvulkan_kosmickrisp.dylib)."), warning: vulkan == "kosmickrisp")
            } else if !Self.metal4 {
                note(L("This device has no Metal 4 GPU, so KosmicKrisp cannot start on it."), warning: vulkan == "kosmickrisp")
            }

            Button("Reset to defaults") {
                for key in Self.keys.sorted() { MadeiraConfig.set(key, nil) }
                LogStore.shared.log("[graphics-settings] reset: d3d9, d3d11, d3d12 and vulkan removed")
                reload()
            }
            .disabled(!anySet)
        } header: { Text("Graphics") } footer: {
            Text("These write d3d9 / d3d11 / d3d12 / vulkan into madeira.cfg; changes apply at the next session start. Per-game overrides go in the game's custom config lines (Advanced › This game's config).")
        }
        .onChange(of: refresh) { _, _ in reload() }
    }
}

struct LibraryPillGlass: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    func body(content: Content) -> some View {
        if reduceTransparency { content.background(Color(uiColor: .secondarySystemBackground), in: Capsule()) }
        else if #available(iOS 26, *) { content.glassEffect(.regular.interactive(), in: Capsule()) }
        else { content.background(.regularMaterial, in: Capsule()) }
    }
}

/// The in-game menu's panel: the system material, so the game shows through it
/// blurred (owner, 2026-10-28: the solid panel). The solid panel as before with
/// Reduce Transparency, or MADEIRA_MENU_BLUR=0.
struct SessionMenuBackground: ViewModifier {
    static let blur = MadeiraConfig.flag("MADEIRA_MENU_BLUR")   // 0: the in-game menu's solid panel, as before 2026-10-28
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        if Self.blur && !reduceTransparency { content.background(.regularMaterial, in: shape) }
        else { content.background(Color(uiColor: .secondarySystemBackground), in: shape) }
    }
}

/// The performance overlay's look (OverlayStyle), under its figures in the in-game menu.
struct OverlayStyleSettings: View {
    @AppStorage(OverlayStyle.layoutKey) private var layout = "grid"
    @AppStorage(OverlayStyle.scaleKey) private var scale = 1.0
    @AppStorage(OverlayStyle.backgroundKey) private var background = "glass"
    @AppStorage(OverlayStyle.opacityKey) private var opacity = 1.0
    @AppStorage(OverlayStyle.labelsKey) private var labels = true
    @AppStorage(OverlayStyle.coloursKey) private var colours = false
    @AppStorage(OverlayStyle.refreshKey) private var refresh = 1.0
    @AppStorage(OverlayStyle.graphSecondsKey) private var graphSeconds = 4.0
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Overlay style").font(.subheadline.weight(.semibold)).padding(.top, 4)
            Picker("Layout", selection: $layout) {
                ForEach(OverlayStyle.layouts, id: \.id) { Text($0.name).tag($0.id) }
            }.pickerStyle(.segmented)
            LabeledContent("Size") { Slider(value: $scale, in: 0.6...1.8, step: 0.05) }
            LabeledContent("Opacity") { Slider(value: $opacity, in: 0.3...1) }
            LabeledContent("Background") {
                Picker("Background", selection: $background) {
                    ForEach(OverlayStyle.backgrounds, id: \.id) { Text($0.name).tag($0.id) }
                }.pickerStyle(.segmented).frame(maxWidth: 220)
            }
            Toggle("Labels", isOn: $labels)
            Toggle("Colour by frame rate", isOn: $colours)
            LabeledContent("Updates") {
                Picker("Updates", selection: $refresh) {
                    Text("0.5 s").tag(0.5); Text("1 s").tag(1.0); Text("2 s").tag(2.0)
                }.pickerStyle(.segmented).frame(maxWidth: 220)
            }
            LabeledContent("Graph span") {
                Picker("Graph span", selection: $graphSeconds) {
                    Text("2 s").tag(2.0); Text("4 s").tag(4.0); Text("8 s").tag(8.0)
                }.pickerStyle(.segmented).frame(maxWidth: 220)
            }
            Text("1% lows: the frame rate of the slowest 1% of frames in the last ten seconds; 1% highs, the fastest. The graph shows each frame's time, newest on the right; a stall is a plateau as long as the stall.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Reset overlay style") {
                layout = "grid"; scale = 1; background = "glass"; opacity = 1; labels = true; colours = false; refresh = 1; graphSeconds = 4
            }.font(.subheadline)
        }.font(.subheadline)
    }
}

// Keep drag state in this small view. Global translation remains stable while
// the view moves; local coordinates feed its own movement back in.
struct LibraryFloatingItem: View {
    let isMenu: Bool
    let viewport: CGSize
    let insets: EdgeInsets
    @ObservedObject private var model = LibraryModel.shared
    @AppStorage private var nx: Double
    @AppStorage private var ny: Double
    @GestureState private var drag = CGSize.zero
    @State private var measured = CGSize(width: 48, height: 48)
    @State private var faded = false
    @State private var touched = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(isMenu: Bool, viewport: CGSize, insets: EdgeInsets) {
        self.isMenu = isMenu; self.viewport = viewport; self.insets = insets
        _nx = AppStorage(wrappedValue: isMenu ? 0.92 : 0.25, isMenu ? "madeiraLibraryMenuX" : "madeiraLibraryMetricsX")
        _ny = AppStorage(wrappedValue: isMenu ? 0.12 : 0.08, isMenu ? "madeiraLibraryMenuY" : "madeiraLibraryMetricsY")
    }
    private func position(_ translation: CGSize) -> CGPoint {
        let left = insets.leading + measured.width / 2 + 8
        let top = insets.top + measured.height / 2 + 8
        return CGPoint(x: min(max(left, viewport.width * nx + translation.width), max(left, viewport.width - insets.trailing - measured.width / 2 - 8)),
                       y: min(max(top, viewport.height * ny + translation.height), max(top, viewport.height - insets.bottom - measured.height / 2 - 8)))
    }
    private func record(_ rect: CGRect) {
        if isMenu { model.menuButtonRect = rect } else { model.performanceRect = rect }
    }
    var body: some View {
        let center = position(drag)
        let rect = CGRect(x: center.x - measured.width / 2, y: center.y - measured.height / 2, width: measured.width, height: measured.height)
        Group {
            if isMenu {
                Button { touched += 1; model.showMenu() } label: {
                    Image(systemName: "line.3.horizontal").font(.title3.weight(.semibold)).frame(width: 48, height: 48)
                }.buttonStyle(.plain).modifier(LibraryPillGlass())
                    .opacity(faded && drag == .zero && !model.menu ? 0.3 : 1)
                    .accessibilityLabel(L("Game menu")).accessibilityHint(L("Drag to move"))
            } else { LibraryMetrics().accessibilityHint(L("Drag to move")) }
        }
        // The overlay's cells have fixed widths, so it takes its own size. A frame with a
        // maxWidth takes all the width it is offered: the overlay measured the screen's width,
        // and the drag could only centre it (the Column layout showed it most).
        .frame(maxWidth: isMenu ? 48 : nil)
        .fixedSize(horizontal: !isMenu, vertical: true)
        .background(GeometryReader { proxy in
            Color.clear.onAppear { measured = proxy.size }.onChange(of: proxy.size) { _, size in measured = size }
        })
        .contentShape(Rectangle())
        .highPriorityGesture(DragGesture(minimumDistance: 6, coordinateSpace: .global).updating($drag) { value, state, transaction in
            transaction.animation = nil; state = value.translation
        }.onEnded { value in
            let end = position(value.translation)
            withTransaction(Transaction(animation: nil)) {
                nx = end.x / max(1, viewport.width); ny = end.y / max(1, viewport.height); touched += 1
            }
        })
        .position(center)
        .onAppear { record(rect) }.onChange(of: rect) { _, value in record(value) }
        .onDisappear { record(.zero) }
        .task(id: touched) {
            guard isMenu else { return }
            faded = false
            do { try await Task.sleep(for: .seconds(3)); withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.5)) { faded = true } } catch { }
        }
    }
}

/// Everything the library draws over a running session: the starting screen,
/// the menu button, the performance overlay, live logs and the in-game menu.
/// It lives in TouchControlsOverlay's window, which is above the game surface.
struct LibraryHUD: View {
    /// Top offset for the overlays pinned to the top edge. This HUD ignores the
    /// safe area, and with the game view in portrait its reported top inset can
    /// be zero while the status bar is showing; the larger of the reported inset
    /// and the visible status bar's height is used.
    private func topInset(_ geo: GeometryProxy) -> CGFloat { max(geo.safeAreaInsets.top, statusBarHeight) }
    /// Read outside view updates only (readStatusBar): statusBarFrame first applies a pending
    /// status bar change, which lays the library's window out. Inside `body` that is a SwiftUI
    /// update within an update, and AttributeGraph aborts: games closed the app as they started.
    @State private var statusBarHeight: CGFloat = 0
    @MainActor private func readStatusBar() async {
        // Twice: at once, and when the bar's own change has settled.
        for delay in [0, 600] {
            try? await Task.sleep(for: .milliseconds(delay))
            if Task.isCancelled { return }
            let bar = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }?.statusBarManager?.statusBarFrame.height ?? 0
            if bar != statusBarHeight { statusBarHeight = bar }
        }
    }
    @ObservedObject private var model = LibraryModel.shared
    @ObservedObject private var controls = TouchControlsModel.shared
    @AppStorage(TouchControlStyle.key) private var controlStyle = "glass"
    /// A Madeira Dock start: its status, failure and Show desktop (DockStartScreen).
    @ObservedObject private var dockStart = DockStartScreen.shared
    private let sessionTools = MadeiraConfig.flag("MADEIRA_SESSION_TOOLS")
    /// The in-game menu's Diagnostics (frame capture, GPU sync), for testing: off
    /// unless madeira.cfg sets env.MADEIRA_SESSION_DIAGNOSTICS = 1. A capture
    /// writes render-target pixels to Documents/capture, which Files shows.
    private let sessionDiagnostics = MadeiraConfig.flag("MADEIRA_SESSION_DIAGNOSTICS", fallback: false)
    /// The developer overlay's ECO and F pills, which a library session does not
    /// show; read again each time the menu opens.
    @State private var eco = madeira_get_eco() != 0
    @State private var fenceMode = FPSOverlayFenceMode.current
    @State private var launchVisible = false
    /// The starting screen came up under the Play button's flood (LaunchCurtain): the
    /// cover's frame it gathers into, and whether it has landed there.
    @State private var curtained = false
    @State private var coverFrame: CGRect = .zero
    @State private var coverLanded = true
    /// The artwork the launch flood carried (cover and backdrop), shown here as well.
    @ObservedObject private var curtain = LaunchCurtain.shared
    /// The Session menu's Controller binds page (keyboard-and-mouse mode).
    @State private var bindsPage = false
    @ObservedObject private var guide = InGameGuide.shared
    @ObservedObject private var padKeyboard = ControllerKeyboard.shared
    @ObservedObject private var slowCheck = SlowCheck.shared
    @ObservedObject private var laptop = LaptopMode.shared
    @State private var assistPage = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var frontendOwnsPad: Bool { model.launching || model.menu || padKeyboard.open || guide.steamOverlay || slowCheck.shown }
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                if model.startingScreen, let entry = model.startingEntry {
                    // An opaque base first, so the desktop never shows through while the
                    // backdrop fades in; the backdrop settles from a slight zoom and the
                    // screen's parts arrive one after another (LaunchEntrance).
                    Color.black.ignoresSafeArea().opacity(curtained || launchVisible ? 1 : 0)
                        .animation(.easeOut(duration: 0.12), value: launchVisible)
                        .opacity(curtain.hidesStartingScreen ? 0 : 1)
                    launchBackdrop(entry).scaleEffect(launchVisible || reduceMotion ? 1 : 1.12)
                        .overlay(.black.opacity(0.65)).ignoresSafeArea()
                        .opacity(launchVisible ? 1 : 0)
                        .animation(reduceMotion ? .easeOut(duration: 0.15) : .easeOut(duration: 1.1), value: launchVisible)
                        .opacity(curtain.hidesStartingScreen ? 0 : 1)
                    // Hidden while the flood is still growing over the details page; drawn
                    // (and measured) all the same.
                    launchView(entry, geometry: geo).opacity(curtain.hidesStartingScreen ? 0 : 1)
                }
                if !model.startingScreen && model.performance { LibraryFloatingItem(isMenu: false, viewport: geo.size, insets: geo.safeAreaInsets) }
                if model.liveLogs && !model.startingScreen { LibraryLiveLogs().frame(maxWidth: 550, maxHeight: 140).padding(.top, topInset(geo) + 60).padding(.horizontal, 12).allowsHitTesting(false) }
                if !model.sessionMessage.isEmpty && !model.startingScreen { Text(model.sessionMessage).font(.caption).padding(10).background(.regularMaterial, in: Capsule()).frame(maxWidth: .infinity).padding(.top, topInset(geo) + 12).allowsHitTesting(false) }
                if !model.startingScreen { LibraryFloatingItem(isMenu: true, viewport: geo.size, insets: geo.safeAreaInsets) }
                // EmuPC laptop mode: the bottom half of a half-open foldable (LaptopMode.swift).
                if laptop.active && !model.startingScreen {
                    LaptopPanel().frame(height: geo.size.height / 2).frame(maxHeight: .infinity, alignment: .bottom)
                        .ignoresSafeArea(edges: .bottom)
                }
                // EmuPC: with a controller, the in-game guide (SessionDoctor.swift).
                if model.menu && LibraryController.shared.connected && !guide.fullMenu {
                    // EmuPC: the game stays in view (darker only under the panel, as on Xbox and PS5).
                    LinearGradient(colors: [.black.opacity(0.55), .black.opacity(0.2)], startPoint: .leading, endPoint: .trailing)
                        .ignoresSafeArea().onTapGesture { model.menu = false }.transition(.opacity)
                    HStack(spacing: 0) {
                        InGameGuideView()
                            .padding(.leading, max(IslandMargins.current().leading, 10))   // clear of the Dynamic Island when it is on the left
                        Spacer(minLength: 0)
                    }
                    .ignoresSafeArea()
                    .transition(.move(edge: .leading).combined(with: .opacity))
                }
                if !model.startingScreen {
                    VStack { Spacer(); ControllerKeyboardView() }
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, max(geo.safeAreaInsets.bottom, 12) + 8)
                }
                StopLaunchPrompt()
                // EmuPC: the mic pill, top centre (clear of the Dynamic Island in landscape).
                if !model.startingScreen {
                    MicIndicator()
                        .frame(maxWidth: .infinity)
                        .padding(.top, topInset(geo) + 6)
                }
                LowMemoryBanner()
                    .frame(maxWidth: .infinity).padding(.top, topInset(geo) + 8)
                HStack {
                    Spacer(minLength: 0)
                    SteamInviteBanner()
                }
                .padding(.top, topInset(geo) + 12)
                .padding(.trailing, geo.safeAreaInsets.trailing + 16)
                if model.menu && !(LibraryController.shared.connected && !guide.fullMenu) {
                    Color.black.opacity(SessionMenuBackground.blur ? 0.3 : 0.5).ignoresSafeArea().onTapGesture { model.menu = false }.transition(.opacity)
                    (bindsPage ? AnyView(bindsMenu) : assistPage ? AnyView(assistMenu) : AnyView(menu))
                        .frame(width: min(460, geo.size.width - 32), height: min(650, geo.size.height - geo.safeAreaInsets.top - geo.safeAreaInsets.bottom - 24))
                        .modifier(SessionMenuBackground())
                        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).stroke(.white.opacity(0.15)))
                        .shadow(color: .black.opacity(0.6), radius: 30, y: 12)
                        .position(x: geo.size.width / 2, y: geo.size.height / 2)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.94).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.85), value: model.menu)
            .task(id: "\(geo.size) \(model.startingScreen) \(model.menu)") { await readStatusBar() }
            .onAppear {
                // Under the Play button's flood (LaunchCurtain): once laid out, hand the
                // cover's frame over and let the flood gather into it. Otherwise the
                // parts arrive in turn (LaunchEntrance).
                if model.startingScreen, LaunchCurtain.shared.covering {
                    curtained = true; coverLanded = false
                    // Drawn at once, without its own entrance: the flood is the entrance,
                    // and it runs on Core Animation while this thread starts the session.
                    var now = Transaction(); now.disablesAnimations = true
                    withTransaction(now) { launchVisible = true }
                    let style = launchWideEnabled && geo.size.width > geo.size.height
                        ? LaunchCurtain.CoverStyle(corner: 20, shadowOpacity: 0.55, shadowRadius: 15, shadowOffset: CGSize(width: 0, height: 14))
                        : LaunchCurtain.CoverStyle(corner: 14, shadowOpacity: 0.33, shadowRadius: 10, shadowOffset: .zero)
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(160))
                        LaunchCurtain.shared.handOff(to: coverFrame, style: style, landed: { coverLanded = true })
                    }
                } else {
                    withAnimation(.easeOut(duration: reduceMotion ? 0.15 : 0.35)) { launchVisible = true }
                }
            }
            .preferredColorScheme(.dark)
        }.ignoresSafeArea()
        .onAppear {
            model.saveCurrentProfile()
            SteamFriendsModel.shared.startMonitoring()
        }
        .onDisappear {
            SteamFriendsModel.shared.stopMonitoring()
        }
        .sheet(isPresented: $guide.steamOverlay) {
            SteamFriendsView()
        }
        .sheet(isPresented: $slowCheck.shown) { SlowCheckView() }
        .onChange(of: slowCheck.shown) { _, _ in LibraryController.shared.configure(enabled: model.enabled, ownsInput: frontendOwnsPad) }
        // The controller drives Madeira while the game starts (B stops it) and while
        // the menu is open; the game gets it the rest of the time.
        .onAppear { LibraryController.shared.configure(enabled: model.enabled, ownsInput: frontendOwnsPad) }
        .onChange(of: model.launching) { _, launching in
            LibraryController.shared.configure(enabled: model.enabled, ownsInput: frontendOwnsPad)
            if !launching { model.confirmStop = false }
        }
        .onChange(of: model.menu) { _, open in
            LibraryController.shared.configure(enabled: model.enabled, ownsInput: frontendOwnsPad)
            if !open { bindsPage = false; assistPage = false; guide.fullMenu = false; guide.reset(model) }
            if !open { model.saveCurrentProfile() }
            if open { eco = madeira_get_eco() != 0; fenceMode = FPSOverlayFenceMode.current }
        }
        // The controller keyboard and the Steam overlay take the pad while they are up.
        .onChange(of: padKeyboard.open) { _, _ in LibraryController.shared.configure(enabled: model.enabled, ownsInput: frontendOwnsPad) }
        .onChange(of: guide.steamOverlay) { _, _ in LibraryController.shared.configure(enabled: model.enabled, ownsInput: frontendOwnsPad) }
        .onReceive(LibraryController.shared.commands) { command in
            if guide.steamOverlay || SteamOverlayPad.open { return }   // SteamFriendsView reads the pad itself
            if slowCheck.shown { slowCheck.handle(command); return }
            if command == "mic" { MicControl.shared.toggle(); return }
            if command == "keyboard" {
                if padKeyboard.open { padKeyboard.hide() } else if !model.launching { model.menu = false; padKeyboard.show() }
                return
            }
            if padKeyboard.open { padKeyboard.handle(command); return }
            if model.launching {
                // B asks to stop; A confirms, B again keeps waiting.
                if model.confirmStop {
                    if command == "accept" { model.stopGame(grace: 3) }
                    else if command == "back" { model.confirmStop = false }
                } else if command == "back" { model.confirmStop = true }
                return
            }
            if model.menu, LibraryController.shared.connected, guide.handle(command, model: model) { return }
            if command == "menu" { if model.menu { model.menu = false } else { model.showMenu() } }
            else if command == "back", model.menu { model.menu = false }
            else if command == "add", model.menu { model.stopGame() }
        }
    }
    /// Landscape: the cover large on the left, the title, status and controls beside it
    /// (launchWideView). MADEIRA_LAUNCH_WIDE=0 keeps the centred column in landscape too.
    private let launchWideEnabled = MadeiraConfig.flag("MADEIRA_LAUNCH_WIDE")   // 0: the starting screen is one centred column in landscape too
    @ViewBuilder private func launchView(_ entry: LibraryEntry, geometry geo: GeometryProxy) -> some View {
        if launchWideEnabled && geo.size.width > geo.size.height {
            launchWideView(entry, geometry: geo)
        } else {
            launchColumnView(entry, geometry: geo)
        }
    }
    private func launchColumnView(_ entry: LibraryEntry, geometry geo: GeometryProxy) -> some View {
        let compact = geo.size.height < 500
        let available = max(0, geo.size.height - geo.safeAreaInsets.top - geo.safeAreaInsets.bottom)
        // A landscape phone would have the live log below the fold; it goes
        // beside the status there instead.
        let showLogs = model.launchLogs
        let sideLogs = showLogs && compact && geo.size.width > geo.size.height
        return HStack(spacing: 12) {
        VStack(spacing: 0) {
        ScrollView {
            VStack(spacing: compact ? 10 : 18) {
                launchCover(entry).frame(width: compact ? 90 : 120, height: compact ? 135 : 180)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous)).shadow(radius: 20)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { coverFrame = $0; LaunchCurtain.shared.track($0) }
                    .opacity(coverLanded ? 1 : 0)
                    .modifier(LaunchEntrance(visible: launchVisible, step: 0, rise: CGSize(width: 0, height: 26), scale: 0.84, still: curtained))
                Text(entry.title).font(.title2.bold()).multilineTextAlignment(.center)
                    .modifier(LaunchEntrance(visible: launchVisible, step: 1, rise: CGSize(width: 0, height: 14), still: curtained))
                if dockStart.failure == nil {
                    ProgressView().tint(.white).modifier(LaunchEntrance(visible: launchVisible, step: 2, still: curtained))
                }
                if let failure = dockStart.failure {
                    Text("Madeira Dock stopped").font(.headline)
                    Text(failure).font(.caption).multilineTextAlignment(.center).frame(maxWidth: 360)
                } else if dockStart.active {
                    // What the Dock start is waiting for, from the host's report, and what it
                    // does with the game's one-time installs.
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        VStack(spacing: 8) {
                            Text(dockStatus).foregroundStyle(.white.opacity(0.8)).multilineTextAlignment(.center)
                            if let note = DockInstallers.note {
                                Text(note).font(.caption).foregroundStyle(.white.opacity(0.6)).multilineTextAlignment(.center).frame(maxWidth: 360)
                            }
                            Text("\(Int(context.date.timeIntervalSince(model.startingSince)))s")
                                .font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.4))
                        }
                    }
                    .frame(minHeight: 96, alignment: .top)
                    .modifier(LaunchEntrance(visible: launchVisible, step: 2, still: curtained))
                } else {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        VStack(spacing: 8) {
                            Text(launchIdleStatus).foregroundStyle(.white.opacity(0.7))
                            Text("\(Int(context.date.timeIntervalSince(model.startingSince)))s")
                                .font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.4))
                        }
                    }.modifier(LaunchEntrance(visible: launchVisible, step: 2, still: curtained))
                }
                // The starting screen's controls are one row of glyph-only buttons, so a
                // short screen does not push them below the fold. The words stay as
                // VoiceOver labels. A stopped Dock start can be closed; while a Dock start
                // holds the desktop back, Show desktop reveals it.
                HStack(spacing: 14) {
                    if dockStart.failure != nil {
                        launchGlyph(L("Close session"), "stop.circle") { model.requestQuit() }
                    }
                    launchGlyph(showLogs ? L("Hide live log") : L("Show live log"), "text.alignleft", on: showLogs) {
                        model.toggleLaunchLogs()
                    }
                    if dockStart.holding {
                        launchGlyph(L("Show desktop"), "macwindow") { dockStart.showDesktop(model) }
                            .accessibilityHint(L("Shows the Windows desktop"))
                    }
                }.modifier(LaunchEntrance(visible: launchVisible, step: 3, still: curtained))
                if model.launchSlow && !dockStart.holding {
                    Button("Show game view") { model.showGameView(reason: "button") }.frame(minHeight: 44)
                }
                if showLogs && !sideLogs {
                    LibraryLiveLogs().frame(maxWidth: 550).frame(height: compact ? 90 : 120).clipped()
                }
            }.padding(16).frame(maxWidth: .infinity).frame(minHeight: available)
        }
        }.frame(maxWidth: .infinity)
        if sideLogs {
            LibraryLiveLogs().frame(width: min(420, geo.size.width * 0.45)).frame(height: max(0, available - 32)).clipped()
                .padding(.trailing, 16 + geo.safeAreaInsets.trailing)
        }
        }
        .frame(width: geo.size.width, height: available)
        .padding(.top, geo.safeAreaInsets.top).foregroundStyle(.white).transition(.opacity)
    }
    /// The landscape starting screen: a large cover left of centre, and beside it the
    /// title, what the start is doing in smaller type, and the same glyph row as the
    /// column (close session, live log, show desktop). The live log opens under the row.
    private func launchWideView(_ entry: LibraryEntry, geometry geo: GeometryProxy) -> some View {
        let available = max(0, geo.size.height - geo.safeAreaInsets.top - geo.safeAreaInsets.bottom)
        let showLogs = model.launchLogs
        let short = available < 440
        let coverHeight = min(max(available * (showLogs ? 0.6 : 0.68), 150), 470)
        let leading = max(geo.safeAreaInsets.leading + 28, geo.size.width * 0.09)
        return HStack(alignment: .center, spacing: max(28, geo.size.width * 0.045)) {
            launchCover(entry).frame(width: coverHeight * 2 / 3, height: coverHeight)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.55), radius: 30, y: 14)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { coverFrame = $0; LaunchCurtain.shared.track($0) }
                .opacity(coverLanded ? 1 : 0)
                .modifier(LaunchEntrance(visible: launchVisible, step: 0, rise: CGSize(width: -36, height: 0), scale: 0.86, still: curtained))
            VStack(alignment: .leading, spacing: short ? 10 : 14) {
                Text(entry.title).font(.system(size: short ? 28 : 38, weight: .bold))
                    .lineLimit(2).minimumScaleFactor(0.6)
                    .modifier(LaunchEntrance(visible: launchVisible, step: 1, rise: CGSize(width: 22, height: 0), still: curtained))
                launchWideStatus.modifier(LaunchEntrance(visible: launchVisible, step: 2, rise: CGSize(width: 22, height: 0), still: curtained))
                HStack(spacing: 12) {
                    if dockStart.failure != nil {
                        launchGlyph(L("Close session"), "stop.circle") { model.requestQuit() }
                    }
                    launchGlyph(showLogs ? L("Hide live log") : L("Show live log"), "text.alignleft", on: showLogs) {
                        model.toggleLaunchLogs()
                    }
                    if dockStart.holding {
                        launchGlyph(L("Show desktop"), "macwindow") { dockStart.showDesktop(model) }
                            .accessibilityHint(L("Shows the Windows desktop"))
                    }
                    if model.launchSlow && !dockStart.holding {
                        Button("Show game view") { model.showGameView(reason: "button") }
                            .font(.subheadline.weight(.semibold)).buttonStyle(.bordered).tint(.white)
                            .buttonBorderShape(.capsule).frame(minHeight: 44)
                    }
                }
                .padding(.top, short ? 2 : 6)
                .modifier(LaunchEntrance(visible: launchVisible, step: 3, rise: CGSize(width: 22, height: 0), still: curtained))
                if showLogs {
                    LibraryLiveLogs().frame(height: min(170, available * 0.3)).frame(maxWidth: 520)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .frame(maxWidth: 520, alignment: .leading)
            .animation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.86), value: showLogs)
            Spacer(minLength: 0)
        }
        .padding(.leading, leading).padding(.trailing, geo.safeAreaInsets.trailing + 24)
        .frame(width: geo.size.width, height: available)
        .padding(.top, geo.safeAreaInsets.top).foregroundStyle(.white)
    }
    /// The landscape status: a small spinner and one line of what the start is doing,
    /// the one-time-install note and the elapsed time under it; or why the Dock stopped.
    @ViewBuilder private var launchWideStatus: some View {
        if let failure = dockStart.failure {
            VStack(alignment: .leading, spacing: 6) {
                Text("Madeira Dock stopped").font(.headline)
                Text(failure).font(.subheadline).foregroundStyle(.white.opacity(0.75)).frame(maxWidth: 440, alignment: .leading)
            }
        } else {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let status = dockStart.active ? dockStatus : launchIdleStatus
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small).tint(.white)
                        Text(status).font(.subheadline).foregroundStyle(.white.opacity(0.78))
                            .contentTransition(.opacity).animation(.easeInOut(duration: 0.3), value: status)
                    }
                    if dockStart.active, let note = DockInstallers.note {
                        Text(note).font(.caption).foregroundStyle(.white.opacity(0.6)).frame(maxWidth: 440, alignment: .leading)
                    }
                    Text("\(Int(context.date.timeIntervalSince(model.startingSince)))s")
                        .font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.4))
                }
            }
        }
    }
    /// A round Liquid Glass glyph button for the starting screen's control row.
    private func launchGlyph(_ label: String, _ symbol: String, on: Bool = false,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 19, weight: .semibold))
                .frame(width: 46, height: 46)
                .homeGlass(tint: on ? .white : nil)
                .contentShape(Circle())
        }
        .buttonStyle(.plain).foregroundStyle(.white)
        .accessibilityLabel(label)
    }

    /// The starting screen's cover and backdrop: a Dock start shows the game's
    /// Steam artwork by App ID, any other session its library artwork. A Steam game
    /// without its own cover shows Steam's while it gets ready too, and the cover the
    /// launch flood carried when there is one (the same pixels it lands on).
    private func launchSteamID(_ entry: LibraryEntry) -> Int? {
        dockStart.appID ?? (entry.coverFile == nil ? entry.steamAppID : nil)
    }
    @ViewBuilder private func launchCover(_ entry: LibraryEntry) -> some View {
        if let image = curtain.cover(for: launchSteamID(entry)) {
            Image(uiImage: image).resizable().scaledToFill()
        } else if let appID = launchSteamID(entry) { SteamGameArtwork(appID: appID) } else { LibraryArtwork(entry: entry) }
    }
    @ViewBuilder private func launchBackdrop(_ entry: LibraryEntry) -> some View {
        if let image = curtain.hero(for: launchSteamID(entry)) {
            GeometryReader { g in
                Image(uiImage: image).resizable().scaledToFill().frame(width: g.size.width, height: g.size.height).clipped()
            }
        } else if let appID = launchSteamID(entry) { SteamLaunchBackdrop(appID: appID) } else { LibraryArtwork(entry: entry, backdrop: true) }
    }
    /// What the start is doing before the Dock reports (or for a game without Dock).
    private var launchIdleStatus: String {
        if let entry = model.preparing { return model.startingJIT == entry.id ? L("Enabling JIT…") : L("Getting ready…") }
        return model.launchSlow ? L("Still starting…") : L("Starting your game…")
    }

    /// What the Dock start is doing (DockStartStatus), read once a second.
    private var dockStatus: String {
        MainActor.assumeIsolated {
            let progress = DockInstallers.poll(drive: MadeiraDock.drive)
            // The host starts at once, or after this start's one-time installs finished.
            let hostDue = DockInstallers.finishedAt ?? model.launchStartedAt
            return DockStartStatus.text(MadeiraDock.pollReport().fields, installers: DockInstallers.script != nil,
                                        installerProgress: progress, installsFinished: DockInstallers.finishedAt != nil,
                                        waited: Date().timeIntervalSince(hostDue),
                                        restartHint: DockInstallers.installsOnly ? DockInstallers.closingWords : nil)
        }
    }

    /// Gyro aim and turbo, as a page of the Session menu; each change reaches the
    /// pad at once (model.padAssist) and is saved to the game.
    private var assistMenu: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Session", systemImage: "chevron.left") { assistPage = false }.buttonStyle(.borderless)
                Spacer()
                Text("Gyro aim & turbo").font(.headline)
                Spacer()
                Button("Reset") { model.padAssist = nil; model.saveCurrentProfile() }
                    .buttonStyle(.borderless).disabled(model.padAssist == nil)
                Button("Done") { model.menu = false }.buttonStyle(.bordered)
            }.padding(.horizontal, 22).padding(.top, 22).padding(.bottom, 8)
            Form {
                PadAssistPage(settings: Binding(get: { model.padAssist }, set: { model.padAssist = $0; model.saveCurrentProfile() }))
            }.scrollContentBackground(.hidden)
        }
    }

    /// Controller binds, as a page of the Session menu: a Form, so the rows read
    /// like Game details; the driver takes each change at once (model.controllerBinds).
    private var bindsMenu: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Session", systemImage: "chevron.left") { bindsPage = false }.buttonStyle(.borderless)
                Spacer()
                Text("Controller binds").font(.headline)
                Spacer()
                Button("Reset") { model.controllerBinds = [:]; model.padMouseVertical = 1; model.saveCurrentProfile() }
                    .buttonStyle(.borderless).disabled(model.controllerBinds.isEmpty && model.padMouseVertical == 1)
                Button("Done") { model.menu = false }.buttonStyle(.bordered)
            }.padding(.horizontal, 22).padding(.top, 22).padding(.bottom, 8)
            Form {
                ControllerBindsPage(binds: Binding(get: { model.controllerBinds.isEmpty ? nil : model.controllerBinds },
                                                   set: { model.controllerBinds = $0 ?? [:]; model.saveCurrentProfile() }),
                                    mouseVertical: Binding(get: { model.padMouseVertical == 1 ? nil : model.padMouseVertical },
                                                           set: { model.padMouseVertical = $0 ?? 1; model.saveCurrentProfile() }),
                                    controls: controls.controls)
            }.scrollContentBackground(.hidden)
        }
    }

    private var menu: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack { Label("Session", systemImage: "gamecontroller.fill").font(.title2.bold()); Spacer(); Button("Done") { model.menu = false }.buttonStyle(.bordered) }
                if SteamSignIn.isSignedIn {
                    Button {
                        model.menu = false
                        guide.steamOverlay = true
                    } label: {
                        HStack {
                            Label("Steam Overlay (Friends & invites)", systemImage: "person.2.fill")
                            Spacer()
                            let inviteCount = SteamFriendsModel.shared.invites.count + SteamFriendsModel.shared.joinableFriends.count
                            if inviteCount > 0 {
                                Text("\(inviteCount)")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.green, in: Capsule())
                                    .foregroundStyle(.black)
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
                // The controls come first, the easiest to reach; the overlay settings last.
                Toggle("Touch controls", isOn: $controls.visible)
                // EmuPC: a layout made from the game's own key bindings (AutoControls.swift).
                Button {
                    // The menu closes first: the message is drawn over the game, under the menu.
                    let message = AutoControls.applyToCurrentGame()
                    model.menu = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { model.sessionMessage = message }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 7) { if model.sessionMessage == message { model.sessionMessage = "" } }
                } label: {
                    Label("Set up for this game", systemImage: "wand.and.stars")
                }
                // The named layouts (Xbox controller, custom ones) live here in a session: this
                // menu replaces the overlay's top bar, where the same menu sits outside the library.
                if controls.visible && ControlPresetsModel.enabled {
                    ControlLayoutMenu(style: .row) { openedEditor in
                        model.saveCurrentProfile()
                        if openedEditor { model.menu = false }
                    }
                }
                LabeledContent("Opacity") { Slider(value: $model.opacity, in: 0.15...1) }
                LabeledContent("Size") { Slider(value: $controls.sizeScale, in: 0.5...2) }
                // Glass or an opaque disc (TouchControlStyle); the same choice as Settings › Appearance.
                LabeledContent("Button style") {
                    Picker("Button style", selection: $controlStyle) {
                        ForEach(TouchControlStyle.styles, id: \.id) { Text($0.name).tag($0.id) }
                    }.pickerStyle(.segmented).frame(maxWidth: 220)
                }
                Button("Edit controls", systemImage: "slider.horizontal.3") { controls.visible = true; controls.editing = true; model.menu = false }
                if GamepadInput.keyboardMouseAvailable {
                    ControllerModeChoice(mode: Binding(get: { model.controllerMode }, set: { model.controllerMode = $0; model.saveCurrentProfile() }))
                    if model.controllerMode == "keys" {
                        Button("Controller binds", systemImage: "gamecontroller") { bindsPage = true }
                    } else if model.controllerMode == "dinput" || model.controllerMode == "hid" {
                        // ml1240: the DirectInput device exists only from the launch on.
                        Text("\(model.controllerMode == "hid" ? "PlayStation controller (HID)" : "XInput and DirectInput") applies to the next launch.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if GamepadInput.enabled {
                    Button("Gyro aim & turbo", systemImage: "gyroscope") { assistPage = true }
                }
                Button("Keyboard", systemImage: "keyboard") { model.menu = false; ControllerKeyboard.openForSession() }
                Button { MicControl.shared.toggle() } label: {
                    LabeledContent {
                        Text(MicControl.shared.status).foregroundStyle(.secondary)
                    } label: {
                        Label("Microphone", systemImage: MicControl.shared.muted ? "mic.slash.fill" : "mic.fill")
                    }
                }
                .tint(.primary)
                Divider()
                FPSChoice(mode: Binding(get: { model.fpsMode }, set: { model.setFPS($0) }))
                // Saved to the game with the rest of the session's profile.
                // MADEIRA_SESSION_TOOLS=0 hides it.
                if sessionTools {
                    LabeledContent("Aspect & scaling") {
                        Picker("Aspect & scaling", selection: $model.displayMode) {
                            ForEach(DisplayMode.allCases, id: \.self) { mode in Label(mode.label, systemImage: mode.symbol).tag(mode) }
                        }.pickerStyle(.menu).labelsHidden()
                    }
                }
                Divider()
                // ml1133's ECO switch, live: the same as the developer overlay's ECO pill.
                Text("CPU").font(.headline)
                Toggle("Eco mode", isOn: Binding(get: { eco }, set: { on in eco = on; madeira_set_eco(on ? 1 : 0) }))
                Text("Runs the game's threads at a low priority, on the efficiency cores: cooler and slower. Use it while a game loads and turn it off to play.")
                    .font(.caption).foregroundStyle(.secondary)
                Divider()
                Text("Mouse & pointer").font(.headline)
                LibraryPointerSettings()
                Divider()
                Button { SlowCheck.shared.open() } label: {
                    Label("Why is it slow?", systemImage: "stethoscope")
                }
                if InstantReplay.on {
                    Button { model.menu = false; InstantReplay.shared.save() } label: {
                        Label("Save last 30 seconds", systemImage: "film.stack")
                    }
                }
                Toggle("Performance overlay", isOn: $model.performance)
                if model.performance {
                    ForEach(OverlayStyle.fields, id: \.self) { field in
                        Toggle(field, isOn: Binding(get: { model.overlayFields.contains(field) }, set: { on in
                            model.overlayFields.removeAll { $0 == field }; if on { model.overlayFields.append(field) }
                        })).font(.subheadline)
                    }
                    OverlayStyleSettings()
                }
                // The developer overlay's CAP and F pills (FPSOverlay), for library
                // sessions: only with MADEIRA_SESSION_DIAGNOSTICS=1 (and not with
                // MADEIRA_SESSION_TOOLS=0).
                if sessionTools && sessionDiagnostics {
                    Divider()
                    Text("Diagnostics").font(.headline)
                    Button("Capture the next frame", systemImage: "camera.viewfinder") {
                        model.menu = false
                        // After the menu has gone, so the frame shows what the player saw.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                            madeira_capture_request(1)
                            LogStore.shared.log("[capture] frame capture requested from the in-game menu")
                        }
                    }
                    LabeledContent("GPU sync") {
                        Picker("GPU sync", selection: Binding(get: { fenceMode }, set: { mode in
                            fenceMode = mode; FPSOverlayFenceMode.current = mode
                            madeira_set_fence_mode(Int32(mode == 0 ? 7 : mode))
                        })) {
                            Text("F1").tag(1); Text("F6").tag(6); Text("F5").tag(5); Text("F0").tag(0)
                        }.pickerStyle(.segmented).frame(maxWidth: 220)
                    }
                    Text("Both apply to Direct3D 12 games only. Capture writes the render passes of the next frame to Documents/capture and its draw list to the log. GPU sync: F1 makes every pass wait for the one before (the default), F6 waits only where the game's barriers ask, F5 makes render passes wait at the fragment stage, F0 has no sync at all (expect flicker; for tests).")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let appID = model.activeEntry?.steamAppID, SteamOwnedLibrary.cloudQuitEnabled {
                    Divider()
                    SteamCloudQuitRow(appID: appID)
                }
                Divider()
                // Red label and symbol; the menu's .primary style would otherwise win.
                Button(role: .destructive) { model.stopGame() } label: {
                    Label("Quit game", systemImage: "stop.circle").foregroundStyle(.red)
                }.tint(.red)
                Text("Closes the running session. Unsaved progress will be lost.").font(.caption).foregroundStyle(.secondary)
                if model.dockGameEnded {
                    Button {
                        LogStore.shared.log("[frontend] closing EmuPC after the Dock game ended")
                        exit(0)
                    } label: {
                        Label("Close EmuPC", systemImage: "checkmark.circle")
                    }
                    Text("The game and Steam have closed, and Steam has saved. EmuPC runs one game each time it is opened: open it again to play.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if model.forceCloseOffered {
                    Button(role: .destructive) {
                        LogStore.shared.log("[frontend] force close: the program ignored the close request; closing EmuPC", level: .error)
                        exit(0)
                    } label: {
                        Label("Force close EmuPC", systemImage: "xmark.octagon").foregroundStyle(.red)
                    }.tint(.red)
                    Text("The game did not respond to Quit game. This closes EmuPC at once: unsaved progress, and settings the game changed in this session, are lost.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(22)
                .foregroundStyle(.primary)
        }
        .scrollIndicators(.visible)
    }
}

struct LibraryLiveLogs: View {
    @ObservedObject private var logs = LogStore.shared
    var body: some View {
        // Rows are coalesced by signature; insertion order isn't recency.
        // Show the latest updates so a repeating wait still looks live.
        GeometryReader { geo in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(logs.entries.sorted { $0.lastTimestamp < $1.lastTimestamp }.suffix(200))) {
                        Text($0.lastRaw).font(.system(size: 9, design: .monospaced)).lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: max(0, geo.size.height - 16), alignment: .topLeading)
            }.defaultScrollAnchor(.bottom).padding(8)
        }.background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous)).foregroundStyle(.white)
            .accessibilityLabel(L("Live diagnostic log"))
    }
}

/// The performance overlay's look, the same in every game (owner, 2026-10-28): its
/// layout, size, background, opacity, labels, colours and how often the figures
/// change. Which figures it shows stays per game (LibraryEntry.overlayFields).
enum OverlayStyle {
    static let layoutKey = "madeiraOverlayLayout", scaleKey = "madeiraOverlayScale"
    static let backgroundKey = "madeiraOverlayBackground", opacityKey = "madeiraOverlayOpacity"
    static let labelsKey = "madeiraOverlayLabels", coloursKey = "madeiraOverlayColours"
    static let refreshKey = "madeiraOverlayRefresh", graphSecondsKey = "madeiraOverlayGraphSeconds"
    /// "grid": up to five cells a row (as first made); "row": one long row; "column": one figure a line.
    static let layouts: [(id: String, name: String)] = [("grid", "Grid"), ("row", "One row"), ("column", "Column")]
    static let backgrounds: [(id: String, name: String)] = [("glass", "Glass"), ("dark", "Dark"), ("clear", "None")]
    /// The figures the overlay can show, in the order of the menu's switches.
    static let fields = ["FPS", "Frame time", "1% lows", "0.1% lows", "Frame graph", "CPU", "GPU", "RAM", "JIT memory", "Swap & donor", "Battery", "Thermal"]
}

/// Frame times from the present path (madeira_frame_times_us, Winios.m) and the
/// figures made from them: the 1% low is the frame rate of the slowest 1% of
/// frames (their mean frame time), the 1% high that of the fastest 1%.
enum FrameTimes {
    static func read(windowMs: UInt32, max: Int = 2048) -> (intervals: [Double], sinceLast: Double) {
        var buffer = [UInt32](repeating: 0, count: max)
        var since: UInt32 = 0
        let n = Int(madeira_frame_times_us(&buffer, Int32(max), windowMs, &since))
        return (buffer.prefix(n).map { Double($0) / 1000 }, Double(since) / 1000)
    }
    /// (1% low, 1% high) in frames a second, nil without enough frames.
    static func onePercent(_ ms: [Double]) -> (low: Double, high: Double)? {
        guard ms.count >= 10 else { return nil }
        let sorted = ms.sorted(), k = max(1, sorted.count / 100)
        let slow = sorted.suffix(k).reduce(0, +) / Double(k), fast = sorted.prefix(k).reduce(0, +) / Double(k)
        guard slow > 0, fast > 0 else { return nil }
        return (1000 / slow, 1000 / fast)
    }
    /// The 0.1% low in frames a second: the slowest 0.1% of frames (at least the
    /// slowest one), nil without enough frames.
    static func pointOnePercentLow(_ ms: [Double]) -> Double? {
        guard ms.count >= 10 else { return nil }
        let k = max(1, ms.count / 1000), slow = ms.sorted().suffix(k).reduce(0, +) / Double(k)
        return slow > 0 ? 1000 / slow : nil
    }
    /// The frame time to show: the mean of the frames presented in the last
    /// `windowMs`, or the time since the last present when that is longer (a stall
    /// still going on). nil when nothing has presented.
    static func current(windowMs: UInt32) -> Double? {
        let (ms, since) = read(windowMs: windowMs, max: 512)
        let mean = ms.isEmpty ? 0 : ms.reduce(0, +) / Double(ms.count)
        let value = max(mean, since > mean ? since : 0)
        return value > 0 ? value : nil
    }
}

/// The frame-time graph: each frame a step as wide as it lasted and as high as its
/// time, newest on the right, so a stall is a plateau as long as the stall; the
/// frame still being made grows at the right edge. Drawn ten times a second.
struct FrameTimeGraph: View {
    let width: CGFloat
    let height: CGFloat
    let scale: CGFloat
    let seconds: Double
    let colours: Bool
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { _ in
            let (ms, since) = FrameTimes.read(windowMs: UInt32(seconds * 1000), max: 1024)
            let sorted = ms.sorted()
            let median = sorted.isEmpty ? 16.7 : sorted[sorted.count / 2]
            let p99 = sorted.isEmpty ? 16.7 : sorted[min(sorted.count - 1, sorted.count * 99 / 100)]
            // The frame still being made, once it is clearly late.
            let pending = since > max(50, median * 2) ? since : 0
            let top = [33.3, 50, 66.7, 100, 200, 500, 1000, 2000, 5000].first(where: { $0 >= max(p99, pending) * 1.15 }) ?? 5000
            ZStack(alignment: .topTrailing) {
                Canvas { context, size in
                    let w = size.width, h = size.height
                    func y(_ v: Double) -> CGFloat { h - CGFloat(min(v, top) / top) * (h - 1) }
                    for guide in [16.7, 33.3] where guide < top {
                        var line = Path(); line.move(to: CGPoint(x: 0, y: y(guide))); line.addLine(to: CGPoint(x: w, y: y(guide)))
                        context.stroke(line, with: .color(.primary.opacity(0.18)), style: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
                    }
                    // Right edge = now; walk back from the newest frame.
                    var steps: [(x0: CGFloat, x1: CGFloat, v: Double)] = []
                    var end = since
                    if pending > 0 { steps.append((w - CGFloat(pending / 1000 / seconds) * w, w, pending)) }
                    for v in ms.reversed() {
                        let x1 = w - CGFloat(end / 1000 / seconds) * w, x0 = w - CGFloat((end + v) / 1000 / seconds) * w
                        if x1 < 0 { break }
                        steps.append((max(0, x0), x1, v)); end += v
                    }
                    guard !steps.isEmpty else { return }
                    var outline = Path(), fill = Path()
                    let ordered = steps.reversed()
                    fill.move(to: CGPoint(x: ordered.first!.x0, y: h))
                    for (i, s) in ordered.enumerated() {
                        if i == 0 { outline.move(to: CGPoint(x: s.x0, y: y(s.v))) } else { outline.addLine(to: CGPoint(x: s.x0, y: y(s.v))) }
                        outline.addLine(to: CGPoint(x: s.x1, y: y(s.v)))
                        fill.addLine(to: CGPoint(x: s.x0, y: y(s.v))); fill.addLine(to: CGPoint(x: s.x1, y: y(s.v)))
                    }
                    fill.addLine(to: CGPoint(x: ordered.last!.x1, y: h)); fill.closeSubpath()
                    context.fill(fill, with: .color(.primary.opacity(0.12)))
                    context.stroke(outline, with: .color(.primary.opacity(0.85)), lineWidth: max(1, scale))
                    // Spikes: frames over twice the median, marked in orange (red over 100 ms) with colours on.
                    if colours {
                        for s in steps where s.v > max(median * 2, 25) {
                            var spike = Path(); spike.move(to: CGPoint(x: s.x0, y: y(s.v))); spike.addLine(to: CGPoint(x: s.x1, y: y(s.v)))
                            spike.move(to: CGPoint(x: s.x0, y: y(s.v))); spike.addLine(to: CGPoint(x: s.x0, y: h))
                            context.stroke(spike, with: .color(s.v > 100 ? .red : .orange), lineWidth: max(1.5, scale * 1.5))
                        }
                    }
                }
                Text(top >= 1000 ? String(format: "%.0f s", top / 1000) : String(format: "%.0f ms", top))
                    .font(.system(size: 8 * scale, weight: .medium, design: .rounded).monospacedDigit())
                    .foregroundStyle(.secondary).padding(.trailing, 2)
            }
            .frame(width: width, height: height)
        }
        .accessibilityHidden(true)
    }
}

struct LibraryMetrics: View {
    @ObservedObject private var model = LibraryModel.shared
    @AppStorage(OverlayStyle.layoutKey) private var layout = "grid"
    @AppStorage(OverlayStyle.scaleKey) private var scale = 1.0
    @AppStorage(OverlayStyle.backgroundKey) private var background = "glass"
    @AppStorage(OverlayStyle.opacityKey) private var opacity = 1.0
    @AppStorage(OverlayStyle.labelsKey) private var labels = true
    @AppStorage(OverlayStyle.coloursKey) private var colours = false
    @AppStorage(OverlayStyle.refreshKey) private var refresh = 1.0
    @AppStorage(OverlayStyle.graphSecondsKey) private var graphSeconds = 4.0
    @State private var lastCount: UInt64 = 0
    @State private var lastTime = Date()
    @State private var tick = 0
    @State private var fps = 0.0
    @State private var onePercent: (low: Double, high: Double)?
    @State private var pointOneLow: Double?
    /// Measured from the present path, like the graph (1000 / FPS hid the slow frames).
    @State private var frameMs: Double?
    @State private var memory = 0
    @State private var battery = -1
    /// iOS lowers clocks from .serious on, so a frame rate that sags after a few
    /// minutes can be told apart from one the game or the runtime caused.
    @State private var thermal = ProcessInfo.processInfo.thermalState
    @State private var cpuMeter = CPUMeter()
    @State private var cpu: (total: Double, top: Double)?
    @State private var lastGPUBusy = 0.0
    @State private var lastGPUBuffers: UInt64 = 0
    @State private var gpu = -1.0
    @State private var gpuFrameMs = 0.0
    /// ml2021: the swap tier's figures (madeira_swap_overlay_stats): MB backed by the
    /// swap file, MB served from the donor pool, the pool's registered size, and the
    /// takes its free-RAM guard refused.
    @State private var swapFileMB = 0
    @State private var donatedMB = 0
    @State private var donorPoolMB = 0
    @State private var donorGuarded = 0
    /// Half-second ticks; the figures change every `refresh` seconds (0.5, 1 or 2).
    private let ticks = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()
    /// ml2021: one cell per figure. A fixed width per cell (the widest value it can show)
    /// keeps the pill from shifting as digits change; monospaced digits keep the value
    /// still within the cell. Label above, value below, hairlines between cells, the
    /// system material behind: no gradients, no custom colours beyond the thermal dot
    /// (and, with Colours on, the frame-rate figures).
    struct Cell: Identifiable {
        let id: String
        let label: String
        let value: String
        let width: CGFloat
        var dot: Color? = nil
        var tint: Color? = nil
    }
    private var s: CGFloat { CGFloat(min(max(scale, 0.5), 2)) }
    private func speed(_ rate: Double) -> Color? {
        guard colours, rate > 0 else { return nil }
        return rate >= 45 ? .green : rate >= 25 ? .yellow : .red
    }
    private var cells: [Cell] {
        var result: [Cell] = []
        if model.overlayFields.contains("FPS") {
            result.append(Cell(id: "fps", label: "FPS", value: String(format: "%.0f", fps), width: 44, tint: speed(fps)))
        }
        if model.overlayFields.contains("Frame time") {
            result.append(Cell(id: "ms", label: "MS", value: frameMs.map { String(format: $0 >= 100 ? "%.0f" : "%.1f", $0) } ?? "–", width: 52))
        }
        if model.overlayFields.contains("1% lows") {
            result.append(Cell(id: "low", label: "1% LOW", value: onePercent.map { String(format: "%.0f", $0.low) } ?? "–", width: 52,
                               tint: onePercent.flatMap { speed($0.low) }))
            result.append(Cell(id: "high", label: "1% HIGH", value: onePercent.map { String(format: "%.0f", $0.high) } ?? "–", width: 54))
        }
        if model.overlayFields.contains("0.1% lows") {
            result.append(Cell(id: "low01", label: "0.1% LOW", value: pointOneLow.map { String(format: "%.0f", $0) } ?? "–", width: 60,
                               tint: pointOneLow.flatMap { speed($0) }))
        }
        if model.overlayFields.contains("CPU") {
            result.append(Cell(id: "cpu", label: "CPU", value: cpu.map { String(format: "%.0f%%", $0.total) } ?? "–", width: 50))
            result.append(Cell(id: "top", label: "TOP", value: cpu.map { String(format: "%.0f%%", $0.top) } ?? "–", width: 50))
        }
        if model.overlayFields.contains("GPU") {
            result.append(Cell(id: "gpu", label: "GPU", value: gpu < 0 ? "–" : String(format: "%.0f%%", gpu), width: 50))
            result.append(Cell(id: "gpums", label: "GPU MS", value: gpu < 0 || gpuFrameMs <= 0 ? "–" : String(format: "%.1f", gpuFrameMs), width: 56))
        }
        if model.overlayFields.contains("RAM") { result.append(Cell(id: "ram", label: "MB", value: "\(memory)", width: 54)) }
        if model.overlayFields.contains("Swap & donor") {
            if donorPoolMB > 0 { result.append(Cell(id: "donor", label: "DONOR", value: "\(donatedMB)", width: 54)) }
            result.append(Cell(id: "swap", label: "SWAP", value: "\(swapFileMB)", width: 54))
        }
        if model.overlayFields.contains("Battery"), battery >= 0 { result.append(Cell(id: "bat", label: "BAT", value: "\(battery)%", width: 50)) }
        if model.overlayFields.contains("Thermal") {
            let (word, dot): (String, Color) = {
                switch thermal {
                case .nominal: return ("Cool", .green)
                case .fair: return ("Warm", .yellow)
                case .serious: return ("Hot", .orange)
                case .critical: return ("Critical", .red)
                @unknown default: return ("–", .gray)
                }
            }()
            result.append(Cell(id: "temp", label: "TEMP", value: word, width: 62, dot: dot))
        }
        return result
    }
    private func value(_ c: Cell) -> some View {
        HStack(spacing: 4 * s) {
            if let dot = c.dot { Circle().fill(dot).frame(width: 6 * s, height: 6 * s) }
            Text(c.value).font(.system(size: 13 * s, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(c.tint ?? .primary)
        }
    }
    private func label(_ c: Cell) -> some View {
        Text(c.label).font(.system(size: 9 * s, weight: .medium, design: .rounded)).tracking(0.6 * s).foregroundStyle(.secondary)
    }
    private func cell(_ c: Cell) -> some View {
        VStack(spacing: 1 * s) {
            if labels { label(c) }
            value(c)
        }
        .frame(width: c.width * s)
    }
    private func row(_ cells: [Cell]) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(cells.enumerated()), id: \.element.id) { index, c in
                if index > 0 { Rectangle().fill(.primary.opacity(0.12)).frame(width: 1, height: (labels ? 20 : 14) * s) }
                cell(c)
            }
        }
    }
    /// The width a row of these cells takes (cells and hairlines).
    private func width(_ cells: [Cell]) -> CGFloat {
        cells.reduce(0) { $0 + $1.width * s } + CGFloat(max(0, cells.count - 1))
    }
    private func graph(width: CGFloat, height: CGFloat) -> some View {
        FrameTimeGraph(width: width, height: height, scale: s, seconds: min(max(graphSeconds, 1), 10), colours: colours)
    }
    @ViewBuilder private var content: some View {
        let all = cells
        let showGraph = model.overlayFields.contains("Frame graph")
        switch layout {
        case "row":
            HStack(spacing: 0) {
                row(all)
                if showGraph {
                    if !all.isEmpty { Rectangle().fill(.primary.opacity(0.12)).frame(width: 1, height: (labels ? 20 : 14) * s).padding(.trailing, 4 * s) }
                    graph(width: 120 * s, height: (labels ? 26 : 18) * s)
                }
            }
        case "column":
            VStack(alignment: .leading, spacing: 3 * s) {
                ForEach(all) { c in
                    HStack(spacing: 8 * s) {
                        if labels { label(c) }
                        Spacer(minLength: 0)
                        value(c)
                    }
                    .frame(width: 112 * s)
                }
                if showGraph { graph(width: 112 * s, height: 34 * s) }
            }
            .padding(.horizontal, 2 * s)
        default:
            // Up to five cells on a row; more wrap onto a second row so the pill stays under the
            // viewport's width instead of truncating.
            let split = all.count > 5 ? (all.count + 1) / 2 : all.count
            let first = Array(all.prefix(split)), second = Array(all.suffix(from: split))
            VStack(spacing: 6 * s) {
                if !first.isEmpty { row(first) }
                if !second.isEmpty { row(second) }
                if showGraph { graph(width: max(width(first), width(second), 150 * s), height: 34 * s) }
            }
        }
    }
    @ViewBuilder private func backdrop<V: View>(_ v: V) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12 * s, style: .continuous)
        switch background {
        case "dark":
            v.background(Color.black.opacity(0.55), in: shape)
                .overlay(shape.strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
                .environment(\.colorScheme, .dark)
        case "clear":
            v.shadow(color: .black.opacity(0.9), radius: 1.5).environment(\.colorScheme, .dark)
        default:
            v.background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(.primary.opacity(0.1), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        }
    }
    var body: some View {
        backdrop(content.padding(.horizontal, 6 * s).padding(.vertical, 6 * s))
        .opacity(min(max(opacity, 0.2), 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(parts.joined(separator: ", "))
            .onAppear {
                lastCount = madeira_shown_frame_count(); lastTime = Date()
                UIDevice.current.isBatteryMonitoringEnabled = model.overlayFields.contains("Battery") || DeviceLoadDiagnostics.isActive
                applyGPUMeter()
            }
            .onDisappear { UIDevice.current.isBatteryMonitoringEnabled = false; madeira_gpu_meter_enable(0) }
            .onChange(of: model.overlayFields) { _, _ in
                UIDevice.current.isBatteryMonitoringEnabled = model.overlayFields.contains("Battery") || DeviceLoadDiagnostics.isActive
                applyGPUMeter()
            }
            .onReceive(ticks) { now in
                tick += 1
                guard tick % max(1, Int((refresh / 0.5).rounded())) == 0 else { return }
                let count = madeira_shown_frame_count(); let dt = now.timeIntervalSince(lastTime)
                let frames = count >= lastCount ? count - lastCount : 0
                fps = Double(frames) / max(0.001, dt); lastCount = count; lastTime = now
                // Over the last ten seconds, so a stall stays in the figure for a while.
                if model.overlayFields.contains("1% lows") { onePercent = FrameTimes.onePercent(FrameTimes.read(windowMs: 10_000).intervals) }
                // 0.1% needs more frames: thirty seconds (the ring holds 2048).
                if model.overlayFields.contains("0.1% lows") { pointOneLow = FrameTimes.pointOnePercentLow(FrameTimes.read(windowMs: 30_000).intervals) }
                if model.overlayFields.contains("Frame time") { frameMs = FrameTimes.current(windowMs: UInt32(max(0.5, refresh) * 1000)) }
                if model.overlayFields.contains("RAM") {
                    var info = task_vm_info_data_t(); var size = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
                    let result = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &size) } }
                    if result == KERN_SUCCESS { memory = Int(info.phys_footprint / 1048576) }
                }
                if model.overlayFields.contains("Battery") {
                    let level = UIDevice.current.batteryLevel
                    battery = level < 0 ? -1 : Int(level * 100)
                }
                let state = ProcessInfo.processInfo.thermalState
                if state != thermal {
                    LogStore.shared.log("[thermal] \(DeviceLoadDiagnostics.thermalName(thermal)) -> \(DeviceLoadDiagnostics.thermalName(state)) at \(String(format: "%.0f", fps)) FPS")
                    thermal = state
                }
                if model.overlayFields.contains("CPU") { cpu = cpuMeter.sample() }
                if model.overlayFields.contains("Swap & donor") {
                    var file: UInt64 = 0, donated: UInt64 = 0, pool: UInt64 = 0, guarded: UInt64 = 0
                    madeira_swap_overlay_stats(&file, &donated, &pool, &guarded)
                    swapFileMB = Int(file); donatedMB = Int(donated); donorPoolMB = Int(pool); donorGuarded = Int(guarded)
                }
                if model.overlayFields.contains("GPU") {
                    let busy = madeira_gpu_meter_busy_seconds(), buffers = madeira_gpu_meter_cmdbufs()
                    let used = max(0, busy - lastGPUBusy)
                    gpu = buffers > lastGPUBuffers ? min(100, used / max(0.001, dt) * 100) : -1
                    gpuFrameMs = frames > 0 ? used * 1000 / Double(frames) : 0
                    lastGPUBusy = busy; lastGPUBuffers = buffers
                }
            }
    }
    /// ml1174: command buffers get a GPU-time handler only while GPU is shown.
    private func applyGPUMeter() {
        madeira_gpu_meter_enable(model.overlayFields.contains("GPU") ? 1 : 0)
        lastGPUBusy = madeira_gpu_meter_busy_seconds(); lastGPUBuffers = madeira_gpu_meter_cmdbufs(); gpu = -1
    }
    private var parts: [String] {
        var result: [String] = []
        if model.overlayFields.contains("FPS") { result.append(String(format: "%.0f FPS", fps)) }
        if model.overlayFields.contains("Frame time") { result.append(frameMs.map { String(format: "%.1f ms", $0) } ?? "— ms") }
        if model.overlayFields.contains("1% lows") {
            result.append(onePercent.map { String(format: "1%% low %.0f, 1%% high %.0f FPS", $0.low, $0.high) } ?? "1% lows —")
        }
        if model.overlayFields.contains("0.1% lows") { result.append(pointOneLow.map { String(format: "0.1%% low %.0f FPS", $0) } ?? "0.1% low —") }
        if model.overlayFields.contains("CPU") {
            result.append(cpu.map { String(format: "CPU %.0f%% (top %.0f%%)", $0.total, $0.top) } ?? "CPU —")
        }
        if model.overlayFields.contains("GPU") {
            if gpu < 0 { result.append("GPU —") }
            else if gpuFrameMs > 0 { result.append(String(format: "GPU %.0f%% (%.1f ms)", gpu, gpuFrameMs)) }
            else { result.append(String(format: "GPU %.0f%%", gpu)) }
        }
        if model.overlayFields.contains("RAM") { result.append("\(memory) MB") }
        // The memory games' code runs from; "FULL" once a DLL did not fit (JITPoolMeter).
        if model.overlayFields.contains("JIT memory") { result.append(JITPoolMeter.text(JITPoolMeter.current) ?? "JIT —") }
        if model.overlayFields.contains("Swap & donor") {
            // RAM above is the app's own footprint; donated memory is billed to the
            // extension's ledger, so it is shown beside it rather than added to it.
            if donorPoolMB > 0 {
                result.append(donorGuarded > 0 ? "Donated \(donatedMB)/\(donorPoolMB) MB (\(donorGuarded) guarded)"
                                               : "Donated \(donatedMB)/\(donorPoolMB) MB")
            }
            result.append("Swap \(swapFileMB) MB")
        }
        if model.overlayFields.contains("Battery"), battery >= 0 { result.append("\(battery)%") }
        if model.overlayFields.contains("Thermal") {
            switch thermal {
            case .nominal: result.append("Cool")
            case .fair: result.append("Warm")
            case .serious: result.append("Hot")
            case .critical: result.append("Critical")
            @unknown default: break
            }
        }
        return result
    }
}

/// ml1174: CPU load for the performance overlay, from the process's thread
/// times. `total` is the CPU time since the previous sample as a share of all
/// cores; `top` is the busiest thread's share of one core, which shows a game
/// held back by one thread while the total stays low.
final class CPUMeter {
    private var last: [UInt64: Double] = [:]
    private var lastWall = 0.0
    private let cores = Double(max(1, ProcessInfo.processInfo.activeProcessorCount))

    /// nil on the first call, and when the threads cannot be read.
    func sample() -> (total: Double, top: Double)? {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return nil }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)),
                          vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        }
        let wall = CACurrentMediaTime()
        var now: [UInt64: Double] = [:]
        var sum = 0.0, top = 0.0
        for i in 0..<Int(count) {
            let thread = list[i]
            defer { mach_port_deallocate(mach_task_self_, thread) }
            var ident = thread_identifier_info_data_t()
            var identCount = mach_msg_type_number_t(MemoryLayout<thread_identifier_info_data_t>.size / MemoryLayout<natural_t>.size)
            var basic = thread_basic_info_data_t()
            var basicCount = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
            let identResult = withUnsafeMutablePointer(to: &ident) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(identCount)) {
                    thread_info(thread, thread_flavor_t(THREAD_IDENTIFIER_INFO), $0, &identCount)
                }
            }
            let basicResult = withUnsafeMutablePointer(to: &basic) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) {
                    thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &basicCount)
                }
            }
            guard identResult == KERN_SUCCESS, basicResult == KERN_SUCCESS else { continue }
            let seconds = Double(basic.user_time.seconds + basic.system_time.seconds)
                + Double(basic.user_time.microseconds + basic.system_time.microseconds) / 1e6
            now[ident.thread_id] = seconds
            if let before = last[ident.thread_id] {
                let used = max(0, seconds - before)
                sum += used; top = max(top, used)
            }
        }
        let interval = wall - lastWall
        let first = last.isEmpty
        last = now; lastWall = wall
        guard !first, interval > 0 else { return nil }
        return (min(100, sum / interval / cores * 100), min(100, top / interval * 100))
    }
}

// A key window is required for UIKit text input; the rendering placeholder lives
// beneath separate presentation and control windows and cannot reliably own it.
enum LibraryKeyboard {
    static var window: UIWindow?
    static weak var previous: UIWindow?
    static var input: LibraryKeyInput?
    static func show() {
        // MADEIRA_FRONTEND_KEYBOARD=0: the game view's own keyboard instead.
        if !MadeiraConfig.flag("MADEIRA_FRONTEND_KEYBOARD") { MetalBackedView.toggleKeyboard(); return }
        guard window == nil, let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive }) else { return }
        previous = scene.windows.first(where: { $0.isKeyWindow })
        let w = LibraryKeyboardWindow(windowScene: scene)
        w.windowLevel = .normal + 102; w.backgroundColor = .clear
        let controller = UIViewController(); controller.view.backgroundColor = .clear
        w.rootViewController = controller
        let v = LibraryKeyInput(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        controller.view.addSubview(v); input = v; window = w
        w.makeKeyAndVisible(); v.becomeFirstResponder()
        fputs("[frontend-keyboard] key-window input activated\n", stderr)
    }
    static func hide() {
        HardwareInput.shared.cancelPaste()
        if window != nil { fputs("[frontend-keyboard] key-window input deactivated\n", stderr) }
        input?.releaseModifiers(); input?.resignFirstResponder(); window?.isHidden = true
        window = nil; input = nil; previous?.makeKey(); previous = nil
    }
}
final class LibraryKeyboardWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
}
final class LibraryKeyInput: UIView, UIKeyInput {
    override var keyCommands: [UIKeyCommand]? {
        let command = UIKeyCommand(input: "v", modifierFlags: .command, action: #selector(paste(_:)))
        command.wantsPriorityOverSystemBehavior = true
        return [command]
    }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) { return HardwareInput.shared.canPaste && UIPasteboard.general.hasStrings }
        return super.canPerformAction(action, withSender: sender)
    }
    override func paste(_ sender: Any?) {
        HardwareInput.shared.pasteClipboard()
    }

    var hasText: Bool { true }
    override var canBecomeFirstResponder: Bool { true }
    private var held = Set<Int32>()
    private weak var accessoryRow: UIStackView?
    var keyboardType: UIKeyboardType { get { .asciiCapable } set {} }
    var autocorrectionType: UITextAutocorrectionType { get { .no } set {} }
    var autocapitalizationType: UITextAutocapitalizationType { get { .none } set {} }
    private lazy var accessoryBar = makeAccessoryBar()
    override var inputAccessoryView: UIView? { accessoryBar }
    private func makeAccessoryBar() -> UIView {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 650, height: 52)); scroll.backgroundColor = .secondarySystemBackground
        let row = UIStackView(); row.axis = .horizontal; row.spacing = 5
        accessoryRow = row
        for (title, key) in [("Paste", -1), ("Esc", 0x1b), ("Ctrl", 0x11), ("Shift", 0x10), ("Alt", 0x12), ("Tab", 0x09), ("Enter", 0x0d), ("←", 0x25), ("↑", 0x26), ("↓", 0x28), ("→", 0x27), ("Done", 0)] {
            let button = UIButton(type: .system); button.configuration = .tinted(); button.setTitle(title, for: .normal)
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
            button.addAction(UIAction { [weak self, weak button] _ in
                guard let self else { return }
                if key == -1 { HardwareInput.shared.pasteClipboard(); return }
                HardwareInput.shared.cancelPaste()
                let vk = Int32(key)
                if key == 0 { LibraryKeyboard.hide() }
                else if [0x10, 0x11, 0x12].contains(key) {
                    if self.held.contains(vk) { self.held.remove(vk); winios_post_key(vk, 0) }
                    else { self.held.insert(vk); winios_post_key(vk, 1) }
                    button?.isSelected = self.held.contains(vk)
                } else { self.press(vk) }
            }, for: .touchUpInside)
            row.addArrangedSubview(button)
        }
        scroll.addSubview(row); row.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([row.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8), row.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8), row.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 4), row.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -4), row.heightAnchor.constraint(equalToConstant: 44)])
        return scroll
    }
    private func press(_ vk: Int32) { winios_post_key(vk, 1); winios_post_key(vk, 0) }
    func insertText(_ text: String) {
        if HardwareInput.shared.handlesTyping { return }
        HardwareInput.shared.cancelPaste()
        for ch in text {
            guard let (vk, shift) = MetalBackedView.vkForChar(ch) else { continue }
            let temporary = shift && !held.contains(0x10)
            if temporary { winios_post_key(0x10, 1) }; press(vk); if temporary { winios_post_key(0x10, 0) }
        }
    }
    func deleteBackward() {
        if !HardwareInput.shared.handlesTyping { HardwareInput.shared.cancelPaste(); press(0x08) }
    }
    func releaseModifiers() {
        for key in held { winios_post_key(key, 0) }
        held.removeAll()
        for case let button as UIButton in accessoryRow?.arrangedSubviews ?? [] { button.isSelected = false }
    }
}

/// A desktop session (the Desktop entry) draws through Winios's compositor view,
/// a plain UIView the native side adds straight onto the app window, above the
/// SwiftUI root view, and never hides. The game view (MetalHostView) is hidden
/// when a session ends; the compositor was not, so the ended session's frozen
/// desktop covered the library. The library hides that view when the session
/// ends and shows it again when the next one begins. [library-surface] logs
/// both. MADEIRA_LIBRARY_HIDE_ENDED_DESKTOP=0 leaves it alone.
enum EndedSessionSurface {
    private static var watch: AnyCancellable?
    private static var hiddenByUs = false

    @MainActor static func install() {
        guard watch == nil else { return }
        watch = LibraryModel.shared.$current.receive(on: DispatchQueue.main).sink { current in
            MainActor.assumeIsolated {
                if current == nil { hide(reason: "session-ended") } else { show() }
            }
        }
    }

    @MainActor static func hide(reason: String) {
        guard MadeiraConfig.flag("MADEIRA_LIBRARY_HIDE_ENDED_DESKTOP"), LibraryModel.shared.enabled,
              LibraryModel.shared.current == nil, wine_process_is_running() == 0 else { return }
        guard winios_compositor_set_hidden(1) != 0 else { return }
        hiddenByUs = true
        LogStore.shared.log("[library-surface] hid ended desktop reason=\(reason)")
    }

    @MainActor static func show() {
        guard hiddenByUs else { return }
        hiddenByUs = false
        _ = winios_compositor_set_hidden(0)
        LogStore.shared.log("[library-surface] desktop shown for the new session")
    }
}

// MARK: - Starting screen motion

/// The starting screen's staged entrance: each part fades in from a small offset
/// and scale, 70 ms after the one before it. Reduce Motion only fades.
struct LaunchEntrance: ViewModifier {
    var visible: Bool
    var step: Int
    var rise = CGSize(width: 0, height: 12)
    var scale: CGFloat = 1
    /// Under the launch flood: in place at once, never moving (the flood measures the
    /// cover's frame and lands on it).
    var still = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        let settled = visible || reduceMotion || still
        content.opacity(visible || still ? 1 : 0)
            .scaleEffect(settled ? 1 : scale)
            .offset(settled ? .zero : rise)
            .animation(still ? nil : reduceMotion ? .easeOut(duration: 0.2)
                                    : .spring(response: 0.62, dampingFraction: 0.84).delay(0.08 + Double(step) * 0.07),
                       value: visible)
    }
}

/// A rounded rectangle moving from one frame to another as `progress` goes 0 → 1
/// (a spring may carry it past 1). `blob` rounds it towards a pill mid-flight.
private struct LaunchFloodShape: Shape {
    var from: CGRect
    var to: CGRect
    var fromCorner: CGFloat
    var toCorner: CGFloat
    var blob: Bool
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }
    func path(in _: CGRect) -> Path {
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * progress }
        let r = CGRect(x: mix(from.minX, to.minX), y: mix(from.minY, to.minY),
                       width: max(1, mix(from.width, to.width)), height: max(1, mix(from.height, to.height)))
        var corner = fromCorner + (toCorner - fromCorner) * min(max(progress, 0), 1)
        if blob {
            let swell = max(0, sin(.pi * min(max(progress, 0), 1)))
            corner += (min(r.width, r.height) * 0.42 - corner) * swell
        }
        return Path(roundedRect: r, cornerRadius: min(corner, min(r.width, r.height) / 2), style: .continuous)
    }
}

/// Play → starting screen, after DroidDeck's launch flood, in a window of its own above
/// every other one, driven by Core Animation so that the app's main thread (busy
/// starting the session) cannot make it stutter.
///
/// The press puts the starting screen up at once (LibraryModel.prepare), fully drawn
/// and without its own entrance, underneath this window. Here the button's colour grows
/// out of the button and fills the screen, darkening at once; then it gathers into the
/// cover's frame with the cover art and the cover's shadow coming in, while the
/// backdrop (the same hero image the starting screen shows) fades in and settles from a
/// slight zoom around it. Once both have landed the window dissolves onto the starting
/// screen, which shows the same pixels, so only its text and buttons fade in. When no
/// start follows the press it shrinks back into the button. MADEIRA_LAUNCH_FLOOD=0
/// turns it off; Reduce Motion skips it.
@MainActor final class LaunchCurtain: ObservableObject {
    static let shared = LaunchCurtain()
    private static let ink = UIColor(white: 0.06, alpha: 1)
    private var window: UIWindow?
    private var holder: UIView?      // the flood's frame and the cover's shadow
    private var flood: UIView?       // its colour, corners and the cover art
    private var spinner: UIActivityIndicatorView?
    private var heroView: UIImageView?
    private var origin: CGRect = .zero
    private var started = Date()
    private var gatherStarted = Date()
    /// The artwork the flood carries, for the starting screen too (the same pixels, so
    /// the hand-over changes nothing and waits for no download).
    @Published private(set) var coverImage: UIImage?
    @Published private(set) var heroImage: UIImage?
    private var imageAppID: Int?
    private var watch: Task<Void, Never>?
    private let enabled = MadeiraConfig.flag("MADEIRA_LAUNCH_FLOOD")   // 0: the starting screen fades in without growing out of the Play button

    /// The flood is up and has not been handed a cover yet.
    private(set) var covering = false
    /// The flood has not filled the screen yet: the starting screen under it stays hidden.
    @Published private(set) var hidesStartingScreen = false
    private var gather: UIViewPropertyAnimator?
    /// Where the starting screen's cover is now: its layout can still move while the
    /// flood gathers (status lines arriving), and the flood lands where it ends up.
    private var latestTarget: CGRect = .zero
    func track(_ frame: CGRect) {
        guard window != nil else { return }
        latestTarget = frame
        // Mid-gather, a move blends into the running animation (UIKit animations of the
        // same property are additive), so the flood bends to the new frame instead of
        // landing and then correcting.
        if let gather, gather.isRunning, let h = holder {
            let left = max(0.15, Double(1 - gather.fractionComplete) * gather.duration)
            UIViewPropertyAnimator(duration: left, dampingRatio: 1) { h.frame = frame }.startAnimation()
        }
    }

    func cover(for appID: Int?) -> UIImage? { appID != nil && appID == imageAppID ? coverImage : nil }
    func hero(for appID: Int?) -> UIImage? { appID != nil && appID == imageAppID ? heroImage : nil }

    private func fetch(_ url: URL?, into keyPath: ReferenceWritableKeyPath<LaunchCurtain, UIImage?>, appID: Int) {
        guard let url else { return }
        Task { [weak self] in
            guard let fetched = try? await URLSession.shared.data(from: url), let img = UIImage(data: fetched.0),
                  let self, self.imageAppID == appID else { return }
            self[keyPath: keyPath] = img
            if keyPath == \LaunchCurtain.heroImage, let hv = self.heroView, hv.image == nil { hv.image = img }
        }
    }

    func begin(from frame: CGRect, appID: Int?, artwork: URL?) {
        guard enabled, !UIAccessibility.isReduceMotionEnabled, window == nil, !frame.isEmpty,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }) else { return }
        let w = UIWindow(windowScene: scene)
        w.frame = scene.coordinateSpace.bounds
        w.windowLevel = .normal + 150; w.backgroundColor = .clear
        let root = UIViewController(); root.view.backgroundColor = .clear
        w.rootViewController = root; w.isHidden = false   // never made key
        let h = UIView(frame: frame)
        h.layer.shadowColor = UIColor.black.cgColor; h.layer.shadowOpacity = 0
        let v = UIView(frame: h.bounds)
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        v.backgroundColor = .tintColor
        v.layer.cornerCurve = .continuous; v.clipsToBounds = true
        h.addSubview(v); root.view.addSubview(h)
        window = w; holder = h; flood = v; origin = frame; started = Date(); covering = true; latestTarget = .zero
        hidesStartingScreen = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.hidesStartingScreen = false }
        if let appID, appID != imageAppID {
            imageAppID = appID; coverImage = nil; heroImage = nil
            fetch(artwork, into: \.coverImage, appID: appID)
            fetch(SteamLaunchBackdrop.hero(appID), into: \.heroImage, appID: appID)
        } else if appID == nil {
            imageAppID = nil; coverImage = nil; heroImage = nil
        }
        let full = w.bounds.insetBy(dx: -2, dy: -2)
        let blob = CAKeyframeAnimation(keyPath: "cornerRadius")
        blob.values = [14, 56, 0]; blob.keyTimes = [0, 0.4, 1]; blob.duration = 0.5
        blob.timingFunctions = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeInEaseOut)]
        v.layer.cornerRadius = 0
        v.layer.add(blob, forKey: "blob")
        UIViewPropertyAnimator(duration: 0.55, dampingRatio: 0.8) { h.frame = full }.startAnimation()
        UIViewPropertyAnimator(duration: 0.2, curve: .easeOut) { v.backgroundColor = Self.ink }.startAnimation()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, self.covering, let root = self.window?.rootViewController?.view else { return }
            let s = UIActivityIndicatorView(style: .medium); s.color = .white
            s.center = CGPoint(x: root.bounds.midX, y: root.bounds.midY); s.alpha = 0
            root.addSubview(s); s.startAnimating(); self.spinner = s
            UIView.animate(withDuration: 0.3) { s.alpha = 1 }
        }
        watch = Task { [weak self] in await self?.watchStart() }
        fputs("[launch-curtain] flood from \(Int(frame.midX)),\(Int(frame.midY))\n", stderr)
    }

    /// How the starting screen draws its cover, for the flood to land looking the same.
    struct CoverStyle {
        var corner: CGFloat
        var shadowOpacity: Float
        var shadowRadius: CGFloat
        var shadowOffset: CGSize
    }

    /// The starting screen is laid out: once the flood has filled the screen, gather into
    /// its cover. `landed` runs when the flood sits on the cover, before the dissolve.
    func handOff(to cover: CGRect, style: CoverStyle, landed: @escaping () -> Void) {
        guard covering, let v = flood, let h = holder, let root = window?.rootViewController?.view else { landed(); return }
        covering = false
        let wait = max(0, 0.55 - Date().timeIntervalSince(started))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.gatherStarted = Date()
            if let s = self.spinner { UIView.animate(withDuration: 0.15) { s.alpha = 0 } }
            // The backdrop, under the flood: black, the hero image settling from a slight
            // zoom, and the starting screen's dimming over it.
            let back = UIView(frame: root.bounds); back.backgroundColor = .black
            let hv = UIImageView(image: self.heroImage)
            hv.frame = back.bounds; hv.contentMode = .scaleAspectFill; hv.clipsToBounds = true
            hv.alpha = 0; hv.transform = CGAffineTransform(scaleX: 1.12, y: 1.12)
            let dim = UIView(frame: back.bounds); dim.backgroundColor = UIColor.black.withAlphaComponent(0.65)
            back.addSubview(hv); back.addSubview(dim)
            root.insertSubview(back, belowSubview: h)
            self.heroView = hv
            UIView.animate(withDuration: 0.6, delay: 0.05, options: [.curveEaseOut]) { hv.alpha = 1 }
            UIView.animate(withDuration: 1.0, delay: 0, options: [.curveEaseOut]) { hv.transform = .identity }

            let screen = root.bounds
            let target = cover.isEmpty ? CGRect(x: screen.midX - 60, y: screen.midY - 90, width: 120, height: 180) : cover
            var art: UIImageView?
            if let image = self.coverImage {
                let iv = UIImageView(image: image)
                iv.contentMode = .scaleAspectFill; iv.frame = v.bounds; iv.alpha = 0
                iv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                v.addSubview(iv); art = iv
            }
            // The cover's shadow comes in as the flood nears the cover.
            h.layer.shadowRadius = style.shadowRadius; h.layer.shadowOffset = style.shadowOffset
            h.layer.shadowOpacity = style.shadowOpacity
            let shadow = CABasicAnimation(keyPath: "shadowOpacity")
            shadow.fromValue = 0; shadow.toValue = style.shadowOpacity
            shadow.beginTime = CACurrentMediaTime() + 0.3; shadow.duration = 0.32
            shadow.fillMode = .backwards
            h.layer.add(shadow, forKey: "shadow")
            let gather = UIViewPropertyAnimator(duration: 0.62, controlPoint1: CGPoint(x: 0.6, y: 0), controlPoint2: CGPoint(x: 0.15, y: 1)) {
                h.frame = target; v.layer.cornerRadius = style.corner
            }
            gather.addCompletion { [weak self] _ in guard let self else { return }; self.gather = nil; self.settle(on: self.latestTarget.isEmpty ? target : self.latestTarget, landed: landed) }
            self.gather = gather
            gather.startAnimation()
            // The art comes in over the second half, once the flood is near the cover's size.
            if let art { UIView.animate(withDuration: 0.22, delay: 0.3, options: [.curveEaseOut]) { art.alpha = 1 } }
        }
    }

    /// The gather reached `target`. If the cover moved meanwhile, follow it; then let the
    /// backdrop finish settling and dissolve onto the starting screen.
    private func settle(on target: CGRect, landed: @escaping () -> Void) {
        guard let h = holder else { landed(); close(); return }
        let now = latestTarget
        let at = h.layer.presentation()?.frame ?? h.frame
        let moved = !now.isEmpty && (abs(now.midX - at.midX) > 1 || abs(now.midY - at.midY) > 1
                                     || abs(now.width - at.width) > 1 || abs(now.height - at.height) > 1)
        if moved {
            let follow = UIViewPropertyAnimator(duration: 0.3, curve: .easeOut) { h.frame = now }
            follow.addCompletion { [weak self] _ in self?.settle(on: now, landed: landed) }
            follow.startAnimation()
            return
        }
        landed()
        let rest = max(0.05, 1.0 - Date().timeIntervalSince(gatherStarted))
        DispatchQueue.main.asyncAfter(deadline: .now() + rest) { [weak self] in
            UIView.animate(withDuration: 0.32, delay: 0, options: [.curveEaseInOut]) { self?.window?.alpha = 0 }
                completion: { _ in self?.close() }
        }
    }

    private func retract() {
        guard covering, let v = flood, let h = holder else { return }
        covering = false
        if let s = spinner { UIView.animate(withDuration: 0.15) { s.alpha = 0 } }
        let back = UIViewPropertyAnimator(duration: 0.45, dampingRatio: 1) { [origin] in
            h.frame = origin; v.layer.cornerRadius = 14; v.backgroundColor = .tintColor
        }
        back.addCompletion { [weak self] _ in
            UIView.animate(withDuration: 0.15) { self?.window?.alpha = 0 } completion: { _ in self?.close() }
        }
        back.startAnimation()
    }

    private func close() {
        watch?.cancel(); watch = nil
        window?.isHidden = true; window = nil; holder = nil; flood = nil; spinner = nil; heroView = nil; covering = false
        gather = nil; hidesStartingScreen = false
    }

    /// No start after the press: retract. A start whose starting screen never hands over:
    /// gather to the middle and fade.
    private func watchStart() async {
        let model = LibraryModel.shared
        while !Task.isCancelled, covering {
            try? await Task.sleep(for: .milliseconds(200))
            guard covering else { return }
            let t = Date().timeIntervalSince(started)
            if model.cloudNotice != nil || model.error != nil { retract(); return }
            if !model.startingScreen && model.current == nil && model.startingJIT == nil && t > 2.5 { retract(); return }
            if t > 4 { handOff(to: .zero, style: CoverStyle(corner: 14, shadowOpacity: 0, shadowRadius: 0, shadowOffset: .zero), landed: {}); return }
        }
    }
}

/// EmuPC: the 32-bit OpenGL and Direct3D 8 acceptance tests (tests/x86) as
/// library games, so they start with Play (JIT included) and log per run. The
/// programs are copied from the bundle's i386-windows to C:\EmuPC Tests.
enum GraphicsTests {
    static let programs = [("gl-x86.exe", "Test: OpenGL"), ("d3d8-cube-x86.exe", "Test: Direct3D 8"), ("gl33-x64.exe", "Test: OpenGL 3.3")]

    static func add(to model: LibraryModel) {
        guard let resources = Bundle.main.resourceURL else { return }
        let folder = LibraryModel.drive.appendingPathComponent("EmuPC Tests", isDirectory: true)
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for (file, title) in programs {
            let mesa = file == "gl33-x64.exe"   // tests/x64/build-gl33.sh, beside Mesa's driver
            let source = resources.appendingPathComponent(mesa ? "x86_64-opengl" : "i386-windows").appendingPathComponent(file)
            guard fm.fileExists(atPath: source.path) else { continue }
            let target = folder.appendingPathComponent(file)
            try? fm.removeItem(at: target)
            do {
                try fm.copyItem(at: source, to: target)
                var entry = try LibraryModel.inspect(target)
                entry.title = title
                if mesa { entry.newerOpenGL = true }
                if let old = model.entries.first(where: { $0.relativePath == entry.relativePath }) { entry.id = old.id }
                model.save(entry)
                LogStore.shared.log("[graphics-tests] added \(title)")
            } catch {
                LogStore.shared.log("[graphics-tests] \(file): \(error.localizedDescription)")
            }
        }
    }
}

// MARK: - Launch arguments are command lines, not prose

/// iOS Smart Punctuation turns `--` into an em dash and straight quotes into
/// curly ones, which breaks flags such as `--rendering-driver opengl3` and
/// quoted paths.
enum LaunchArgumentText {
    static func valid(_ text: String) -> Bool {
        guard text.utf8.count < 4096 else { return false }
        var quoted = false, inToken = false, tokens = 0, slashes = 0
        for byte in text.utf8 {
            if (byte < 32 && byte != 9) || byte == 127 { return false }
            if byte == 34 && slashes % 2 == 0 { quoted.toggle() }
            if !quoted && (byte == 32 || byte == 9) { inToken = false }
            else if !inToken { tokens += 1; inToken = true }
            slashes = byte == 92 ? slashes + 1 : 0
        }
        return !quoted && tokens <= 64
    }

    static func plain(_ s: String) -> String {
        var out = s
        for (from, to) in [("\u{2014}", "--"), ("\u{2013}", "--"), ("\u{2212}", "-"),
                           ("\u{201C}", "\""), ("\u{201D}", "\""), ("\u{201E}", "\""),
                           ("\u{2018}", "'"), ("\u{2019}", "'")] {
            out = out.replacingOccurrences(of: from, with: to)
        }
        return out
    }
}

extension Binding where Value == String {
    var plainLaunchArguments: Binding<String> {
        Binding(get: { LaunchArgumentText.plain(wrappedValue) },
                set: { wrappedValue = LaunchArgumentText.plain($0) })
    }
}

/// Finds the UIKit text view behind a SwiftUI TextField and turns off smart
/// dashes and quotes on it (SwiftUI has no modifier for these traits).
private struct SmartPunctuationOff: UIViewRepresentable {
    final class Probe: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            DispatchQueue.main.async { [weak self] in self?.apply() }
        }
        func apply() {
            var node: UIView? = superview
            for _ in 0..<4 {
                guard let n = node else { break }
                if Self.disable(in: n) { return }
                node = n.superview
            }
        }
        static func disable(in view: UIView) -> Bool {
            if let t = view as? UITextView {
                t.smartDashesType = .no; t.smartQuotesType = .no; t.smartInsertDeleteType = .no
                return true
            }
            if let t = view as? UITextField {
                t.smartDashesType = .no; t.smartQuotesType = .no; t.smartInsertDeleteType = .no
                return true
            }
            return view.subviews.contains { disable(in: $0) }
        }
    }
    func makeUIView(context: Context) -> Probe { let p = Probe(); p.isUserInteractionEnabled = false; return p }
    func updateUIView(_ uiView: Probe, context: Context) { DispatchQueue.main.async { uiView.apply() } }
}

extension View {
    func smartPunctuationOff() -> some View {
        background(SmartPunctuationOff().frame(width: 0, height: 0))
    }
}


// MARK: - EmuPC issue #4: iPhone Duo tab buttons

/// On near-square iPhone screens (the iPhone Duo, 466x678 points) iOS puts the tab
/// bar into the navigation bar's side rail, and the reporter's taps there did
/// nothing. `env.MADEIRA_CUSTOM_TABS = 1/0` forces it either way.
@MainActor
enum CompactTabs {
    static let on: Bool = {
        if let v = MadeiraConfig.get("env.MADEIRA_CUSTOM_TABS") { return v == "1" }
        guard UIDevice.current.userInterfaceIdiom == .phone,
              let size = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.screen.bounds.size }).first
        else { return false }
        let ratio = max(size.width, size.height) / max(1, min(size.width, size.height))
        let on = ratio < 1.75
        LogStore.shared.log("[tabs] issue4 screen \(Int(size.width))x\(Int(size.height)) ratio \(String(format: "%.2f", ratio)) -> \(on ? "EmuPC tab buttons" : "system tab bar")")
        return on
    }()

    /// Logs which view each of the first touches lands on (window coordinates), so a
    /// log shows what takes taps meant for the side rail.
    @MainActor static func installTouchLog() {
        guard on, logger == nil,
              let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .flatMap(\.windows).first(where: { $0.isKeyWindow }) else { return }
        let r = TouchLogRecognizer()
        window.addGestureRecognizer(r)
        logger = r
    }
    @MainActor private static var logger: TouchLogRecognizer?

    final class TouchLogRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
        private var logged = 0
        init() {
            super.init(target: nil, action: nil)
            cancelsTouchesInView = false; delaysTouchesBegan = false; delaysTouchesEnded = false
            delegate = self
        }
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            if logged < 80, let t = touches.first, let w = view as? UIWindow {
                logged += 1
                let p = t.location(in: w)
                var chain: [String] = []; var v = t.view
                while let x = v, chain.count < 5 { chain.append(NSStringFromClass(type(of: x))); v = x.superview }
                let others = w.windowScene?.windows.filter { $0 !== w && !$0.isHidden && $0.windowLevel > w.windowLevel }
                    .map { "\(NSStringFromClass(type(of: $0)))@\(Int($0.windowLevel.rawValue))" } ?? []
                LogStore.shared.log("[tabs] issue4 touch \(Int(p.x)),\(Int(p.y)) in \(Int(w.bounds.width))x\(Int(w.bounds.height)) -> \(chain.joined(separator: " < ")) | windows above: \(others.joined(separator: ", "))")
            }
            state = .failed
        }
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}

/// A round glass button beside CompactTabBar for what the toolbar holds elsewhere.
struct CompactBarButton: ViewModifier {
    func body(content: Content) -> some View {
        content
            .labelStyle(.iconOnly)
            .font(.system(size: 19, weight: .semibold))
            .foregroundStyle(Color.primary)
            .frame(width: 54, height: 54)
            .background(.ultraThinMaterial, in: Circle())
            .overlay(Circle().strokeBorder(.primary.opacity(0.1), lineWidth: 0.5))
            .contentShape(Circle())
            .shadow(color: .black.opacity(0.2), radius: 8, y: 3)
    }
}

/// EmuPC's own Library / Download games / Settings buttons, used where the system
/// tab bar would sit in the side rail (CompactTabs).
struct CompactTabBar: View {
    let tab: Int
    let select: (Int) -> Void
    private let items: [(tag: Int, symbol: String, name: String)] = [
        (0, "square.grid.2x2.fill", "Library"), (2, "arrow.down.circle.fill", "Download games"), (3, "puzzlepiece.extension.fill", "Mods"), (1, "gearshape.fill", "Settings")]
    var body: some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.tag) { item in
                Button { select(item.tag) } label: {
                    Image(systemName: item.symbol)
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(tab == item.tag ? Color.accentColor : Color.primary)
                        .frame(width: 68, height: 46)
                        .background(tab == item.tag ? Color.primary.opacity(0.1) : .clear, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.name)
                .accessibilityAddTraits(tab == item.tag ? .isSelected : [])
            }
        }
        .padding(4)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.primary.opacity(0.1), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.2), radius: 8, y: 3)
    }
}

/// EmuPC: the tab bar shrinks while scrolling down (iOS 26 and later).
struct TabBarMinimizes: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.tabBarMinimizeBehavior(on ? .onScrollDown : .never)
        } else {
            content
        }
    }
}

/// EmuPC: the top of the Library, App Store style: the last game played as a large
/// banner with Play and Details, then a shelf of the other games played lately.
struct LibraryHome: View {
    let width: CGFloat
    let play: (LibraryEntry) -> Void
    let open: (LibraryEntry) -> Void
    @ObservedObject private var model = LibraryModel.shared
    @ObservedObject private var theme = ThemeSettings.shared

    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @ObservedObject private var steamGames = SteamGamesModel.shared
    @State private var appeared = false
    @State private var flip: Double = 0
    @State private var coverFrame: CGRect = .zero
    @State private var launching: LibraryEntry?
    @ObservedObject private var gameTheme = GameTheme.shared
    @ObservedObject private var replay = PlayReplay.shared
    @State private var heroVisible = true

    /// Games to show, newest play first: games added by hand, and installed Steam games with
    /// the date Steam keeps. With no play dates at all, installed games ("Ready to play").
    private var recent: (games: [(entry: LibraryEntry, played: Date?)], played: Bool) { Self.recentGames() }

    @MainActor static func recentGames() -> (games: [(entry: LibraryEntry, played: Date?)], played: Bool) {
        let model = LibraryModel.shared, steam = SteamOwnedLibrary.shared, steamGames = SteamGamesModel.shared
        var out: [(entry: LibraryEntry, played: Date?)] = []
        var seen = Set<Int>()
        for game in steamGames.games where game.installed {
            seen.insert(game.id)
            let steamPlayed = steam.playtime[game.id].flatMap { $0.lastPlayed > 0 ? Date(timeIntervalSince1970: TimeInterval($0.lastPlayed)) : nil }
            var entry = model.entries.first { $0.steamAppID == game.id }
                ?? { var e = LibraryEntry(title: game.name, relativePath: game.library + "/common/" + game.installDir, bits: 0)
                     e.steamAppID = game.id; return e }()
            entry.relativePath = game.library + "/common/" + game.installDir
            out.append((entry, [entry.lastPlayed, steamPlayed].compactMap { $0 }.max()))
        }
        for entry in model.entries where entry.desktop != true && entry.listedInLibrary && entry.bigPicture != true {
            if entry.steamAppID != nil { continue }   // Steam games come from the installed list above
            out.append((entry, entry.lastPlayed))
        }
        let dated = out.filter { $0.played != nil }.sorted { $0.played! > $1.played! }
        if !dated.isEmpty { return (Array(dated.prefix(11)), true) }
        return (Array(out.sorted { $0.entry.title.localizedCaseInsensitiveCompare($1.entry.title) == .orderedAscending }.prefix(11)), false)
    }

    /// What the banner's height follows (LibraryGridFixed.hero): empty when there is no banner.
    @MainActor static func signature() -> String {
        let list = recentGames()
        guard !list.games.isEmpty else { return "" }
        return "\(list.played)|" + list.games.map { $0.entry.title }.joined(separator: "|")
    }

    /// A Steam game's full entry (size, known fixes) is made when it is opened or played.
    private func full(_ entry: LibraryEntry) -> LibraryEntry {
        if let id = entry.steamAppID, let game = steamGames.games.first(where: { $0.id == id }) {
            return model.steamEntry(game, title: entry.title)
        }
        return entry
    }

    var body: some View {
        let list = recent
        let games = Array(list.games.prefix(11))
        if let hero = games.first {
            VStack(alignment: .leading, spacing: 18) {
                // Replay season (PlayReplay.swift): Replay is the banner, and the game it
                // would have shown leads the shelf.
                if let stats = replay.heroStats {
                    replayBanner(stats)
                } else {
                    banner(hero.entry, played: hero.played, eyebrow: list.played ? "CONTINUE PLAYING" : "READY TO PLAY")
                }
                if games.count > (replay.heroStats == nil ? 1 : 0) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(list.played ? "Played recently" : "Your games").font(.title3.bold())
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 12) {
                                ForEach(Array((replay.heroStats == nil ? Array(games.dropFirst()) : games).enumerated()), id: \.element.entry.relativePath) { i, item in
                                    shelfItem(item.entry, played: item.played)
                                        .opacity(appeared ? 1 : 0)
                                        .offset(y: appeared ? 0 : 28)
                                        .animation(.spring(response: 0.5, dampingFraction: 0.8).delay(0.25 + Double(i) * 0.05), value: appeared)
                                }
                            }
                            .scrollTargetLayout()
                        }
                        .scrollTargetBehavior(.viewAligned)
                        .scrollClipDisabled()
                    }
                }
            }
            .transition(.opacity.combined(with: .move(edge: .top)))
            .fullScreenCover(item: $launching) { entry in
                LibraryLaunchView(entry: entry, from: coverFrame, art: art(entry)) { play(entry) }
            }
        }
    }

    /// Room for the whole 16:9 trailer under the status bar, then the cover's overlap.
    /// The whole 16:9 trailer across the width, but never more than about half the screen's height (landscape).
    private var trailerHeight: CGFloat { min((width + 32) * 9 / 16, UIScreen.main.bounds.height * 0.55) }
    /// Ends just past the trailer: the cover (pulled up 62% of its height) sits half on the
    /// trailer's lower edge, where the art fades into the page.
    private var bannerHeight: CGFloat { min(max(Self.topInset + trailerHeight + coverSize.height * 0.12, 230), 480) }
    static var topInset: CGFloat {
        (UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.keyWindow?.safeAreaInsets.top) ?? 59
    }
    private var coverSize: CGSize { CGSize(width: min(max(width * 0.3, 110), 180), height: min(max(width * 0.3, 110), 180) * 1.5) }

    /// Banner "iii": the game's wide art edge to edge with no frame, fading into the page,
    /// and its cover sitting over the art's lower edge with the name and Play beside it.
    /// Pulling down stretches the art; scrolling moves it slower than the page.
    /// Replay as the banner (PlayReplay.swift): a dark field with a slow mosaic of the year's
    /// covers, the "Replay" wordmark, and the #1 game kept as a secret card until the
    /// year's Replay has been watched.
    /// The banner mosaic's covers: the year's games that have art (never a grey placeholder tile),
    /// topped up from the rest of the library when the year has few, and never the secret #1.
    private func replayMosaic(entries: [LibraryEntry], hiding secret: LibraryEntry?) -> [LibraryEntry] {
        var seen = Set<UUID>(), out: [LibraryEntry] = []
        if let secret { seen.insert(secret.id) }
        for entry in entries + model.entries where out.count < 12 && LibraryArtwork.hasArt(entry) {
            if seen.insert(entry.id).inserted { out.append(entry) }
        }
        return out
    }

    private func replayBanner(_ stats: ReplayStats) -> some View {
        let h = bannerHeight
        let cover = coverSize
        let watched = replay.watched(stats.year)
        let entries = stats.games.compactMap { game in model.entries.first { $0.id == game.id } }
        let top = entries.first.flatMap { $0.id == stats.games.first?.id ? $0 : nil }
        return VStack(alignment: .leading, spacing: 0) {
            ReplayBannerField(year: stats.year, covers: replayMosaic(entries: entries, hiding: watched ? nil : top),
                              topInset: Self.topInset)
                .frame(height: h).frame(maxWidth: .infinity)
                .clipped()
                .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.6),
                                             .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
                .visualEffect { content, proxy in
                    let y = proxy.frame(in: .global).minY
                    return content
                        .scaleEffect(y > 0 ? 1 + y / h : 1, anchor: .bottom)
                        .offset(y: y > 0 ? 0 : -y * 0.4)
                }
                .opacity(appeared ? 1 : 0)
                .padding(.horizontal, -16)
                .contentShape(Rectangle())
                .onTapGesture { replay.open() }
            HStack(alignment: .bottom, spacing: 14) {
                ReplayTopCard(entry: watched ? top : nil, width: cover.width, height: cover.height)
                    .scaleEffect(appeared ? 1 : 0.82)
                    .offset(y: appeared ? 0 : 36)
                    .opacity(appeared ? 1 : 0)
                    .onTapGesture { replay.open() }
                VStack(alignment: .leading, spacing: 4) {
                    Text("YOUR \(String(stats.year)) REPLAY").font(.caption.weight(.heavy)).tracking(0.6).foregroundStyle(.secondary)
                    Text(watched ? (stats.games.first?.title ?? "Your year in play") : "Your year in play")
                        .font(.title2.weight(.bold)).lineLimit(2).minimumScaleFactor(0.8)
                    Text(watched
                         ? "Your #1 · \(replayHours(stats.games.first?.seconds ?? 0)) of \(replayHours(stats.totalSeconds))"
                         : "\(replayHours(stats.totalSeconds)) · \(stats.games.count) \(stats.games.count == 1 ? "game" : "games") · your #1 is a secret")
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                    Button { replay.open() } label: {
                        Label(watched ? "Watch again" : "Watch", systemImage: "play.fill").font(.headline).lineLimit(1).fixedSize().padding(.horizontal, 4)
                    }
                    .modifier(EmuGlassButton(prominent: true)).tint(theme.accent.color)
                    .controlSize(width < 500 ? .regular : .large)
                    .padding(.top, 4)
                }
                .opacity(appeared ? 1 : 0)
                .offset(x: appeared ? 0 : -12)
                Spacer(minLength: 0)
            }
            .padding(.top, -cover.height * 0.62)
            Text("Replay can be turned off in Settings › Appearance.")
                .font(.caption).foregroundStyle(.tertiary)
                .padding(.top, 10)
        }
        .contextMenu {
            Button(watched ? "Watch again" : "Watch Replay", systemImage: "play.fill") { replay.open() }
            Button("Hide for this year", systemImage: "eye.slash") { replay.hideBanner() }
        }
        .id("hero-replay")
        .transition(.opacity)
        .onAppear {
            guard !appeared else { return }
            withAnimation(.easeOut(duration: 0.6)) { appeared = true }
        }
    }

    private func banner(_ entry: LibraryEntry, played: Date?, eyebrow: String) -> some View {
        let h = bannerHeight
        let cover = coverSize
        return VStack(alignment: .leading, spacing: 0) {
            // Sized by the screen (Color.clear) with the art filling it: the art as the banner
            // itself let a fill image's width widen the whole touch home, which then sat off
            // to the left (cover, title and Play off screen).
            Color.clear
                .overlay { art(entry) }
                .overlay {
                    // EmuPC: the game's trailer, whole (16:9, full width) under the status bar, over its
                    // art darkened and blurred, with its music (GameTheme), as Plex shows a trailer.
                    if let player = gameTheme.player, gameTheme.showing, gameTheme.requested == GameTheme.key(appID: entry.steamAppID, title: entry.title) {
                        ZStack(alignment: .top) {
                            // The game's still art, enlarged and blurred, fills around the sharp trailer: no bands.
                            // (A blurred second copy of the playing video cost a full-screen blur every frame
                            // and made the touch home lag.)
                            // Sized by the banner (Color.clear), not by the art: a fill image is wider
                            // than the screen and pushed the whole touch home sideways.
                            Color.clear
                                .overlay { art(entry).scaleEffect(1.3).blur(radius: 26) }
                                .clipped()
                                .overlay(Color.black.opacity(0.35))
                                .drawingGroup()
                            TrailerLayer(player: player, fit: true)
                                .frame(width: trailerHeight * 16 / 9, height: trailerHeight)
                                .frame(maxWidth: .infinity)
                                .padding(.top, Self.topInset)
                        }
                        .transition(.opacity)
                    }
                }
                .animation(.easeInOut(duration: 0.8), value: gameTheme.showing)
                .frame(height: h).frame(maxWidth: .infinity)
                .clipped()
                .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.55),
                                             .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
                .visualEffect { content, proxy in
                    let y = proxy.frame(in: .global).minY
                    return content
                        .scaleEffect(y > 0 ? 1 + y / h : 1, anchor: .bottom)
                        .offset(y: y > 0 ? 0 : -y * 0.4)
                }
                .opacity(appeared ? 1 : 0)
                .scaleEffect(appeared ? 1 : 1.12, anchor: .top)
                .padding(.horizontal, -16)
                .contentShape(Rectangle())
                .onTapGesture { open(full(entry)) }
            HStack(alignment: .bottom, spacing: 14) {
                LibraryArtwork(entry: entry)
                    .frame(width: cover.width, height: cover.height)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .shadow(color: .black.opacity(0.4), radius: 14, y: 8)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { coverFrame = $0 }
                    .scaleEffect(appeared ? 1 : 0.82)
                    .offset(y: appeared ? 0 : 36)
                    .opacity(appeared ? 1 : 0)
                    .rotation3DEffect(.degrees(flip), axis: (x: 0, y: 1, z: 0))
                    .onTapGesture { open(full(entry)) }
                VStack(alignment: .leading, spacing: 4) {
                    Text(eyebrow).font(.caption.weight(.heavy)).tracking(0.6).foregroundStyle(.secondary)
                    Text(entry.title).font(.title2.weight(.bold)).lineLimit(2).minimumScaleFactor(0.8)
                        .contentTransition(.opacity)
                    if let played {
                        Text("Played \(played.formatted(.relative(presentation: .named)))")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 10) {
                        Button { launch(entry) } label: {
                            // Never squeezed to "P…" by the cover beside it.
                            Label("Play", systemImage: "play.fill").font(.headline).lineLimit(1).fixedSize().padding(.horizontal, 4)
                        }
                        .modifier(EmuGlassButton(prominent: true)).tint(theme.accent.color)
                        Button { open(full(entry)) } label: { Image(systemName: "ellipsis") .font(.headline) }
                            .modifier(EmuGlassButton(prominent: false))
                            .accessibilityLabel("Details")
                        if GameTheme.enabled, gameTheme.requested == GameTheme.key(appID: entry.steamAppID, title: entry.title),
                           let id = gameTheme.appID {
                            Button {
                                UISound.shared.play(.select)
                                gameTheme.toggleMute(id)
                            } label: {
                                Image(systemName: gameTheme.isMuted(id) ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                    .font(.headline).contentTransition(.symbolEffect(.replace))
                            }
                            .modifier(EmuGlassButton(prominent: false))
                            .accessibilityLabel(gameTheme.isMuted(id) ? "Turn on this game's music" : "Turn off this game's music")
                            .transition(.scale.combined(with: .opacity))
                        }
                    }
                    .controlSize(width < 500 ? .regular : .large)
                    .padding(.top, 4)
                    .sensoryFeedback(.impact(weight: .medium), trigger: launching?.id)
                }
                .opacity(appeared ? 1 : 0)
                .offset(x: appeared ? 0 : -12)
                Spacer(minLength: 0)
            }
            .padding(.top, -cover.height * 0.62)
        }
        .id("hero-\(entry.relativePath)")
        .transition(.opacity)
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: gameTheme.appID)
        .onAppear {
            GameTheme.shared.focus(appID: entry.steamAppID, title: entry.title, from: "hero-appear")
            guard !appeared else { return }
            withAnimation(.easeOut(duration: 0.6)) { appeared = true }
        }
        .onDisappear { GameTheme.shared.stop(from: "hero-disappear") }
        // Scrolled out of sight: the music fades; back in view, it starts again.
        // Scrolling the banner away lowers the music with it (as in Plex).
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { y in
            GameTheme.shared.setDuck(Float(1 + min(0, y) / (bannerHeight * 0.75)))
        }
        .onGeometryChange(for: Bool.self) { $0.frame(in: .global).maxY > 120 } action: { visible in
            heroVisible = visible
            if visible { GameTheme.shared.focus(appID: entry.steamAppID, title: entry.title, from: "hero-visible") } else { GameTheme.shared.stop(from: "hero-hidden") }
        }
        .onChange(of: entry.relativePath) { _, _ in
            // Another game became the last one played: the cover flips in.
            flip = 90
            withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) { flip = 0 }
            if heroVisible { GameTheme.shared.focus(appID: entry.steamAppID, title: entry.title, from: "hero-change") }
        }
    }

    private func launch(_ entry: LibraryEntry) {
        GameTheme.shared.stop()
        UISound.shared.play(.launch)
        var noAnimation = Transaction(); noAnimation.disablesAnimations = true
        withTransaction(noAnimation) { launching = full(entry) }
    }

    @ViewBuilder private func art(_ entry: LibraryEntry) -> some View {
        if let id = entry.steamAppID {
            AsyncImage(url: SteamCatalog.hero(id), transaction: Transaction(animation: .easeOut(duration: 0.3))) { phase in
                if let image = phase.image { image.resizable().scaledToFill() }
                else { LibraryArtwork(entry: entry, backdrop: true) }
            }
        } else {
            LibraryArtwork(entry: entry, backdrop: true)
        }
    }

    private func shelfItem(_ entry: LibraryEntry, played: Date?) -> some View {
        Button { open(full(entry)) } label: {
            VStack(alignment: .leading, spacing: 6) {
                LibraryArtwork(entry: entry)
                    .frame(width: 108, height: 162)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(.white.opacity(0.12), lineWidth: 0.7))
                    .shadow(color: .black.opacity(0.22), radius: 8, y: 4)
                Text(entry.title).font(.caption.weight(.semibold)).lineLimit(1).frame(width: 108, alignment: .leading)
                if let played {
                    Text(played.formatted(.relative(presentation: .named))).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .buttonStyle(LibraryShelfPress())
        .contextMenu {
            Button { play(full(entry)) } label: { Label("Play", systemImage: "play.fill") }
            Button { open(full(entry)) } label: { Label("Details", systemImage: "info.circle") }
        }
    }
}

/// A press that sinks the cover a little, like the App Store's cards.
struct LibraryShelfPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// EmuPC: Liquid Glass buttons on iOS 26 and later, bordered ones before.
struct EmuGlassButton: ViewModifier {
    let prominent: Bool
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if prominent { content.buttonStyle(.glassProminent) } else { content.buttonStyle(.glass) }
        } else {
            if prominent { content.buttonStyle(.borderedProminent).buttonBorderShape(.capsule) }
            else { content.buttonStyle(.bordered).buttonBorderShape(.capsule) }
        }
    }
}

/// EmuPC: Play from the Library's banner. The art fills the screen and dims, the cover
/// glides from where it was to the middle and grows, a ring turns under it, and the
/// game starts.
struct LibraryLaunchView<Art: View>: View {
    let entry: LibraryEntry
    let from: CGRect
    let art: Art
    let start: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var go = false
    @State private var spin = false

    var body: some View {
        GeometryReader { geo in
            let size = CGSize(width: min(geo.size.width * 0.42, 200), height: min(geo.size.width * 0.42, 200) * 1.5)
            let target = CGRect(x: geo.size.width / 2 - size.width / 2, y: geo.size.height * 0.4 - size.height / 2,
                                width: size.width, height: size.height)
            let origin = from == .zero ? target.insetBy(dx: size.width * 0.3, dy: size.height * 0.3) : from
            let r = go ? target : origin
            ZStack {
                Color.black.opacity(go ? 1 : 0)
                art.frame(width: geo.size.width, height: geo.size.height).clipped()
                    .opacity(go ? 0.5 : 0).scaleEffect(go ? 1.05 : 1.2)
                LinearGradient(colors: [.black.opacity(0.2), .black.opacity(0.85)], startPoint: .top, endPoint: .bottom)
                    .opacity(go ? 1 : 0)
                LibraryArtwork(entry: entry)
                    .frame(width: r.width, height: r.height)
                    .clipShape(RoundedRectangle(cornerRadius: go ? 18 : 14, style: .continuous))
                    .shadow(color: .black.opacity(0.6), radius: go ? 30 : 10, y: 12)
                    .position(x: r.midX, y: r.midY)
                VStack(spacing: 14) {
                    Circle().trim(from: 0, to: 0.72)
                        .stroke(.white, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                        .frame(width: 34, height: 34)
                        .rotationEffect(.degrees(spin ? 360 : 0))
                    Text("Starting \(entry.title)…").font(.headline).foregroundStyle(.white)
                }
                .position(x: geo.size.width / 2, y: target.maxY + 64)
                .opacity(go ? 1 : 0)
            }
        }
        .ignoresSafeArea()
        .presentationBackground(.clear)
        .statusBarHidden(go)
        .onAppear {
            withAnimation(.spring(response: 0.6, dampingFraction: 0.86)) { go = true }
            withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) { spin = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                start()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    var t = Transaction(); t.disablesAnimations = true
                    withTransaction(t) { dismiss() }
                }
            }
        }
    }
}

/// EmuPC: the Library's title and search, under the game banner instead of over its art.
struct LibraryTitleSearchRow: View {
    @Binding var search: String
    @FocusState private var focused: Bool
    @ObservedObject private var jitState = LibraryJITState.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Your games").font(.title2.bold())
                Image(systemName: jitState.enabled ? "bolt.fill" : "bolt")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(jitState.enabled ? Color.accentColor : .secondary)
                    .contentTransition(.symbolEffect(.replace))
                    .accessibilityLabel(jitState.enabled ? "JIT on" : "JIT off")
            }
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search your library", text: $search)
                    .focused($focused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                if !search.isEmpty {
                    Button { withAnimation(.smooth(duration: 0.25)) { search = "" }; focused = false } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .transition(.scale.combined(with: .opacity))
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 14).frame(height: 44)
            .modifier(SearchFieldGlass())
            .animation(.smooth(duration: 0.25), value: search.isEmpty)
        }
    }
}

struct SearchFieldGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            content.background(.thinMaterial, in: Capsule())
        }
    }
}
