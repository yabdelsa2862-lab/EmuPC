// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import GameController
import SwiftUI
import AVFoundation

// Two front ends over the same library: the touch library (LibraryView, cards,
// tabs, search) and a console-style home for playing with a controller
// (ControllerHome: the focused game's artwork full screen, a row of covers,
// button hints). Settings › Interface chooses; Automatic shows the controller
// home while a game controller is connected. Navigation comes from
// LibraryController's commands (player 1's pad), so it needs no focus engine.
// Log tag: [interface].

enum InterfaceMode: String, CaseIterable, Identifiable {
    case automatic, touch, controller
    var id: String { rawValue }
    static let key = "madeiraInterface"
    var label: String {
        switch self {
        case .automatic: return "Automatic"
        case .touch: return "Touch"
        case .controller: return "Controller"
        }
    }
}

/// Which front end shows now: the setting, and whether a controller is connected.
final class InterfaceState: ObservableObject {
    static let shared = InterfaceState()
    @Published private(set) var controllerConnected = !GCController.controllers().isEmpty || SteamControllerManager.shared.hasConnectedController
    /// Menu in the controller home opens the touch library until a controller
    /// connects again or the setting changes.
    @Published var showTouchForNow = false
    private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        let names = [
            Notification.Name.GCControllerDidConnect,
            .GCControllerDidDisconnect,
            SteamControllerManager.didConnectNotification,
            SteamControllerManager.didDisconnectNotification
        ]
        for name in names {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                let connected = !GCController.controllers().isEmpty || SteamControllerManager.shared.hasConnectedController
                if name == .GCControllerDidConnect || name == SteamControllerManager.didConnectNotification {
                    showTouchForNow = false
                }
                if connected != controllerConnected {
                    controllerConnected = connected
                    LogStore.shared.log("[interface] controller \(connected ? "connected" : "disconnected")")
                }
            })
        }
    }

    func usesControllerHome(_ mode: InterfaceMode) -> Bool {
        switch mode {
        case .touch: return false
        case .controller: return !showTouchForNow
        case .automatic: return controllerConnected && !showTouchForNow
        }
    }
}

/// The front end ContentView shows when no game is running.
struct MadeiraHome: View {
    var play: (LibraryEntry) -> Void
    var enableJIT: () -> Void
    var startDock: (DockGame, Bool) -> Void
    @AppStorage(InterfaceMode.key) private var mode = InterfaceMode.automatic.rawValue
    @ObservedObject private var state = InterfaceState.shared
    @ObservedObject private var onboarding = OnboardingModel.shared
    @ObservedObject private var theme = ThemeSettings.shared
    /// The startup animation, once per app run, over the controller home only.
    private static var startupPlayed = false
    @State private var booting = !MadeiraHome.startupPlayed

    var body: some View {
        let controllerHome = state.usesControllerHome(InterfaceMode(rawValue: mode) ?? .automatic)
        Group {
            if controllerHome {
                ControllerHome(play: play, enableJIT: enableJIT, openLibrary: { state.showTouchForNow = true })
                    .navigationBarHidden(true)
                    .transition(.opacity)
            } else {
                LibraryView(play: play, enableJIT: enableJIT, startDock: startDock)
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .topTrailing) {
            SteamInviteBanner()
                .padding(.top, 14)
                .padding(.trailing, 16)
        }
        .overlay {
            if booting && controllerHome && theme.startup {
                StartupAnimation { booting = false; Self.startupPlayed = true }
                    .ignoresSafeArea().statusBarHidden(true)
            }
        }
        .onAppear {
            if !controllerHome || !theme.startup { booting = false; Self.startupPlayed = true }
            SteamFriendsModel.shared.startMonitoring()
        }
        .animation(.easeInOut(duration: 0.25), value: controllerHome)
        .modifier(SessionDoctorAlert())
        // Setup over either interface: on the touch library it closed itself as the
        // controller home replaced it at launch, and opened again every start.
        .fullScreenCover(isPresented: $onboarding.presented) { OnboardingView() }
        .onAppear { onboarding.presentIfNeeded() }
        .modifier(GameDeleteDialog())
        // ☰ in the touch library returns to the controller home when it applies.
        .onReceive(LibraryController.shared.commands) { command in
            if command == "menu", !controllerHome, state.showTouchForNow { state.showTouchForNow = false }
        }
        .onChange(of: mode) { _, _ in state.showTouchForNow = false }
    }
}

// MARK: - The controller home

/// The console-style front end: Games, Download and Settings, switched with
/// LB/RB and driven entirely by the controller (A select, B back, Y details,
/// D-pad or left stick to move). ☰ opens the touch library as a last resort.
struct ControllerHome: View {
    var play: (LibraryEntry) -> Void
    var enableJIT: () -> Void = {}
    var openLibrary: () -> Void

    enum Section: Int, CaseIterable {
        case games, download, settings
        var title: String { ["Home", "Store", "Settings"][rawValue] }
    }

    @ObservedObject private var model = LibraryModel.shared
    @ObservedObject private var steam = SteamGamesModel.shared
    @ObservedObject private var store = SteamOwnedLibrary.shared
    @ObservedObject private var gog = GOGLibrary.shared
    @ObservedObject private var epic = EpicLibrary.shared
    @ObservedObject private var theme = ThemeSettings.shared
    /// Games installed on this iPhone as their own apps (PhoneGames.swift).
    @ObservedObject private var phone = PhoneGames.shared
    @AppStorage(SessionDoctor.thermalKey) private var thermalGuard = true
    @AppStorage(AutoFit.key) private var autoFit = true
    @AppStorage(InstantReplay.key) private var instantReplay = false
    @State private var controllerTest = false
    /// Optional top tab bar (Home / Store / Settings via LB/RB). Off by default:
    /// Store and Settings live right on the Home shelf as console app tiles (like Xbox / PS5).
    @AppStorage("madeiraShowTabs") private var showTabs = false
    /// The game page's Delete game, waiting for A (delete) or B (keep).
    @State private var confirmDelete: LibraryEntry?
    /// EmuPC: Mods (ControllerMods.swift), from the home's Mods tile or a game's page.
    @State private var modsOpen = false
    @State private var modsStart: LibraryEntry?
    /// The game Mods starts on (the one focused on Home when opened from the guide).
    @State private var modsSelect: UUID?
    @ObservedObject private var pads = RemotePadServer.shared
    @ObservedObject private var display = ExternalDisplay.shared
    @AppStorage(InterfaceMode.key) private var interface = InterfaceMode.automatic.rawValue

    @State private var section = Section.games
    @State private var focused: UUID?
    @State private var downloadFocus = 0
    // EmuPC Store (P3): the banner is row 0; the shelves follow.
    @State private var storeRow = 0
    @State private var storeRowFocus: [Int: Int] = [:]
    @State private var storeBanner = 0
    @State private var storeLibraryTab = 0
    @State private var storeThemeID: Int?
    @ObservedObject private var friendsModel = SteamFriendsModel.shared
    @ObservedObject private var freeGames = EpicFreeGames.shared
    @State private var settingsFocus = 0
    /// Settings: the focused category, and whether focus is in its options.
    @State private var settingsCategory = 0
    @State private var inOptions = false
    /// Bumped after a setting changes, so values re-read madeira.cfg.
    @State private var settingsRevision = 0
    @ObservedObject private var jitState = LibraryJITState.shared
    @ObservedObject private var inputSettings = InputSettings.shared
    /// The game page (Y on a game): its entry and the focused row.
    @State private var page: LibraryEntry?
    @State private var pageFocus = 0
    /// EmuPC: a game's mods, shown inside the cover flow's details panel (X on Home).
    @State private var panelMods: LibraryEntry?
    @State private var panelModsFocus = 0
    /// So the mods panel redraws when a mod is turned on or off.
    @ObservedObject private var modLibrary = ModLibrary.shared
    /// EmuPC: the game card that opens in place over the carousel (A), and its
    /// focused button (0 Play, 1 Settings). The cover flies from the shelf into it.
    @State private var card: LibraryEntry?
    @State private var cardFocus = 0
    @Namespace private var cardSpace
    @Namespace private var guideSpace
    /// The download page (Y on a game in Download) and its focused row.
    @State private var downloadPage: StoreItem?
    @State private var downloadPageFocus = 0
    /// The guide (View+Menu): open, and its focused row.
    @State private var guide = false
    @ObservedObject private var layoutEditor = LayoutEditor.shared
    /// The profile page (the avatar, or Profile in the guide).
    @State private var profilePage = false
    @State private var steamFriendsPage = false
    @ObservedObject private var profile = ProfileSettings.shared
    @State private var guideFocus = 0
    @ObservedObject private var gameTheme = GameTheme.shared
    /// EmuPC cover flow: the details panel, shown after resting on a game (dwell).
    @State private var flowDetails = false
    @State private var dwellToken = UUID()
    /// The game being started: the launch screen (cover left, progress right).
    @State private var launchingGame: LibraryEntry?
    @State private var launchProgress: Double = 0
    /// The guide's tab (Profile, Friends, Music, System), LB/RB.
    @State private var guideTab = 0
    private static let legacyShelf = false
    @State private var pendingLibrary: UUID?
    /// The full-screen picture viewer: its pictures and the shown one.
    @State private var viewerURLs: [URL] = []
    @State private var viewerIndex = 0
    /// On a store page: the focused screenshot (nil while focus is on the buttons).
    @State private var shotFocus: Int?
    /// Room for a download, read when Download shows (statfs for the drive).
    @State private var freeOnPhone: Int64?
    @ObservedObject private var compat = GameCompatibility.shared
    @ObservedObject private var importer = GameImporter.shared
    @ObservedObject private var drive = ExternalDrive.shared
    /// The side margin the content keeps (Dynamic Island + 20 pt); the cover rows
    /// scroll edge to edge and indent their first cover by it.
    @State private var side: CGFloat = 40
    @State private var now = Date()
    private let clock = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    /// Installed Steam games and the games you added, most recently played first.
    /// Built in reload(), not on every redraw: a Steam game without a saved entry
    /// gets a fresh entry (and a disk read for its size) each time it is made.
    @State private var games: [LibraryEntry] = []
    /// A stable id for each Steam game that has no saved entry yet, so focus holds.
    @State private var steamIDs: [Int: UUID] = [:]

    private func reload() {
        let local = model.entries.filter { $0.desktop != true && $0.steamAppID == nil }
        let steamGames = steam.games.filter(\.installed).map { game -> LibraryEntry in
            var entry = model.steamEntry(game, title: game.name)
            if !model.entries.contains(where: { $0.id == entry.id }) {
                let id = steamIDs[game.id] ?? entry.id
                steamIDs[game.id] = id
                entry.id = id
            }
            return entry
        }
        games = (steamGames + local).sorted {
            if $0.lastPlayed != $1.lastPlayed { return ($0.lastPlayed ?? .distantPast) > ($1.lastPlayed ?? .distantPast) }
            return $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
        if focused == nil || !homeShelfIDs.contains(focused!) { focused = games.first?.id ?? Self.storeTileID }
    }

    private static let storeTileID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private static let settingsTileID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    private static let modsTileID = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
    private var homeShelfIDs: [UUID] { games.map(\.id) + phone.sorted.map(\.id) + [Self.storeTileID, Self.modsTileID, Self.settingsTileID] }
    private var currentPhone: PhoneGame? { phone.games.first { $0.id == focusedHomeID } }
    private var focusedHomeID: UUID { focused ?? homeShelfIDs.first ?? Self.storeTileID }
    private var current: LibraryEntry? { games.first { $0.id == focusedHomeID } }

    /// Owned Steam games that are not installed (DLC and tools left out).
    private var downloadable: [SteamOwnedGame] {
        let installed = Set(steam.games.filter(\.installed).map(\.id))
        return store.owned.filter { !installed.contains($0.id) && $0.parentID == nil }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The Store's lists, built once per change instead of on every redraw: each
    /// tile used to filter and sort the whole Steam library again, many times a
    /// frame while the pad moved focus (lag on the Download tab).
    private final class StoreCache {
        var key: [Int] = []
        var filtered: [StoreItem] = []
        var steamNames: [Int: String] = [:]
    }
    @State private var storeCache = StoreCache()

    private var storeCacheKey: [Int] {
        [storeFilter.rawValue, store.owned.count, steam.games.lazy.filter(\.installed).count,
         gog.signedIn ? 1 : 0, gog.owned.count, gog.installed.count,
         epic.signedIn ? 1 : 0, epic.owned.count, epic.installed.count,
         compat.reports.count, storeCompat.reports.count,
         store.downloads.count, gog.downloads.count, epic.downloads.count]
    }

    private func refreshStoreCache() -> StoreCache {
        let key = storeCacheKey
        if key != storeCache.key {
            let steamGames = downloadable
            storeCache.steamNames = Dictionary(steamGames.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
            let items: [StoreItem] = steamGames.map { .steam($0.id) }
                + (gog.signedIn ? gog.notInstalled.map { .gog($0.id) } : [])
                + (epic.signedIn ? epic.notInstalled.map { .epic($0.appName) } : [])
            storeCache.filtered = items.filter(matchesFilter)
            storeCache.key = key
        }
        return storeCache
    }

    /// The Store: Steam games, then GOG games, that are not installed.
    fileprivate enum StoreItem: Hashable { case steam(Int), gog(String), epic(String) }
    private var focusedStore: StoreItem? {
        let items = filteredStore
        return items.isEmpty ? nil : items[min(downloadFocus, items.count - 1)]
    }

    /// The Store's sidebar, as the console store has one.
    private enum StoreFilter: Int, CaseIterable {
        case all, steam, gog, epic, ready, offline, downloading
        var title: String { ["All games", "Steam", "GOG", "Epic Games", "Ready to play", "Offline only", "Downloading"][rawValue] }
        var symbol: String { ["square.grid.2x2.fill", "cloud.fill", "shippingbox.fill", "bolt.shield.fill", "checkmark.circle.fill", "wifi.slash", "arrow.down.circle.fill"][rawValue] }
    }
    @State private var storeFilter = StoreFilter.all
    /// Focus is in the sidebar (else in the grid).
    @State private var storeInSidebar = false
    @State private var storeColumns = 3
    @ObservedObject private var storeCompat = StoreCompatibilityModel.shared

    private func verdict(_ item: StoreItem) -> GameCompatibility.Verdict? {
        switch item {
        case .steam(let id): return compat.reports[id]?.verdict
        case .gog(let id): return storeCompat.reports["gog:\(id)"]?.verdict
        case .epic(let app): return storeCompat.reports["epic:\(app)"]?.verdict
        }
    }
    private func isDownloading(_ item: StoreItem) -> Bool {
        switch item {
        case .steam(let id): return store.downloads[id] != nil
        case .gog(let id): return gog.downloads[id] != nil
        case .epic(let app): return epic.downloads[app] != nil
        }
    }
    private var filteredStore: [StoreItem] { refreshStoreCache().filtered }

    private func matchesFilter(_ item: StoreItem) -> Bool {
        switch storeFilter {
        case .all: return true
        case .steam: if case .steam = item { return true }; return false
        case .gog: if case .gog = item { return true }; return false
        case .epic: if case .epic = item { return true }; return false
        case .ready: return [.tested, .likely].contains(verdict(item))
        case .offline: return verdict(item) == .offlineOnly
        case .downloading: return isDownloading(item)
        }
    }

    var body: some View {
        GeometryReader { geo in
            // The page spans the full width (the reader ignores the horizontal safe
            // area) and keeps clear of the Dynamic Island on its side only: iOS
            // reports an inset on both sides in landscape, and adding both (on top
            // of the safe area) left wide empty margins.
            let (lead, trail) = IslandMargins.current()
            let side = max(lead, trail)
            let _ = DispatchQueue.main.async { if self.side != side { self.side = side } }
            ZStack {
                VStack(alignment: .leading, spacing: 0) {
                    topBar
                    switch section {
                    case .games: gamesSection(height: geo.size.height)
                    case .download: storeHome(height: geo.size.height)
                    case .settings: settingsSection
                    }
                    hints.padding(.vertical, 14)
                }
                .padding(.leading, lead).padding(.trailing, trail)
                .padding(.top, 10)
                if let entry = card {
                    gameCard(entry, size: geo.size).zIndex(3)
                }
                if let entry = page, !optionsInPanel {
                    gamePage(entry).transition(.opacity.combined(with: .scale(scale: 0.96))).zIndex(2)
                }
                if let item = downloadPage {
                    downloadDetail(item).transition(.opacity.combined(with: .scale(scale: 0.96))).zIndex(2)
                }
                if modsOpen {
                    ControllerModsView(start: modsStart, select: modsSelect, side: side) {
                        withAnimation(.easeInOut(duration: 0.2)) { modsOpen = false }
                    }
                    .transition(.opacity).zIndex(4)
                }
                if guide { guidePanel.zIndex(6) }
                if profilePage { ProfilePage { profilePage = false }.transition(.opacity).zIndex(7) }
                if layoutEditor.open { LayoutEditorView().transition(.opacity).zIndex(8) }
                if !viewerURLs.isEmpty {
                    FullScreenImages(urls: viewerURLs, index: $viewerIndex) { viewerURLs = [] }
                        .transition(.opacity).zIndex(5)
                }
                if let entry = confirmDelete {
                    deleteConfirmation(entry).transition(.opacity)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea(.container, edges: .horizontal)
        // The art fills the whole screen, edge to edge, sized by its own reader: a
        // scaled-to-fill image otherwise reports a larger size and widens the page,
        // and centring it inside the safe area left a black strip at the bottom.
        .background {
            GeometryReader { full in
                backdrop.frame(width: full.size.width, height: full.size.height).clipped()
            }
            .ignoresSafeArea()
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .animation(.easeInOut(duration: 0.2), value: section)
        .animation(.easeInOut(duration: 0.2), value: page?.id)
        .onReceive(clock) { now = $0 }
        .onReceive(LibraryController.shared.commands) { handle($0) }
        .onAppear {
            GameTheme.shared.controllerOwns = true
            reload()
            steam.refresh()
            LogStore.shared.log("[interface] controller home games=\(games.count)")
        }
        .onReceive(model.$entries) { _ in DispatchQueue.main.async { reload() } }
        .onReceive(steam.$games) { _ in DispatchQueue.main.async { reload() } }
        .onChange(of: model.current) { _, current in if current != nil { page = nil; panelMods = nil; GameTheme.shared.stop() } }
        .onChange(of: section) { _, _ in restartDwell() }
        .onChange(of: storeInSidebar) { _, _ in restartDwell() }
        .onDisappear { GameTheme.shared.controllerOwns = false; GameTheme.shared.stop(from: "controller-gone") }
        .sheet(isPresented: $steamFriendsPage) { SteamFriendsView() }
        .sheet(isPresented: $controllerTest) { NavigationStack { ControllerTestView() } }
    }

    // MARK: Chrome

    private var backdrop: some View {
        ZStack {
            if theme.background != .gameArt || section == .settings
                || (section == .games && current == nil) || (section == .download && focusedStore == nil) {
                ThemeBackdrop()
            } else if section == .games, let game = current {
                LibraryArtwork(entry: game, backdrop: true).scaleEffect(1.12).blur(radius: 3).id(game.id).transition(.opacity)
            } else if section == .download, let item = focusedStore {
                switch item {
                case .steam(let id):
                    AsyncImage(url: SteamCatalog.hero(id)) { $0.resizable().scaledToFill() } placeholder: { Color.clear }
                        .blur(radius: 2).id(item).transition(.opacity)
                case .gog(let id):
                    AsyncImage(url: gog.owned.first { $0.id == id }?.image.flatMap(URL.init(string:))) { $0.resizable().scaledToFill() } placeholder: { Color.clear }
                        .blur(radius: 6).id(item).transition(.opacity)
                case .epic(let app):
                    AsyncImage(url: epic.owned.first { $0.appName == app }?.banner) { $0.resizable().scaledToFill() } placeholder: { Color.clear }
                        .blur(radius: 4).id(item).transition(.opacity)
                }
            }
            // EmuPC: the focused game's trailer, once it has started (GameTheme).
            if gameTheme.showing, let player = gameTheme.player, gameTheme.requested == themeKey, section != .settings {
                // Soft and dim: the trailer sets the mood, the covers stay on top.
                TrailerLayer(player: player)
                    .scaleEffect(1.15)
                    .blur(radius: 8)
                    .overlay(Color.black.opacity(0.22))
                    .transition(.opacity)
            }
            // Dimmed and vignetted, so the art sets the mood and the covers carry the screen.
            // Light enough that the game's art (or trailer) is the room the covers sit in.
            Color.black.opacity(0.12)
            LinearGradient(colors: [.black.opacity(0.3), .clear, .black.opacity(0.7)],
                           startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [.clear, .black.opacity(0.45)], center: .center, startRadius: 220, endRadius: 1000)
        }
        .animation(.easeInOut(duration: 0.35), value: current?.id)
        .animation(.easeInOut(duration: 0.35), value: downloadFocus)
        .animation(.easeInOut(duration: 0.8), value: gameTheme.showing)
    }

    // The full bar in landscape; in portrait (or any narrow screen) a compact one
    // without the bumper glyphs and controller icon, so no label ever wraps.
    private var topBar: some View {
        ViewThatFits(in: .horizontal) {
            topBarContent(compact: false)
            topBarContent(compact: true)
        }
        .foregroundStyle(.white)
    }

    // EmuPC 2.0: SteamOS Big Picture × visionOS Liquid Glass top bar.
    private func topBarContent(compact: Bool) -> some View {
        HStack(spacing: compact ? 6 : 12) {
            // Floating visionOS profile capsule (hides cleanly when Guide is open so nothing ghosts).
            HStack(spacing: 10) {
                ProfileAvatar(size: compact ? 28 : 32)
                    .overlay(Circle().stroke(.white.opacity(0.28), lineWidth: 1))
                if !compact {
                    Text(ProfileSettings.shared.displayName)
                        .font(.subheadline.weight(.semibold)).lineLimit(1).fixedSize()
                }
            }
            .padding(.leading, 5).padding(.trailing, compact ? 5 : 14).padding(.vertical, 5)
            .homeGlass()
            .opacity(guide ? 0 : 1)
            .allowsHitTesting(!guide)
            .onTapGesture {
                UISound.shared.play(.select)
                guideFocus = 0; guideTab = 0
                withAnimation(Self.guideSpring) { guide = true }
            }
            if showTabs {
                Spacer(minLength: compact ? 4 : 8)
                HStack(spacing: 4) {
                    if !compact { BumperKey(text: "LB") }
                    ForEach(Section.allCases, id: \.self) { item in
                        let active = item == section
                        Text(item.title.uppercased())
                            .font((compact ? Font.caption : .subheadline).weight(.heavy)).kerning(1.1)
                            .lineLimit(1).fixedSize()
                            .foregroundStyle(active ? .white : .white.opacity(0.55))
                            .padding(.horizontal, compact ? 11 : 16).padding(.vertical, compact ? 6 : 7)
                            .background {
                                if active {
                                    Capsule()
                                        .fill(theme.accent.color.opacity(0.28))
                                        .overlay(Capsule().stroke(
                                            LinearGradient(colors: [.white.opacity(0.65), theme.accent.color.opacity(0.6)],
                                                           startPoint: .topLeading, endPoint: .bottomTrailing),
                                            lineWidth: 1.2))
                                        .shadow(color: theme.accent.color.opacity(0.35), radius: 8)
                                }
                            }
                            .onTapGesture { section = item }
                    }
                    if !compact { BumperKey(text: "RB") }
                }
                .padding(4)
                .homeGlass()
                .animation(.spring(response: 0.3, dampingFraction: 0.85), value: section)
            } else if section != .games {
                Button { withAnimation(.easeInOut(duration: 0.2)) { section = .games } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.left").font(.caption.weight(.bold))
                        Text(section.title).font(.subheadline.weight(.heavy)).lineLimit(1).fixedSize()
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .homeGlass()
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: compact ? 6 : 12)
            HStack(spacing: compact ? 8 : 12) {
                if !pads.players.isEmpty {
                    Label("\(pads.players.count + 1)", systemImage: "person.2.fill").font(.subheadline.weight(.semibold)).lineLimit(1).fixedSize()
                }
                Image(systemName: "gamecontroller.fill").font(.subheadline).foregroundStyle(theme.accent.color.opacity(0.9))
                BatteryIndicator(compact: true)
                Rectangle().fill(.white.opacity(0.22)).frame(width: 1, height: 15)
                Text(now.formatted(date: .omitted, time: .shortened))
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .lineLimit(1).fixedSize()
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .homeGlass()
        }
    }

    private var hints: some View {
        HStack {
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                hintsContent(compact: false)
                hintsContent(compact: true)
            }
            .padding(.horizontal, 18).padding(.vertical, 9)
            .homeGlass()
            Spacer(minLength: 0)
        }
    }

    private func hintsContent(compact: Bool) -> some View {
        HStack(spacing: compact ? 14 : 22) {
            switch section {
            case .games where card != nil:
                ButtonHint(glyph: "a.circle.fill", label: cardFocus == 0 ? "Play" : "Settings")
                ButtonHint(glyph: "b.circle.fill", label: "Back")
            case .games where current != nil:
                ButtonHint(glyph: "a.circle.fill", label: "Select")
                ButtonHint(glyph: "y.circle.fill", label: compact ? "Options" : "Game options")
            case .games:
                ButtonHint(glyph: "a.circle.fill", label: "Open")
            case .download where focusedStore != nil:
                ButtonHint(glyph: "a.circle.fill", label: "Details")
                switch focusedStore! {
                case .steam(let id):
                    ButtonHint(glyph: "y.circle.fill", label: downloadAction(id).label)
                case .gog(let id):
                    ButtonHint(glyph: "y.circle.fill", label: gogAction(id).label)
                case .epic(let app):
                    ButtonHint(glyph: "y.circle.fill", label: epicAction(app).label)
                }
                if !showTabs { ButtonHint(glyph: "b.circle.fill", label: "Home") }
            case .download:
                if !showTabs { ButtonHint(glyph: "b.circle.fill", label: "Home") }
            case .settings:
                ButtonHint(glyph: "a.circle.fill", label: inOptions ? "Change" : "Open")
                if inOptions { ButtonHint(glyph: "b.circle.fill", label: compact ? "Back" : "Categories") }
                else if !showTabs { ButtonHint(glyph: "b.circle.fill", label: "Home") }
            default:
                EmptyView()
            }
            if page != nil || downloadPage != nil || panelMods != nil { ButtonHint(glyph: "b.circle.fill", label: "Back") }
            ButtonHint(glyph: "line.3.horizontal.circle.fill", label: compact ? "Touch" : "Touch library")
                .onTapGesture { openLibrary() }
        }
    }

    // MARK: Games

    @ViewBuilder private func gamesSection(height: CGFloat) -> some View {
        Spacer(minLength: 8)
        coverFlow(ids: homeShelfIDs, focusedID: focusedHomeID, height: min(height * 0.46, 320),
                  detailsView: current.map { game in
                      if optionsInPanel, let entry = page { return AnyView(optionsPanel(entry)) }
                      if let entry = panelMods, entry.id == game.id { return AnyView(modsPanel(entry)) }
                      return AnyView(flowDetailsPanel(game))
                  }) { id in
            if id == AnyHashable(Self.storeTileID) {
                homeAppTile(title: "Store", subtitle: "Steam · GOG · Epic", symbol: "bag.fill",
                            colors: [theme.accent.color.opacity(0.65), Color(red: 0.08, green: 0.16, blue: 0.34)])
            } else if id == AnyHashable(Self.modsTileID) {
                homeAppTile(title: "Mods", subtitle: "Thunderstore · Workshop", symbol: "puzzlepiece.extension.fill",
                            colors: [Color(red: 0.55, green: 0.32, blue: 0.95).opacity(0.75), Color(red: 0.16, green: 0.08, blue: 0.32)])
            } else if id == AnyHashable(Self.settingsTileID) {
                homeAppTile(title: "Settings", subtitle: "Controls · Theme · System", symbol: "gearshape.fill",
                            colors: [Color(red: 0.24, green: 0.27, blue: 0.34), Color(red: 0.09, green: 0.1, blue: 0.14)])
            } else if let phoneGame = phone.games.first(where: { AnyHashable($0.id) == id }) {
                PhoneGameTile(game: phoneGame)
            } else if let game = games.first(where: { AnyHashable($0.id) == id }) {
                if Self.legacyShelf, game.id == games.first?.id, game.lastPlayed != nil {
                    // "Jump back in": the last game played, wide, with a SteamOS × visionOS glass badge.
                    LibraryArtwork(entry: game, backdrop: true)
                        .overlay(alignment: .topLeading) {
                            HStack(spacing: 5) {
                                Circle().fill(theme.accent.color).frame(width: 6, height: 6)
                                Text("JUMP BACK IN").font(.caption2.weight(.heavy)).kerning(1)
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(.black.opacity(0.45), in: Capsule())
                            .overlay(Capsule().stroke(.white.opacity(0.24), lineWidth: 0.8))
                            .padding(10)
                        }
                        .overlay(alignment: .bottomLeading) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(game.title).font(.headline.weight(.bold)).foregroundStyle(.white).lineLimit(1)
                                if let played = game.lastPlayed {
                                    Text("Played \(played.formatted(.relative(presentation: .named)))")
                                        .font(.caption.weight(.medium)).foregroundStyle(.white.opacity(0.75))
                                }
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(LinearGradient(colors: [.clear, .black.opacity(0.82)], startPoint: .top, endPoint: .bottom))
                        }
                } else {
                    LibraryArtwork(entry: game)
                        .matchedGeometryEffect(id: game.id, in: cardSpace, isSource: card?.id != game.id)
                        .opacity(card?.id == game.id ? 0 : 1)
                }
            }
        } tapped: { id in
            guard let uuid = id.base as? UUID else { return }
            if uuid == focusedHomeID { openHomeSelection() } else { focused = uuid }
        }
        // The focused tile's name and metadata pill at the bottom of the stage, under the covers.
        .overlay(alignment: .bottom) {
        VStack(spacing: 8) {
            if let game = current {
                Text(game.title).font(.title2.weight(.heavy)).lineLimit(1).minimumScaleFactor(0.7)
                    .foregroundStyle(.white).shadow(color: .black.opacity(0.65), radius: 10)
                HStack(spacing: 10) {
                    Text(game.steamAppID != nil ? "STEAM" : game.gogID != nil ? "GOG" : game.epicAppName != nil ? "EPIC" : "PC")
                        .font(.caption2.weight(.heavy)).kerning(1)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9).padding(.vertical, 3)
                        .background(theme.accent.color.opacity(0.38), in: Capsule())
                        .overlay(Capsule().stroke(theme.accent.color.opacity(0.75), lineWidth: 1))
                    if let played = game.lastPlayed {
                        Text("Played \(played.formatted(.relative(presentation: .named)))")
                    }
                    if let bytes = game.folderBytes, bytes > 0 {
                        Text("·").foregroundStyle(.white.opacity(0.4))
                        Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)).monospacedDigit()
                    }
                }
                .font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 14).padding(.vertical, 6)
                .homeGlass()
            } else if let phoneGame = currentPhone {
                Text(phoneGame.title).font(.title2.weight(.heavy)).lineLimit(1).minimumScaleFactor(0.7)
                    .foregroundStyle(.white).shadow(color: .black.opacity(0.65), radius: 10)
                HStack(spacing: 8) {
                    Text("IPHONE").font(.caption2.weight(.heavy)).kerning(1)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9).padding(.vertical, 3)
                        .background(Color.white.opacity(0.18), in: Capsule())
                        .overlay(Capsule().stroke(.white.opacity(0.4), lineWidth: 1))
                    Text("Opens the app")
                    if let played = phoneGame.lastPlayed {
                        Text("·").foregroundStyle(.white.opacity(0.4))
                        Text("Played \(played.formatted(.relative(presentation: .named)))")
                    }
                }
                .font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 14).padding(.vertical, 6)
                .homeGlass()
            } else if focusedHomeID == Self.storeTileID {
                Text("Store").font(.title2.weight(.heavy))
                    .foregroundStyle(.white).shadow(color: .black.opacity(0.65), radius: 10)
                HStack(spacing: 8) {
                    Text("APP").font(.caption2.weight(.heavy)).kerning(1)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9).padding(.vertical, 3)
                        .background(theme.accent.color.opacity(0.38), in: Capsule())
                        .overlay(Capsule().stroke(theme.accent.color.opacity(0.75), lineWidth: 1))
                    Text("Steam · GOG · Epic Games")
                }
                .font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 14).padding(.vertical, 6)
                .homeGlass()
            } else if focusedHomeID == Self.modsTileID {
                Text("Mods").font(.title2.weight(.heavy))
                    .foregroundStyle(.white).shadow(color: .black.opacity(0.65), radius: 10)
                HStack(spacing: 8) {
                    Text("APP").font(.caption2.weight(.heavy)).kerning(1)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9).padding(.vertical, 3)
                        .background(Color.purple.opacity(0.38), in: Capsule())
                        .overlay(Capsule().stroke(Color.purple.opacity(0.75), lineWidth: 1))
                    Text("Get and switch mods for your games")
                }
                .font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 14).padding(.vertical, 6)
                .homeGlass()
            } else {
                Text("Settings").font(.title2.weight(.heavy))
                    .foregroundStyle(.white).shadow(color: .black.opacity(0.65), radius: 10)
                HStack(spacing: 8) {
                    Text("APP").font(.caption2.weight(.heavy)).kerning(1)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9).padding(.vertical, 3)
                        .background(Color.white.opacity(0.18), in: Capsule())
                        .overlay(Capsule().stroke(.white.opacity(0.4), lineWidth: 1))
                    Text("Controls · Theme · Memory · JIT")
                }
                .font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 14).padding(.vertical, 6)
                .homeGlass()
            }
        }
        .frame(maxWidth: .infinity)
        .id(focusedHomeID).transition(.opacity)
        .animation(.easeInOut(duration: 0.2), value: focusedHomeID)
        // The details panel says it all once it is out.
        .opacity(flowDetails && current != nil ? 0 : 1)
        .animation(.easeInOut(duration: 0.25), value: flowDetails)
        .padding(.bottom, 4)
        }
        .alert("Couldn't open the game", isPresented: Binding(get: { phone.failure != nil && section == .games }, set: { if !$0 { phone.failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(phone.failure ?? "") }
        Spacer(minLength: 8)
    }

    private func openHomeSelection() {
        if focusedHomeID == Self.storeTileID {
            UISound.shared.play(.select)
            storeInSidebar = false
            withAnimation(.easeInOut(duration: 0.2)) { section = .download }
        } else if focusedHomeID == Self.modsTileID {
            UISound.shared.play(.select)
            modsSelect = nil
            openMods(nil)
        } else if focusedHomeID == Self.settingsTileID {
            UISound.shared.play(.select)
            inOptions = false
            withAnimation(.easeInOut(duration: 0.2)) { section = .settings }
        } else if let phoneGame = currentPhone {
            UISound.shared.play(.launch)
            phone.open(phoneGame)
        } else if let game = current {
            startLaunch(game)
        }
    }

    /// EmuPC: A on a game starts it from Home: the other covers fly off, the cover moves
    /// left and the name and progress come in on its right; the game starts underneath.
    private func startLaunch(_ game: LibraryEntry) {
        UISound.shared.play(.launch)
        GameTheme.shared.stop()
        launchProgress = 0
        withAnimation(.spring(response: 0.55, dampingFraction: 0.86)) { flowDetails = false; launchingGame = game }
        withAnimation(.easeOut(duration: 2.4).delay(0.4)) { launchProgress = 0.85 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
            guard launchingGame?.id == game.id else { return }
            play(game)
            // Home stays under the session; the screen clears once the game has the display.
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { withAnimation(.easeOut(duration: 0.3)) { launchingGame = nil } }
        }
    }

    private func restartDwell(keepPanel: Bool = false) {
        // Moving to the next game keeps the panel out and just changes what it shows.
        if !(keepPanel && flowDetails) { flowDetails = false }
        let token = UUID(); dwellToken = token
        // The focused game's music (its trailer's sound) follows the focus; GameTheme waits a moment itself.
        GameTheme.shared.focus(appID: themeAppID, title: section == .games && themeAppID == nil ? current?.title : nil, from: "controller")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            guard dwellToken == token, launchingGame == nil, !guide else { return }
            guard (section == .games && current != nil) || (section == .download && !storeInSidebar && focusedStore != nil) else { return }
            if !flowDetails { withAnimation(.spring(response: 0.5, dampingFraction: 0.86)) { flowDetails = true } }
        }
    }

    private var themeKey: String? {
        if section == .games, let game = current { return GameTheme.key(appID: game.steamAppID, title: game.title) }
        return GameTheme.key(appID: themeAppID, title: nil)
    }
    /// The Steam app whose trailer plays: the focused game on Home or in Get games.
    private var themeAppID: Int? {
        switch section {
        case .games: return current?.steamAppID
        case .download: if let id = storeThemeID { return id }; if case .steam(let id)? = focusedStore { return id }; return nil
        case .settings: return nil
        }
    }

    /// Get games as a cover flow (landscape): Steam's portrait covers, the other stores' art cropped to fit.
    private func storeFlow(height: CGFloat) -> some View {
        let items = filteredStore
        let i = min(downloadFocus, max(items.count - 1, 0))
        return coverFlow(ids: items.map { AnyHashable($0) }, focusedID: items.isEmpty || storeInSidebar ? nil : AnyHashable(items[i]),
                         height: min(height * 0.42, 280),
                         detailsView: items.isEmpty || storeInSidebar ? nil : AnyView(storeDetailsPanel(items[i])), store: true) { id in
            if let item = id.base as? StoreItem {
                let info = storeTileInfo(item)
                let url: URL? = { if case .steam(let appID) = item { return SteamCatalog.cover(appID) }; return info.image }()
                Color.clear.overlay {
                    AsyncImage(url: url) { $0.resizable().scaledToFill() } placeholder: {
                        ZStack { Color.white.opacity(0.08); Image(systemName: "gamecontroller.fill").font(.title).foregroundStyle(.white.opacity(0.3)) }
                    }
                }
                .onAppear { requestInfo(item) }
            }
        } tapped: { id in
            guard let item = id.base as? StoreItem, let index = items.firstIndex(of: item) else { return }
            if index == downloadFocus && !storeInSidebar { downloadPageFocus = 0; downloadPage = item }
            else { downloadFocus = index; storeInSidebar = false }
        }
    }

    private func storeDetailsPanel(_ item: StoreItem) -> some View {
        let info = storeTileInfo(item)
        let v = verdict(item)
        return VStack(alignment: .leading, spacing: 12) {
            Text(info.title).font(.title2.weight(.heavy)).lineLimit(2).minimumScaleFactor(0.7)
            HStack(spacing: 8) {
                Text(info.source).font(.caption2.weight(.heavy)).kerning(1)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(theme.accent.color.opacity(0.4), in: Capsule())
                if let v {
                    Label(v.title, systemImage: v.symbol).font(.caption.weight(.semibold)).foregroundStyle(v.color)
                }
            }
            if let f = info.fraction {
                ProgressView(value: f).tint(theme.accent.color)
                Text("Downloading · \(Int(f * 100))%").font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.7))
            }
            HStack(spacing: 16) {
                ButtonHint(glyph: "a.circle.fill", label: "Details")
                ButtonHint(glyph: "y.circle.fill", label: info.fraction == nil ? "Get" : "Pause")
            }
            .padding(.top, 2)
        }
        .foregroundStyle(.white)
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(GlassPanel(cornerRadius: 28))
    }

    /// EmuPC: covers in a 3D row; the middle one is focused (the cover-flow prototype).
    /// Resting on a game slides the whole row a quarter of the screen left and brings a
    /// tall details panel in from the right edge, over the covers after it (restartDwell).
    private func coverFlow<Art: View>(ids: [AnyHashable], focusedID: AnyHashable?, height: CGFloat,
                                      detailsView: AnyView? = nil, store: Bool = false,
                                      @ViewBuilder art: @escaping (AnyHashable) -> Art,
                                      tapped: @escaping (AnyHashable) -> Void) -> some View {
        let fi = ids.firstIndex { $0 == focusedID } ?? 0
        let launching = !store && launchingGame != nil
        return GeometryReader { geo in
            let details = flowDetails && detailsView != nil && !launching
            // Covers fill most of the space they are given (62% of the prototype's stage).
            // The name and its pill take the bottom 84 points; the covers fill everything above
            // (the focused one is drawn 6% larger, so it is sized to still clear the name).
            // The name (title + pill, about 76 points) plus a clear gap below the focus ring.
            let nameRoom: CGFloat = 100
            // With the panel out the name is hidden: the covers grow into its room.
            // The ring sits 5 points outside the cover, so 10 more come off the height.
            let ch = store ? height : min((geo.size.height - (details ? 18 : nameRoom + 10)) / 1.06, geo.size.width * 0.42 * 1.5)
            let cw = ch * 2 / 3
            let shift = details ? geo.size.width * 0.24 : 0
            let centerX = launching ? max(geo.size.width * 0.22, cw * 0.7) : geo.size.width / 2 - shift
            // Covers a little above the middle, leaving the bottom for the name (prototype: 14%–76%).
            // With the panel out the name is hidden, so the covers centre in the whole stage.
            let centerY = store || details ? geo.size.height / 2 : (geo.size.height - nameRoom) / 2
            let panelW = geo.size.width * 0.40
            ZStack {
                ForEach(Array(ids.enumerated()), id: \.element) { i, id in
                    let o = i - fi
                    let a = abs(o)
                    if a <= 4 {
                        let x = CGFloat(o) * cw * 0.62 + (o == 0 ? 0 : CGFloat(o.signum()) * cw * 0.35)
                        let fly = launching && o != 0 ? CGFloat(o.signum()) * geo.size.width : 0
                        art(id)
                            .frame(width: cw, height: ch)
                            // A solid card behind, so a game without cover art still reads over the trailer.
                            .background(LinearGradient(colors: [Color(white: 0.2), Color(white: 0.09)], startPoint: .top, endPoint: .bottom))
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .stroke(Color.white.opacity(0.14), lineWidth: 0.8))
                            // The focus ring sits just outside the cover, as in the prototype.
                            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .stroke(theme.accent.color, lineWidth: 2.5).padding(-5)
                                .opacity(o == 0 && !launching ? 1 : 0))
                            .shadow(color: .black.opacity(0.45), radius: o == 0 ? 18 : 8, y: 10)
                            .rotation3DEffect(.degrees(o == 0 ? 0 : Double(-o.signum()) * 45), axis: (x: 0, y: 1, z: 0), perspective: 0.5)
                            .scaleEffect(o == 0 ? (launching ? 1.1 : 1.06) : 0.82)
                            .opacity(launching && o != 0 ? 0 : (a > 3 ? 0 : 1 - Double(a) * 0.18))
                            .zIndex(Double(10 - a))
                            .position(x: centerX + x + fly, y: centerY)
                            .onTapGesture { tapped(id) }
                    }
                }
                if let detailsView, !launching {
                    // Tall panel at the right edge; its contents fade up just after it lands.
                    detailsView
                        .frame(width: panelW, height: store ? min(ch * 1.22, geo.size.height) : geo.size.height - 6)
                        .offset(x: details ? 0 : panelW * 1.15)
                        .opacity(details ? 1 : 0)
                        // The name is hidden while the panel is out, so the panel may use its room too.
                        .position(x: geo.size.width * 0.97 - panelW / 2, y: store ? centerY : geo.size.height / 2)
                        .zIndex(200)
                        .allowsHitTesting(details)
                }
                if launching, let game = launchingGame {
                    launchInfo(game)
                        .frame(width: min(geo.size.width * 0.46, 460), alignment: .leading)
                        .position(x: centerX + cw * 0.65 + min(geo.size.width * 0.46, 460) / 2 + 20, y: centerY)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                        .zIndex(200)
                }
            }
            .animation(.timingCurve(0.2, 0.8, 0.2, 1, duration: 0.45), value: fi)
            .animation(.timingCurve(0.2, 0.8, 0.2, 1, duration: 0.55), value: details)
            .animation(.spring(response: 0.6, dampingFraction: 0.86), value: launching)
        }
        .frame(height: store ? height * 1.1 : nil)
        .frame(maxHeight: store ? nil : .infinity)
        .onAppear { restartDwell() }
        .onChange(of: focusedID) { _, _ in restartDwell(keepPanel: true) }
    }

    private func flowDetailsPanel(_ game: LibraryEntry) -> some View {
        let playtime = game.steamAppID.flatMap { store.playtime[$0]?.played }
        let mods = ModLibrary.shared.mods(game)
        let source = game.steamAppID != nil ? "Steam" : game.gogID != nil ? "GOG" : game.epicAppName != nil ? "Epic Games" : "PC"
        let meta = [source, game.lastPlayed.map { "Played \($0.formatted(.relative(presentation: .named)))" }].compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 0) {
            Text(game.title).font(.title3.weight(.bold)).lineLimit(2).minimumScaleFactor(0.7)
            Text(meta).font(.subheadline).foregroundStyle(.white.opacity(0.65)).lineLimit(1)
                .padding(.top, 2).padding(.bottom, 10)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                flowFact(playtime ?? (game.lastPlayed.map { $0.formatted(.relative(presentation: .named)) } ?? "Not yet"), "Played", "clock.fill")
                flowFact(mods.isEmpty ? "None" : "\(mods.filter(\.enabled).count) on", "Mods", "puzzlepiece.extension.fill")
                if let bytes = game.folderBytes, bytes > 0 {
                    flowFact(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file), "Size", "internaldrive.fill")
                }
                flowFact(GameTheme.enabled ? (gameTheme.isMuted(gameTheme.appID) ? "Muted" : "On") : "Off", "Music", "music.note")
            }
            Spacer(minLength: 14)
            HStack(spacing: 6) {
                flowPill("a.circle.fill", "Play", filled: true)
                flowPill("x.circle.fill", "Mods", filled: false)
                flowPill("y.circle.fill", "Options", filled: false)
            }
        }
        .foregroundStyle(.white)
        // The contents rise in just after the panel slides in (the prototype's .15s delay).
        .opacity(flowDetails ? 1 : 0)
        .offset(y: flowDetails ? 0 : 6)
        .animation(.easeOut(duration: 0.4).delay(flowDetails ? 0.15 : 0), value: flowDetails)
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .modifier(GlassPanel(cornerRadius: 24))
    }

    /// Y on Home: the game's options inside the details panel instead of a full-screen page.
    private var optionsInPanel: Bool {
        section == .games && page != nil && page?.id == current?.id
    }

    private func optionsPanel(_ entry: LibraryEntry) -> some View {
        let rows = pageRows(entry)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Options").font(.title3.weight(.bold))
                Spacer()
                ButtonHint(glyph: "b.circle.fill", label: "Back")
            }
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 8) {
                        ForEach(rows.indices, id: \.self) { i in
                            optionRow(rows[i].title, value: rows[i].value, focused: i == pageFocus, prominent: i == 0)
                                .id("panel-row-\(i)")
                                .onTapGesture { pageFocus = i; UISound.shared.play(i == 0 ? .launch : .select); rows[i].action(i == 0 ? 0 : 1) }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .onChange(of: pageFocus) { _, i in withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("panel-row-\(i)", anchor: .center) } }
            }
        }
        .foregroundStyle(.white)
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .modifier(GlassPanel(cornerRadius: 24))
        .transition(.opacity)
    }

    /// X on Home: the game's mods inside the details panel; A turns one on or off.
    private func modsPanel(_ entry: LibraryEntry) -> some View {
        let mods = ModLibrary.shared.mods(entry)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Mods").font(.title3.weight(.bold))
                Spacer()
                ButtonHint(glyph: "b.circle.fill", label: "Back")
            }
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 8) {
                        if mods.isEmpty {
                            Text("No mods for this game yet.").font(.subheadline).foregroundStyle(.white.opacity(0.65))
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                        }
                        ForEach(Array(mods.enumerated()), id: \.element.id) { i, mod in
                            optionRow(mod.name, value: mod.enabled ? "On" : "Off", focused: i == panelModsFocus)
                                .id("panel-mod-\(i)")
                                .onTapGesture {
                                    panelModsFocus = i
                                    try? GameMods.setEnabled(!mod.enabled, mod, entry); ModLibrary.shared.refresh()
                                    UISound.shared.play(.select)
                                }
                        }
                        optionRow(mods.isEmpty ? "Find mods" : "Find more mods", value: nil, focused: panelModsFocus == mods.count)
                            .id("panel-mod-\(mods.count)")
                            .onTapGesture { panelMods = nil; modsSelect = entry.id; openMods(nil) }
                    }
                    .padding(.vertical, 4)
                }
                .onChange(of: panelModsFocus) { _, i in withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("panel-mod-\(i)", anchor: .center) } }
            }
        }
        .foregroundStyle(.white)
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .modifier(GlassPanel(cornerRadius: 24))
        .transition(.opacity)
    }

    private func flowPill(_ glyph: String, _ label: String, filled: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: glyph).foregroundStyle(filled ? .white : ButtonHint.tint(glyph))
            Text(label).lineLimit(1).minimumScaleFactor(0.8)
        }
        .font(.subheadline.weight(.semibold))
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background { if filled { Capsule().fill(theme.accent.color) } }
        .overlay { if !filled { Capsule().stroke(.white.opacity(0.35), lineWidth: 0.8) } }
    }

    private func flowFact(_ value: String, _ label: String, _ symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(label, systemImage: symbol).font(.caption2.weight(.semibold)).foregroundStyle(.white.opacity(0.65))
            Text(value).font(.subheadline.weight(.bold)).lineLimit(1).minimumScaleFactor(0.7)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func launchInfo(_ game: LibraryEntry) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(game.title).font(.largeTitle.weight(.heavy)).lineLimit(2).minimumScaleFactor(0.6)
            Text(model.launching ? "Loading \(game.title)…" : "Starting…")
                .font(.headline).foregroundStyle(.white.opacity(0.75))
                .contentTransition(.opacity)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.18))
                    Capsule().fill(theme.accent.color).frame(width: g.size.width * launchProgress)
                        .shadow(color: theme.accent.color.opacity(0.6), radius: 6)
                }
            }
            .frame(height: 6)
            ButtonHint(glyph: "b.circle.fill", label: "Stop").padding(.top, 4)
        }
        .foregroundStyle(.white)
    }

    /// Xbox / PS5-style console app tile (Store, Settings) in visionOS Liquid Glass.
    private func homeAppTile(title: String, subtitle: String, symbol: String, colors: [Color]) -> some View {
        ZStack {
            LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
            Rectangle().fill(.ultraThinMaterial.opacity(0.45))
            RadialGradient(colors: [.white.opacity(0.22), .clear], center: .topLeading, startRadius: 10, endRadius: 220)
            VStack(spacing: 14) {
                Spacer(minLength: 0)
                Image(systemName: symbol)
                    .font(.system(size: 46, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 84, height: 84)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().stroke(.white.opacity(0.35), lineWidth: 1.2))
                    .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
                VStack(spacing: 3) {
                    Text(title).font(.headline.weight(.heavy)).foregroundStyle(.white)
                    Text(subtitle).font(.caption2.weight(.semibold)).foregroundStyle(.white.opacity(0.72)).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
        }
    }

    // A row of covers; the focused one larger, outlined and centred.
    private func shelf<Art: View>(ids: [AnyHashable], focusedID: AnyHashable?, height: CGFloat,
                                  wideID: AnyHashable? = nil,
                                  @ViewBuilder art: @escaping (AnyHashable) -> Art,
                                  tapped: @escaping (AnyHashable) -> Void) -> some View {
        let width = height * 2 / 3
        return ScrollViewReader { reader in
            ScrollView(.horizontal, showsIndicators: false) {
                // A plain HStack: a lazy one estimated the wide "Jump back in" tile's
                // width wrongly and scrolled the first game under the Dynamic Island.
                HStack(spacing: 22) {
                    // The row's start (the island margin) as a target: the first game
                    // cannot be centred, so it scrolls here instead.
                    // Plus half of what the first tile grows when focused (1.1×), so its
                    // grown edge still clears the island.
                    let firstWidth = ids.first == wideID ? height * 16 / 9 : width
                    Color.clear.frame(width: max(side - 22, 0) + firstWidth * 0.05 + 4, height: 1).id(Self.shelfStart)
                    ForEach(ids, id: \.self) { id in
                        let on = id == focusedID
                        let focusRim = LinearGradient(
                            colors: [.white.opacity(0.95), theme.accent.color.opacity(0.85), .white.opacity(0.55)],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        )
                        art(id)
                            .frame(width: id == wideID ? height * 16 / 9 : width, height: height)
                            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .stroke(on ? AnyShapeStyle(focusRim) : AnyShapeStyle(Color.white.opacity(0.14)), lineWidth: on ? 2.5 : 1)
                            )
                            // Single shadow on the focused cover only (avoids dual offscreen blur passes per frame).
                            .shadow(color: on ? theme.accent.color.opacity(0.32) : .clear, radius: on ? 14 : 0, y: on ? 8 : 0)
                            .scaleEffect(on ? 1.09 : 0.87)
                            .opacity(on ? 1 : 0.64)
                            .animation(.spring(response: 0.3, dampingFraction: 0.8), value: on)
                            .id(id)
                            .onTapGesture { tapped(id) }
                    }
                }
                .padding(.trailing, side).padding(.vertical, height * 0.1)
            }
            // The focused tile's glow and shadow reach past the row; clipped, they drew a box.
            .scrollClipDisabled()
            // Covers fade out at both edges instead of sliding under the Dynamic Island;
            // the mask reaches past the row vertically so the glow is not cut.
            .mask {
                GeometryReader { g in
                    let edge = min(side / g.size.width, 0.2)
                    LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .clear, location: edge * 0.35),
                                           .init(color: .black, location: edge), .init(color: .black, location: 1 - edge),
                                           .init(color: .clear, location: 1 - edge * 0.35), .init(color: .clear, location: 1)],
                                   startPoint: .leading, endPoint: .trailing)
                }
                .padding(.vertical, -60)
            }
            .padding(.horizontal, -side)
            .frame(height: height * 1.2)
            .onAppear { if let focusedID { scroll(reader, to: focusedID, in: ids) } }
            .onChange(of: focusedID) { _, id in
                guard let id else { return }
                withAnimation(.easeInOut(duration: 0.25)) { scroll(reader, to: id, in: ids) }
            }
        }
    }

    private static let shelfStart = "shelf-start"

    /// The first game sits at the row's start; the others are centred.
    private func scroll(_ reader: ScrollViewProxy, to id: AnyHashable, in ids: [AnyHashable]) {
        if id == ids.first { reader.scrollTo(Self.shelfStart, anchor: .leading) }
        else { reader.scrollTo(id, anchor: .center) }
    }

    // MARK: Game card

    private static let cardSpring = Animation.spring(response: 0.42, dampingFraction: 0.84)

    private func openCard(_ game: LibraryEntry) {
        if let id = game.steamAppID ?? game.steamID { StoreDetailsModel.shared.requestSteam(id) }
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        UISound.shared.play(.select)
        cardFocus = 0
        withAnimation(Self.cardSpring) { card = game }
    }

    private func closeCard() {
        UISound.shared.play(.back)
        withAnimation(Self.cardSpring) { card = nil }
    }

    private func cardAction(_ entry: LibraryEntry) {
        if cardFocus == 0 {
            UISound.shared.play(.launch)
            withAnimation(Self.cardSpring) { card = nil }
            play(entry)
        } else {
            UISound.shared.play(.select)
            withAnimation(Self.cardSpring) { card = nil }
            pageFocus = 0; page = entry
        }
    }

    /// The focused game, grown into a glass card in place: cover, name, a short
    /// description (Steam), developer, last played, size, then Play and Settings.
    private func gameCard(_ entry: LibraryEntry, size: CGSize) -> some View {
        let coverH = min(size.height * 0.5, 320)
        let info = (entry.steamAppID ?? entry.steamID).flatMap { StoreDetailsModel.shared.info["steam:\($0)"] }
        let store = entry.steamAppID != nil ? "STEAM" : entry.gogID != nil ? "GOG" : entry.epicAppName != nil ? "EPIC" : "PC"
        return ZStack {
            Color.black.opacity(0.45).ignoresSafeArea()
                .onTapGesture { closeCard() }
                .transition(.opacity)
            HStack(alignment: .center, spacing: 24) {
                LibraryArtwork(entry: entry)
                    .matchedGeometryEffect(id: entry.id, in: cardSpace, isSource: card?.id == entry.id)
                    .frame(width: coverH * 2 / 3, height: coverH)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(.white.opacity(0.2), lineWidth: 1))
                    .shadow(color: .black.opacity(0.5), radius: 20, y: 10)
                VStack(alignment: .leading, spacing: 12) {
                    Text(entry.title).font(.title.weight(.bold)).lineLimit(2).minimumScaleFactor(0.7)
                    Text(store).font(.caption2.weight(.heavy)).kerning(1)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(theme.accent.color.opacity(0.35), in: Capsule())
                        .overlay(Capsule().stroke(theme.accent.color.opacity(0.7), lineWidth: 1))
                    if let text = info?.description, !text.isEmpty {
                        Text(text).font(.subheadline).foregroundStyle(.white.opacity(0.75)).lineLimit(3)
                    }
                    HStack(alignment: .top, spacing: 22) {
                        if let dev = info?.developer, !dev.isEmpty { cardFact("Developer", dev) }
                        cardFact("Last played", entry.lastPlayed.map { $0.formatted(.relative(presentation: .named)) } ?? "Never")
                        if let bytes = entry.folderBytes, bytes > 0 {
                            cardFact("Installed", ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                        }
                    }
                    HStack(spacing: 12) {
                        cardButton("Play", symbol: "play.fill", focused: cardFocus == 0) { cardFocus = 0; cardAction(entry) }
                        cardButton("Settings", symbol: "gearshape.fill", focused: cardFocus == 1) { cardFocus = 1; cardAction(entry) }
                    }
                    .padding(.top, 4)
                }
                .frame(maxWidth: 380, alignment: .leading)
                .transition(.opacity.combined(with: .move(edge: .trailing)))
            }
            .foregroundStyle(.white)
            .padding(24)
            .background {
                RoundedRectangle(cornerRadius: 30, style: .continuous).fill(.clear)
                    .homeCardGlass()
            }
            .padding(.horizontal, side)
            .transition(.scale(scale: 0.92).combined(with: .opacity))
        }
    }

    private func cardFact(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.white.opacity(0.55))
            Text(value).font(.subheadline.weight(.semibold)).lineLimit(1)
        }
    }

    private func cardButton(_ title: String, symbol: String, focused: Bool, action: @escaping () -> Void) -> some View {
        let isPrimary = symbol == "play.fill"
        return Button(action: action) {
            Label(title, systemImage: symbol).font(.headline)
                .foregroundStyle(focused && isPrimary ? theme.accent.onAccent : .white)
                .frame(minWidth: 126).padding(.vertical, 12).padding(.horizontal, 18)
                .background(
                    focused ? (isPrimary ? theme.accent.color : Color.white.opacity(0.22)) : Color.white.opacity(0.08),
                    in: Capsule()
                )
                .overlay(Capsule().stroke(
                    LinearGradient(colors: [.white.opacity(focused ? 0.9 : 0.22), .white.opacity(focused ? 0.35 : 0.06)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    lineWidth: focused ? 1.8 : 1))
                .shadow(color: focused ? (isPrimary ? theme.accent.color.opacity(0.45) : .white.opacity(0.2)) : .clear, radius: 12)
                .scaleEffect(focused ? 1.04 : 1)
        }
        .buttonStyle(.plain)
        .animation(.snappy(duration: 0.18), value: focused)
    }

    // MARK: Game page

    private struct Row {
        let title: String
        let value: String?
        let action: (Int) -> Void   // +1 next / -1 previous / 0 select
    }

    private func pageRows(_ entry: LibraryEntry) -> [Row] {
        func update(_ change: (inout LibraryEntry) -> Void) {
            var e = entry; change(&e); model.save(e); page = e
        }
        let fx: [Double?] = [nil, 1.5, 2]
        let fxIndex = fx.firstIndex { $0 == entry.metalFXUpscale } ?? 0
        let fps = [3, 4, 1, 0]
        let fpsNames = [3: "30 FPS", 4: "40 FPS", 1: "60 FPS", 0: "Display maximum", 2: "Uncapped"]
        let fpsIndex = fps.firstIndex(of: entry.fpsMode) ?? 2
        let sizes = ResolutionChoices.groups().flatMap(\.choices)
        let sizeIndex = sizes.firstIndex { $0.value == entry.resolution } ?? 0
        return [
            Row(title: "Play", value: nil) { _ in page = nil; play(entry) },
            Row(title: "Graphics preset", value: GraphicsPreset.current(entry)?.label ?? "Custom") { d in
                update { GraphicsPreset.next(after: $0, d).apply(to: &$0) }
            },
            Row(title: "MetalFX upscaling", value: entry.metalFXUpscale.map { $0 == 2 ? "2×" : "1.5×" } ?? "Off") { d in
                update { $0.metalFXUpscale = fx[(fxIndex + (d < 0 ? fx.count - 1 : 1)) % fx.count] }
            },
            Row(title: "FPS limit", value: fpsNames[entry.fpsMode] ?? "60 FPS") { d in
                update { $0.fpsMode = fps[(fpsIndex + (d < 0 ? fps.count - 1 : 1)) % fps.count] }
            },
            Row(title: "Resolution", value: sizes.indices.contains(sizeIndex) ? sizes[sizeIndex].label : entry.resolution) { d in
                guard !sizes.isEmpty else { return }
                update { $0.resolution = sizes[(sizeIndex + (d < 0 ? sizes.count - 1 : 1)) % sizes.count].value }
            },
            Row(title: "Fast CPU mode", value: entry.fastCPU == true ? "On" : "Off") { _ in
                update { $0.fastCPU = $0.fastCPU == true ? nil : true }
            },
        ] + rendererRows(entry, update: update) + buttonRows(entry, update: update) + (UnrealFix.isUnreal(entry) ? [
            Row(title: "Unreal Engine: DirectX 11", value: UnrealFix.enabled(entry) ? "On" : "Off") { _ in
                update { UnrealFix.toggle(&$0) }
            },
        ] : []) + [
            Row(title: "Mods", value: modsValue(entry)) { _ in
                // A Steam game shown without a saved entry gets one, so its mods keep a home.
                if !model.entries.contains(where: { $0.id == entry.id }) { model.save(entry) }
                page = nil
                openMods(entry)
            },
            Row(title: "Delete game", value: nil) { _ in confirmDelete = entry },
        ]
    }

    private func modsValue(_ entry: LibraryEntry) -> String {
        let mods = ModLibrary.shared.mods(entry)
        return mods.isEmpty ? "None" : "\(mods.filter(\.enabled).count) on"
    }

    private func openMods(_ entry: LibraryEntry?) {
        modsStart = entry
        withAnimation(.easeInOut(duration: 0.2)) { modsOpen = true }
    }

    /// EmuPC: games EmuPC can run through Direct3D or OpenGL (GOGLaunchOverride).
    private func rendererRows(_ entry: LibraryEntry, update: @escaping ((inout LibraryEntry) -> Void) -> Void) -> [Row] {
        guard GOGLaunchOverride.hasRendererChoice(entry) else { return [] }
        return [Row(title: "Renderer", value: GOGLaunchOverride.wantsOpenGL(entry) ? "OpenGL" : "Direct3D 9") { _ in
            update {
                var lines = $0.config?.components(separatedBy: "\n").filter { !$0.isEmpty } ?? []
                if GOGLaunchOverride.wantsOpenGL($0) { lines.removeAll { $0 == GOGLaunchOverride.openGLLine } }
                else { lines.append(GOGLaunchOverride.openGLLine) }
                $0.config = lines.isEmpty ? nil : lines.joined(separator: "\n")
            }
        }]
    }

    /// EmuPC: the game's controller layout: the global one, or its own
    /// (starting from the global one), then one row per button while it is its own.
    private func buttonRows(_ entry: LibraryEntry, update: @escaping ((inout LibraryEntry) -> Void) -> Void) -> [Row] {
        [Row(title: "Controller layout", value: entry.buttonLayout == nil ? "Global" : "This game") { _ in
            LayoutEditor.shared.show(game: entry) { edited in
                update { $0.buttonLayout = edited.buttonLayout }
            }
        }]
    }

    private func gamePage(_ entry: LibraryEntry) -> some View {
        let rows = pageRows(entry)
        return DetailPanel(side: side, close: { UISound.shared.play(.back); page = nil },
                           hints: [("a.circle.fill", pageFocus == 0 ? "Play" : "Change"), ("b.circle.fill", "Back")],
                           scrollTo: "row-\(pageFocus)") {
            LibraryArtwork(entry: entry)
        } backdrop: {
            LibraryArtwork(entry: entry, backdrop: true)
        } content: {
                    Text(entry.title).font(.title.weight(.heavy)).lineLimit(2).minimumScaleFactor(0.7)
                        .padding(.bottom, 4)
                    ForEach(rows.indices, id: \.self) { i in
                        optionRow(rows[i].title, value: rows[i].value, focused: i == pageFocus, prominent: i == 0)
                            .id("row-\(i)")
                            .onTapGesture { pageFocus = i; UISound.shared.play(i == 0 ? .launch : .select); rows[i].action(i == 0 ? 0 : 1) }
                    }
                    Text("Left and right change a setting. B to go back.").font(.footnote).foregroundStyle(.secondary)
                        .padding(.top, 4)
        }
    }

    private func optionRow(_ title: String, value: String?, focused: Bool, prominent: Bool = false) -> some View {
        let isProminentFocused = focused && prominent
        let fill: Color = isProminentFocused
            ? theme.accent.color
            : (focused ? theme.accent.color.opacity(0.22) : Color.white.opacity(0.06))
        let rim = LinearGradient(
            colors: [.white.opacity(focused ? 0.85 : 0.14), theme.accent.color.opacity(focused ? 0.65 : 0.0)],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
        return HStack {
            Text(title).font(.headline.weight(prominent ? .heavy : .semibold))
            Spacer()
            if let value {
                HStack(spacing: 8) {
                    if focused { Image(systemName: "chevron.left").font(.caption.weight(.bold)) }
                    Text(value).font(.headline)
                    if focused { Image(systemName: "chevron.right").font(.caption.weight(.bold)) }
                }
                .foregroundStyle((isProminentFocused ? theme.accent.onAccent : Color.white).opacity(focused ? 0.95 : 0.7))
            }
        }
        .foregroundStyle(isProminentFocused ? theme.accent.onAccent : .white)
        .padding(.horizontal, 18).padding(.vertical, 11)
        .background(fill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(rim, lineWidth: focused ? 1.8 : 1))
        .shadow(color: focused ? theme.accent.color.opacity(prominent ? 0.4 : 0.22) : .clear, radius: 10)
        .animation(.easeOut(duration: 0.15), value: focused)
        .contentShape(Rectangle())
    }

    // MARK: Download

    private func downloadAction(_ appID: Int) -> (label: String, state: String?) {
        guard store.signedIn else { return ("Sign in first", "Sign in to Steam in the touch library (☰), then come back.") }
        if let d = store.downloads[appID] {
            switch d.state {
            case .active: return ("Pause", "Downloading \(Int(d.progress.fraction * 100))%")
            case .queued: return ("Pause", "Waiting to download")
            case .paused: return ("Resume", "Paused at \(Int(d.progress.fraction * 100))%")
            case .failed(let why): return ("Try again", "Failed: \(why)")
            }
        }
        return ("Download", nil)
    }

    /// A GOG game's A action and its state line.
    private func gogAction(_ id: String) -> (label: String, state: String?) {
        if let d = gog.downloads[id] {
            switch d.state {
            case .active: return ("Pause", d.total > 0 ? "Downloading \(Int(d.fraction * 100))%" : "Preparing…")
            case .queued: return ("Pause", "Waiting to download")
            case .paused: return ("Resume", "Paused at \(Int(d.fraction * 100))%")
            case .failed(let why): return ("Try again", "Failed: \(why)")
            }
        }
        return ("Download", nil)
    }

    private func epicAction(_ app: String) -> (label: String, state: String?) {
        if let d = epic.downloads[app] {
            switch d.state {
            case .active: return ("Pause", d.total > 0 ? "Downloading \(Int(d.fraction * 100))%" : "Preparing…")
            case .queued: return ("Pause", "Waiting to download")
            case .paused: return ("Resume", "Paused at \(Int(d.fraction * 100))%")
            case .failed(let why): return ("Try again", "Failed: \(why)")
            }
        }
        return ("Download", nil)
    }

    private func runStoreAction(_ item: StoreItem) {
        switch item {
        case .epic(let app):
            if let d = epic.downloads[app], d.state == .active || d.state == .queued { epic.pause(app) } else { epic.install(app) }
        case .steam(let id): runDownloadAction(id)
        case .gog(let id):
            if let d = gog.downloads[id], d.state == .active || d.state == .queued { gog.pause(id) } else { gog.install(id) }
        }
    }

    private func storeTileInfo(_ item: StoreItem) -> (title: String, source: String, image: URL?, fraction: Double?) {
        switch item {
        case .steam(let id):
            let name = refreshStoreCache().steamNames[id]
            return (name ?? "", "STEAM", SteamCatalog.hero(id), store.downloads[id].map { $0.progress.fraction })
        case .gog(let id):
            let g = gog.owned.first { $0.id == id }
            return (g?.title ?? "", "GOG", g?.image.flatMap(URL.init(string:)), gog.downloads[id].map(\.fraction))
        case .epic(let app):
            let g = epic.owned.first { $0.appName == app }
            return (g?.title ?? "", "EPIC", g?.banner, epic.downloads[app].map(\.fraction))
        }
    }

    private func requestInfo(_ item: StoreItem) {
        // The page's About too, so it is usually ready before the page opens.
        switch item {
        case .steam(let id): compat.request(id); StoreDetailsModel.shared.requestSteam(id)
        case .gog(let id): storeCompat.requestGOG(id); gog.requestSize(id); StoreDetailsModel.shared.requestGOG(id)
        case .epic(let app):
            epic.requestSize(app)
            if let g = epic.owned.first(where: { $0.appName == app }) {
                SteamTitleMatch.shared.request(g.title)
                storeCompat.requestEpic(g)
                StoreDetailsModel.shared.requestEpic(g)
            }
        }
    }

    /// The Store: a sidebar of filters and a grid of wide tiles (landscape), or
    /// filter pills over the grid (portrait).
    @ViewBuilder private func downloadSection(height: CGFloat) -> some View {
        GeometryReader { geo in
            let portrait = geo.size.width < geo.size.height
            let sidebar: CGFloat = min(190, geo.size.width * 0.24)
            let gridWidth = portrait ? geo.size.width : geo.size.width - sidebar - 16
            let columns = portrait ? max(2, min(4, Int(gridWidth / 210))) : 1
            let _ = DispatchQueue.main.async { if storeColumns != columns { storeColumns = columns } }
            if portrait {
                VStack(alignment: .leading, spacing: 12) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) { ForEach(StoreFilter.allCases, id: \.self) { filterPill($0) } }
                    }
                    storeGrid(columns: columns)
                }
            } else {
                HStack(alignment: .top, spacing: 16) {
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(StoreFilter.allCases, id: \.self) { filterRow($0) }
                        }
                        .padding(8)
                    }
                    .frame(width: sidebar)
                    .modifier(GlassPanel(cornerRadius: 24))
                    storeFlow(height: geo.size.height)
                        .frame(maxHeight: .infinity)
                }
            }
        }
        .padding(.top, 12)
    }

    private func filterRow(_ filter: StoreFilter) -> some View {
        let selected = filter == storeFilter
        let focused = selected && storeInSidebar
        return Label(filter.title, systemImage: filter.symbol)
            .font(.subheadline.weight(selected ? .bold : .medium))
            .lineLimit(1).minimumScaleFactor(0.8)
            .foregroundStyle(focused ? theme.accent.onAccent : .white.opacity(selected ? 1 : 0.72))
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(focused ? theme.accent.color : (selected ? Color.white.opacity(0.14) : Color.clear),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(.white.opacity(focused ? 0.65 : (selected ? 0.22 : 0)), lineWidth: 1))
            .overlay(alignment: .leading) {
                if selected && !focused { Capsule().fill(theme.accent.color).frame(width: 3.5, height: 20).offset(x: 2) }
            }
            .contentShape(Rectangle())
            .onTapGesture { storeFilter = filter; downloadFocus = 0; storeInSidebar = false }
    }

    private func filterPill(_ filter: StoreFilter) -> some View {
        let selected = filter == storeFilter
        return Text(filter.title).font(.subheadline.weight(.semibold)).lineLimit(1).fixedSize()
            .foregroundStyle(selected ? theme.accent.onAccent : .white.opacity(0.85))
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(selected ? theme.accent.color : Color.white.opacity(0.1), in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(selected ? 0.65 : 0.18), lineWidth: 1))
            .onTapGesture { storeFilter = filter; downloadFocus = 0 }
    }

    @ViewBuilder private func storeGrid(columns: Int) -> some View {
        let items = filteredStore
        if items.isEmpty {
            VStack {
                Spacer()
                message(storeFilter == .all ? (store.signedIn || gog.signedIn || epic.signedIn ? "Everything you own is installed" : "Sign in to a store")
                                            : "Nothing here",
                        detail: storeFilter == .all ? "Sign in to Steam, GOG or Epic in the touch library (☰ › Download games)."
                                                    : "Pick another filter on the left.",
                        symbol: "bag")
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else {
            ScrollViewReader { reader in
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: columns), spacing: 14) {
                        ForEach(Array(items.enumerated()), id: \.element) { index, item in
                            storeTile(item, focused: !storeInSidebar && index == min(downloadFocus, items.count - 1))
                                .id(item)
                                .onTapGesture {
                                    if index == downloadFocus && !storeInSidebar { downloadPageFocus = 0; downloadPage = item }
                                    else { downloadFocus = index; storeInSidebar = false }
                                }
                                .onAppear { requestInfo(item) }
                        }
                    }
                    .padding(6)
                }
                .onChange(of: downloadFocus) { _, i in
                    guard items.indices.contains(i) else { return }
                    withAnimation(.easeInOut(duration: 0.2)) { reader.scrollTo(items[i], anchor: .center) }
                }
            }
        }
    }

    private func storeTile(_ item: StoreItem, focused: Bool) -> some View {
        let info = storeTileInfo(item)
        let v = verdict(item)
        let focusRim = LinearGradient(
            colors: [.white.opacity(0.95), theme.accent.color.opacity(0.9), .white.opacity(0.5)],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
        // A fixed 16:9 box; the art fills it and is cropped to it.
        return Color.clear
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                AsyncImage(url: info.image) { $0.resizable().scaledToFill() } placeholder: {
                    ZStack { Color.white.opacity(0.08); Image(systemName: "gamecontroller.fill").font(.title).foregroundStyle(.white.opacity(0.3)) }
                }
            }
            .overlay { LinearGradient(colors: [.clear, .black.opacity(0.82)], startPoint: .center, endPoint: .bottom) }
            .overlay(alignment: .topTrailing) {
                HStack(spacing: 5) {
                    Text(info.source).font(.caption2.weight(.heavy)).kerning(0.6)
                    if let v { Image(systemName: v.symbol).font(.caption2.weight(.bold)).foregroundStyle(v.color) }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.24), lineWidth: 0.8))
                .padding(8)
            }
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(info.title).font(.caption.weight(.bold)).lineLimit(2)
                    if let f = info.fraction { ProgressView(value: f).tint(theme.accent.color) }
                }
                .foregroundStyle(.white)
                .padding(10)
            }
            .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(focused ? AnyShapeStyle(focusRim) : AnyShapeStyle(Color.white.opacity(0.14)), lineWidth: focused ? 2.5 : 1)
        )
        .scaleEffect(focused ? 1.04 : 1)
        .shadow(color: focused ? theme.accent.color.opacity(0.35) : .black.opacity(0.2), radius: focused ? 14 : 4, y: 6)
        .animation(.spring(response: 0.28, dampingFraction: 0.82), value: focused)
    }

    private func storeTitle(_ name: String, source: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(source.uppercased()).font(.caption.weight(.heavy)).foregroundStyle(theme.accent.color)
            Text(name).font(.system(size: 40, weight: .heavy)).lineLimit(2).minimumScaleFactor(0.6)
                .foregroundStyle(.white).shadow(radius: 12)
        }
    }

    private func bytesText(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    /// The compatibility estimate (anti-cheat, Steam's minimum requirements) and its first reason.
    private func compatibilityLine(_ appID: Int) -> some View {
        compatibilityContent(appID).task(id: appID) { compat.request(appID) }
    }

    @ViewBuilder private func compatibilityContent(_ appID: Int) -> some View {
        if let report = compat.reports[appID] {
            HStack(spacing: 8) {
                Image(systemName: report.verdict.symbol).foregroundStyle(report.verdict.color)
                Text(report.verdict.title).foregroundStyle(report.verdict.color)
                if let reason = report.reasons.first { Text(reason).foregroundStyle(.white.opacity(0.7)).lineLimit(1) }
            }
            .font(.headline)
        } else {
            HStack(spacing: 8) { ProgressView().tint(.white); Text("Checking compatibility…").foregroundStyle(.white.opacity(0.7)) }
                .font(.headline)
        }
    }

    private var installsExternally: Bool { importer.toExternal && drive.configured }

    /// Where it installs, the room there, and a warning when it does not fit.
    @ViewBuilder private func spaceLine(_ game: SteamOwnedGame) -> some View {
        let room = installsExternally ? drive.freeBytes : freeOnPhone
        let need = game.diskBytes ?? game.downloadBytes64
        HStack(spacing: 8) {
            Image(systemName: installsExternally ? "externaldrive.fill" : "iphone")
            Text("Installs to \(installsExternally ? (drive.name ?? "the external drive") : "this iPhone")")
            if let room { Text("· \(bytesText(room)) free") }
            if let need, let room, need > room {
                Text("· not enough space").foregroundStyle(.red)
            }
        }
        .font(.subheadline.weight(.semibold)).foregroundStyle(.white.opacity(0.75))
        .onAppear {
            freeOnPhone = (try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage
        }
    }

    private func downloadRows(_ item: StoreItem) -> [Row] {
        let label: String
        switch item {
        case .steam(let id): label = downloadAction(id).label
        case .gog(let id): label = gogAction(id).label
        case .epic(let app): label = epicAction(app).label
        }
        var rows = [Row(title: label, value: nil) { _ in runStoreAction(item) }]

        if drive.configured {
            rows.append(Row(title: "Install to", value: importer.toExternal ? (drive.name ?? "External drive") : "This iPhone") { _ in
                importer.toExternal.toggle()
            })
        }
        return rows
    }

    /// Y on a game in the Store: its store page, as a console shows one.
    private func downloadDetail(_ item: StoreItem) -> some View {
        let rows = downloadRows(item)
        let info: (title: String, source: String, poster: URL?, hero: URL?, key: String, size: StoreSize?) = {
            switch item {
            case .steam(let id):
                let g = store.owned.first { $0.id == id }
                let size = g.flatMap { g in g.downloadBytes64.map { StoreSize(download: $0, disk: g.diskBytes ?? $0) } }
                return (g?.name ?? "Game", "Steam", SteamCatalog.cover(id), SteamCatalog.hero(id), "steam:\(id)", size)
            case .gog(let id):
                let g = gog.owned.first { $0.id == id }
                let image = g?.image.flatMap(URL.init(string:))
                return (g?.title ?? "Game", "GOG", image, image, "gog:\(id)", gog.storeSizes[id])
            case .epic(let app):
                let g = epic.owned.first { $0.appName == app }
                return (g?.title ?? "Game", "Epic Games", g?.poster, g?.banner, "epic:\(app)", epic.sizes[app])
            }
        }()
        let report: GameCompatibility.Report? = {
            switch item {
            case .steam(let id): return compat.reports[id]
            default: return StoreCompatibilityModel.shared.reports[info.key]
            }
        }()
        return DetailPanel(side: side, close: { downloadPage = nil; shotFocus = nil },
                           hints: [("a.circle.fill", shotFocus != nil ? "View" : (downloadPageFocus == 0 ? rows[0].title : "Change")),
                                   ("b.circle.fill", "Back")],
                           scrollTo: shotFocus != nil ? "store-shots" : nil) {
            PosterImage(poster: info.poster, fallback: info.hero)
                .contentShape(Rectangle())
                .onTapGesture { openViewer(info.key, hero: info.hero, at: 0) }
        } backdrop: {
            AsyncImage(url: info.hero) { $0.resizable().scaledToFill() } placeholder: { Color.clear }
        } content: {
            Text(info.source.uppercased()).font(.caption.weight(.heavy)).foregroundStyle(theme.accent.color)
            Text(info.title).font(.largeTitle.weight(.heavy)).lineLimit(2).minimumScaleFactor(0.6)
            ForEach(rows.indices, id: \.self) { i in
                optionRow(rows[i].title, value: rows[i].value, focused: i == downloadPageFocus, prominent: i == 0)
                    .onTapGesture { downloadPageFocus = i; rows[i].action(1) }
            }
            switch item {
            case .steam(let id): if let download = store.downloads[id] { downloadProgress(download) }
            case .gog(let id):
                if let d = gog.downloads[id], d.total > 0 { ProgressView(value: d.fraction).tint(theme.accent.color) }
            case .epic(let app):
                if let d = epic.downloads[app], d.total > 0 { ProgressView(value: d.fraction).tint(theme.accent.color) }
            }
            // One size before downloading (the space it needs); while it downloads,
            // only the progress, whose total is what is really being fetched.
            let downloading: Bool = {
                switch item {
                case .steam(let id): return store.downloads[id] != nil
                case .gog(let id): return gog.downloads[id] != nil
                case .epic(let a): return epic.downloads[a] != nil
                }
            }()
            if let size = info.size, !downloading {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Label("Needs \(bytesText(size.disk)) of space", systemImage: "internaldrive")
                        .font(.headline).foregroundStyle(.white.opacity(0.9))
                    Text("\(bytesText(size.download)) download").font(.subheadline).foregroundStyle(.white.opacity(0.6))
                }
            }
            if let report {
                Label(report.verdict.title, systemImage: report.verdict.symbol)
                    .font(.title3.weight(.bold)).foregroundStyle(report.verdict.color)
                ForEach(report.reasons, id: \.self) {
                    Text("• " + $0).font(.subheadline).foregroundStyle(.white.opacity(0.75))
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if case .steam(let id) = item {
                compatibilityLine(id)
            }
            Text("ABOUT").font(.caption.weight(.heavy)).foregroundStyle(.white.opacity(0.6)).padding(.top, 6)
            StoreAboutSection(info: StoreDetailsModel.shared.info[info.key], onDark: true, open: { i in
                openViewer(info.key, hero: info.hero, at: i + (info.hero == nil ? 0 : 1))
            }, focused: shotFocus, accent: theme.accent.color)
                .task(id: info.key) {
                    switch item {
                    case .steam(let id): StoreDetailsModel.shared.requestSteam(id)
                    case .gog(let id): StoreDetailsModel.shared.requestGOG(id); gog.requestSize(id); StoreCompatibilityModel.shared.requestGOG(id)
                    case .epic(let app):
                        epic.requestSize(app)
                        if let g = epic.owned.first(where: { $0.appName == app }) {
                            StoreDetailsModel.shared.requestEpic(g); StoreCompatibilityModel.shared.requestEpic(g)
                        }
                    }
                }
        }
    }

    /// The download's state, a bar, and the bytes and speed while it runs.
    @ViewBuilder private func downloadProgress(_ download: SteamOwnedLibrary.Download) -> some View {
        let p = download.progress
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                switch download.state {
                case .queued: Text("Waiting to download")
                case .active: Text(p.phase == .preparing ? "Preparing…" : p.phase == .finishing ? "Finishing…" : "Downloading \(Int(p.fraction * 100))%")
                case .paused: Text("Paused at \(Int(p.fraction * 100))%")
                case .failed(let reason): Text("Failed: \(reason)").lineLimit(2)
                }
                Spacer()
                if download.state == .active, p.bytesPerSecond > 0 {
                    Text("\(bytesText(Int64(p.bytesPerSecond)))/s").monospacedDigit()
                }
            }
            .font(.headline)
            ProgressView(value: p.fraction).tint(download.state == .active ? .green : .white.opacity(0.6))
            if p.totalBytes > 0 {
                HStack {
                    Text("\(bytesText(Int64(p.doneBytes))) of \(bytesText(Int64(p.totalBytes)))")
                    Spacer()
                    if download.state == .active, p.bytesPerSecond > 0, p.totalBytes > p.doneBytes {
                        let seconds = Double(p.totalBytes - p.doneBytes) / p.bytesPerSecond
                        Text(Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2)) + " left")
                    }
                }
                .font(.subheadline.monospacedDigit()).foregroundStyle(.white.opacity(0.7))
            }
        }
        .padding(.vertical, 4)
    }

    /// Delete game's confirmation: A deletes, B keeps it.
    private func deleteConfirmation(_ entry: LibraryEntry) -> some View {
        ZStack {
            Color.black.opacity(0.75).ignoresSafeArea().onTapGesture { confirmDelete = nil }
            VStack(spacing: 18) {
                Image(systemName: "trash.fill").font(.system(size: 44)).foregroundStyle(.red)
                Text("Delete \(entry.title)?").font(.title.weight(.heavy)).multilineTextAlignment(.center).lineLimit(2)
                Text(GameDeletion.shared.summary(entry)).font(.headline).foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 30) {
                    ButtonHint(glyph: "a.circle.fill", label: "Delete").onTapGesture {
                        GameDeletion.shared.delete(entry); confirmDelete = nil; page = nil; focused = nil
                    }
                    ButtonHint(glyph: "b.circle.fill", label: "Keep").onTapGesture { confirmDelete = nil }
                }
                .padding(.top, 6)
            }
            .padding(32)
            .frame(maxWidth: 520)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .padding(side)
        }
        .foregroundStyle(.white)
    }

    private func runDownloadAction(_ appID: Int) {
        guard store.signedIn else { return }
        if let d = store.downloads[appID], d.state == .active || d.state == .queued { store.pause(appID) }
        else { store.install(appID) }
    }

    // MARK: Settings

    /// One controller-editable setting: its value as shown, how it changes
    /// (+1 next, -1 previous) and what it does.
    private struct Setting {
        let title: String
        let value: String?
        var note = ""
        let change: (Int) -> Void
    }

    private struct SettingsCategory {
        let title: String
        let symbol: String
        let items: [Setting]
    }

    private func cycle<T: Equatable>(_ list: [T], _ value: T, _ d: Int) -> T {
        let i = list.firstIndex(of: value) ?? 0
        return list[(i + (d < 0 ? list.count - 1 : 1)) % list.count]
    }

    private func setConfig(_ key: String, _ value: String?) {
        MadeiraConfig.set(key, value)
        LogStore.shared.log("[controller-settings] \(key) = \(value ?? "(default)")")
        settingsRevision += 1
    }

    private func settingsCategories() -> [SettingsCategory] {
        _ = settingsRevision
        func mb(_ v: Int, zero: String) -> String { v == 0 ? zero : v >= 1024 ? RuntimeMemorySyncSettings.gb(v) : "\(v) MB" }
        let modes = InterfaceMode.allCases
        let mode = InterfaceMode(rawValue: interface) ?? .automatic
        let promote = MadeiraConfig.flag("MADEIRA_PROMOTE", fallback: false)
        let general = SettingsCategory(title: "General", symbol: "gearshape.fill", items: [
            Setting(title: "Interface", value: mode.label,
                    note: "Automatic shows this screen while a controller is connected; Touch always shows the touch library.") { d in
                interface = cycle(modes, mode, d).rawValue
            },
            Setting(title: "Wi-Fi controllers", value: pads.running ? "On" : "Off",
                    note: "Other phones on your Wi-Fi join as players 2–4 by scanning the code.") { _ in pads.setEnabled(!pads.running) },
            Setting(title: "Game on TV / external display", value: display.enabled ? "On" : "Off",
                    note: "With a TV connected, the game fills it and this phone keeps the controls.") { _ in display.enabled.toggle() },
            Setting(title: "Hold the display at its maximum rate", value: promote ? "On" : "Off",
                    note: "Keeps a 120 Hz panel at 120 Hz in the 60 FPS limit. Uses more power.") { _ in
                setConfig("env.MADEIRA_PROMOTE", promote ? nil : "1")
            },
            Setting(title: "Low-memory profile", value: LowMemoryDevice.active ? "On" : "Off",
                    note: "For devices with 4 GB of RAM: 512 MB JIT pool, 1 GB video memory, a 2 GB swap file and 30 FPS for new games. On by itself on such devices. Applies to the next game.") { _ in
                LowMemoryDevice.set(!LowMemoryDevice.active); settingsRevision += 1
            },
            Setting(title: "Tabs across the top", value: showTabs ? "On" : "Off",
                    note: "Home, Store and Settings tabs, switched with LB and RB. Off: press the Xbox button (or View + Menu) for the guide.") { _ in
                showTabs.toggle()
            },
            Setting(title: "Keep my music playing", value: MusicNow.mix ? "On" : "Off",
                    note: "Game sound plays alongside your music instead of stopping it. The guide (Xbox button) has play, pause and skip for Apple Music.") { _ in
                MusicNow.mix.toggle(); settingsRevision += 1
            },
            Setting(title: "Heat guard", value: thermalGuard ? "On" : "Off",
                    note: "When the phone gets hot, games run at 30 FPS until it cools down, instead of stuttering.") { _ in
                thermalGuard.toggle()
            },
            Setting(title: "Auto-fit", value: autoFit ? "On" : "Off",
                    note: "When iOS closes a game for using too much memory, EmuPC makes that game lighter before the next play: smaller textures, then a lower resolution, then 30 FPS.") { _ in
                autoFit.toggle()
            },
            Setting(title: "Game music and trailers", value: GameTheme.enabled ? "On" : "Off",
                    note: "The focused game's trailer plays behind Home and Get games, with its music. Only Steam games have one.") { _ in
                GameTheme.enabled.toggle()
                settingsRevision += 1
                if !GameTheme.enabled { GameTheme.shared.stop() }
            },
            Setting(title: "Instant replay", value: instantReplay ? "On" : "Off",
                    note: "Keeps the last 30 seconds of the game; save them to Photos from the in-game guide.") { _ in
                instantReplay.toggle()
            },
            Setting(title: "Test a controller", value: nil,
                    note: "Shows each button, stick and trigger as you press it. Hold B to close.") { _ in
                controllerTest = true
            },
            Setting(title: "Extended logging", value: inputSettings.diagnostics ? "On" : "Off",
                    note: "More detail in the logs for fixing problems. Slower.") { _ in inputSettings.diagnostics.toggle() },
        ])
        let pool = RuntimeMemorySyncSettings.intKey("pool"), vram = RuntimeMemorySyncSettings.intKey("vram-mb")
        let swap = RuntimeMemorySyncSettings.intKey("swap-mb"), coverage = RuntimeMemorySyncSettings.currentCoverage()
        let coverages = RuntimeMemorySyncSettings.coverageChoices
        let engine = SyncEngine.current, eco = MadeiraConfig.bool("eco", default: false)
        let memory = SettingsCategory(title: "Memory & speed", symbol: "memorychip.fill", items: [
            Setting(title: "JIT pool", value: mb(pool, zero: "Standard (896 MB)"),
                    note: "Memory reserved for translated game code. Applies after restarting EmuPC.") { d in
                let v = cycle(RuntimeMemorySyncSettings.poolChoices, pool, d); setConfig("pool", v > 0 ? String(v) : nil)
            },
            Setting(title: "Video memory", value: mb(vram, zero: "Automatic"),
                    note: "How much graphics memory games are told they have. Applies after a restart.") { d in
                let v = cycle(RuntimeMemorySyncSettings.vramChoices, vram, d); setConfig("vram-mb", v > 0 ? String(v) : nil)
            },
            Setting(title: "Swap tier", value: mb(swap, zero: "Off"),
                    note: "Moves game data to storage when memory runs short, so big games crash less. Applies after a restart.") { d in
                let v = cycle(RuntimeMemorySyncSettings.swapChoices, swap, d); setConfig("swap-mb", v > 0 ? String(v) : nil)
            },
            Setting(title: "Swap coverage", value: coverages.first { $0.0 == coverage }?.1 ?? "Large allocations",
                    note: "What the swap tier moves. Broad saves the most memory but can break some games (Gang Beasts).") { d in
                let v = cycle(coverages.map(\.0), coverage, d)
                setConfig("env.MADEIRA_SWAP_COVERAGE", v.isEmpty ? (RuntimeMemorySyncSettings.swapModeBroad ? "classic" : nil) : v)
            },
            Setting(title: "Sync engine", value: engine.label, note: "How games' threads wait on each other. Fastsync is the default.") { d in
                SyncEngine.apply(cycle(SyncEngine.allCases, engine, d)); settingsRevision += 1
            },
            Setting(title: "Eco mode", value: eco ? "On" : "Off", note: "Games start at a low priority: less power, slower.") { _ in
                setConfig("eco", eco ? nil : "1")
            },
        ])
        let jit = SettingsCategory(title: "JIT", symbol: "bolt.fill", items: [
            Setting(title: "JIT", value: jitState.enabled ? "Enabled" : "Not enabled",
                    note: "Games need JIT. Press A to enable it with your StikDebug or built-in pairing (LocalDevVPN on).") { _ in
                if !jitState.enabled { enableJIT() }
            },
        ])
        // Every titled option from Settings › All settings, by its category.
        let values = MadeiraConfig.all()
        let catalog = ConfigCatalog.categories.compactMap { category -> SettingsCategory? in
            let items = ConfigCatalog.generated.filter { $0.category == category && !$0.title.isEmpty && $0.kind != .text }
                .map { option -> Setting in
                    let current = values[option.key] ?? option.defaultValue
                    switch option.kind {
                    case .bool:
                        let on = !["0", "", "false", "off", "no"].contains(current.lowercased())
                        return Setting(title: option.displayTitle, value: on ? "On" : "Off", note: option.note) { _ in
                            setConfig(option.key, on ? "0" : "1")
                        }
                    case .choice:
                        let label = option.choices.first { $0.value == (values[option.key] ?? "") }?.label ?? current
                        return Setting(title: option.displayTitle, value: label.isEmpty ? "Default" : label, note: option.note) { d in
                            guard !option.choices.isEmpty else { return }
                            let next = cycle(option.choices.map(\.value), values[option.key] ?? "", d)
                            setConfig(option.key, next.isEmpty ? nil : next)
                        }
                    default:
                        let n = Int(current) ?? 0
                        let step = abs(n) >= 1024 ? 256 : abs(n) >= 64 ? 16 : 1
                        return Setting(title: option.displayTitle, value: values[option.key] == nil ? "Default (\(current))" : current,
                                       note: option.note) { d in
                            setConfig(option.key, String(max(0, n + (d < 0 ? -step : step))))
                        }
                    }
                }
            return items.isEmpty ? nil : SettingsCategory(title: category, symbol: "slider.horizontal.3", items: items)
        }
        let more = SettingsCategory(title: "More", symbol: "ellipsis.circle.fill", items: [
            Setting(title: "Steam sign-in and everything else", value: nil,
                    note: "Opens the touch library's Settings, for things that need typing.") { _ in openLibrary() },
        ])
        let themeCategory = SettingsCategory(title: "Theme", symbol: "paintpalette.fill", items: [
            Setting(title: "Accent colour", value: theme.accent.label,
                    note: "The colour of focus and selection.") { d in theme.cycleAccent(d) },
            Setting(title: "Background", value: theme.background.label,
                    note: "Behind the home: the focused game's art, a moving aurora, a glow in your accent colour, or plain dark.") { d in theme.cycleBackground(d) },
            Setting(title: "Startup animation", value: theme.startup ? "On" : "Off",
                    note: "Plays when EmuPC opens with a controller.") { _ in theme.startup.toggle() },
            Setting(title: "UI sound effects", value: theme.sounds ? "On" : "Off",
                    note: "Subtle ticks and chimes when moving through EmuPC.") { _ in theme.sounds.toggle() },
        ])
        // EmuPC: the global controller layout (GameTuning.swift ButtonLayout).
        let layout = ButtonLayout.global
        let controls = SettingsCategory(title: "Controls", symbol: "gamecontroller.fill", items: [
            Setting(title: "Edit button layout", value: layout.isEmpty ? "Default" : "\(layout.count) changed",
                    note: "The controller with every button around it: pick one and choose what it does in games. A game can have its own layout from its page.") { _ in
                LayoutEditor.shared.show()
            },
            Setting(title: "Reset to default", value: nil,
                    note: "Every button does what it says again.") { _ in ButtonLayout.global = [:]; settingsRevision += 1 },
        ])
        return [general, controls, themeCategory, memory, jit] + catalog + [more]
    }

    private var settingsSection: some View {
        let categories = settingsCategories()
        let category = categories[min(settingsCategory, categories.count - 1)]
        let items = category.items
        let focus = min(settingsFocus, max(items.count - 1, 0))
        return HStack(alignment: .top, spacing: 18) {
            // Floating visionOS Liquid Glass category rail.
            ScrollViewReader { reader in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(categories.indices, id: \.self) { i in
                            let on = i == settingsCategory
                            let catFocused = on && !inOptions
                            Label(categories[i].title, systemImage: categories[i].symbol)
                                .font(.subheadline.weight(on ? .bold : .semibold))
                                .foregroundStyle(catFocused ? theme.accent.onAccent : .white.opacity(on ? 1 : 0.72))
                                .padding(.horizontal, 14).padding(.vertical, 10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    catFocused ? theme.accent.color : (on ? Color.white.opacity(0.14) : Color.clear),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                )
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(.white.opacity(catFocused ? 0.7 : (on ? 0.22 : 0)), lineWidth: 1))
                                .id(i)
                                .onTapGesture { settingsCategory = i; settingsFocus = 0; inOptions = true }
                        }
                    }
                    .padding(10)
                }
                .onChange(of: settingsCategory) { _, i in withAnimation { reader.scrollTo(i, anchor: .center) } }
            }
            .frame(width: 245)
            .homePanelGlass(cornerRadius: 22)
            // The category's settings inside a floating glass pane, plus description card.
            VStack(alignment: .leading, spacing: 10) {
                ScrollViewReader { reader in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(items.indices, id: \.self) { i in
                                optionRow(items[i].title, value: items[i].value, focused: inOptions && i == focus)
                                    .id(i)
                                    .onTapGesture { inOptions = true; settingsFocus = i; items[i].change(1) }
                            }
                        }
                        .padding(12)
                    }
                    .onChange(of: settingsFocus) { _, i in withAnimation { reader.scrollTo(i, anchor: .center) } }
                }
                .homePanelGlass(cornerRadius: 22)
                if inOptions, items.indices.contains(focus), !items[focus].note.isEmpty {
                    Text(items[focus].note).font(.subheadline).foregroundStyle(.white.opacity(0.8))
                        .fixedSize(horizontal: false, vertical: true).lineLimit(4)
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .homePanelGlass(cornerRadius: 16)
                }
                // The Wi-Fi controllers' join code next to its setting.
                if category.title == "General", inOptions, focus == 1, pads.running,
                   let url = pads.joinURL, let qr = RemotePadServer.qrImage(url.absoluteString) {
                    HStack(spacing: 14) {
                        Image(uiImage: qr).interpolation(.none).resizable().frame(width: 110, height: 110)
                            .padding(6).background(.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Scan with a phone's Camera to join").font(.headline)
                            ForEach(pads.players) { Text("Player \($0.slot + 1): \($0.name)").foregroundStyle(.secondary) }
                        }
                    }
                    .padding(12)
                    .homePanelGlass(cornerRadius: 18)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .foregroundStyle(.white)
        .padding(.top, 14)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    // MARK: Shared

    private func message(_ title: String, detail: String, symbol: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 52))
            Text(title).font(.title2.weight(.bold))
            Text(detail).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .foregroundStyle(.white).frame(maxWidth: .infinity)
    }

    private func openViewer(_ key: String, hero: URL?, at index: Int) {
        let urls = [hero].compactMap { $0 } + (StoreDetailsModel.shared.info[key]?.fullScreenshots ?? [])
        guard !urls.isEmpty else { return }
        viewerIndex = min(max(index, 0), urls.count - 1)
        viewerURLs = urls
    }

    private struct GuideItem { let title: String; let symbol: String; var music = false; var tab = 0; var value: String? = nil; let action: () -> Void }
    private static let guideTabs = [("person.crop.circle.fill", "Profile"), ("person.2.fill", "Friends"), ("music.note", "Music"), ("gearshape.fill", "System")]
    private var visibleGuideItems: [GuideItem] { guideItems.filter { $0.tab == guideTab } }
    private var guideItems: [GuideItem] {
        [GuideItem(title: "My profile", symbol: "person.text.rectangle.fill") { profilePage = true },
         GuideItem(title: "Home", symbol: "house.fill") { section = .games; page = nil; downloadPage = nil },
         GuideItem(title: "Store", symbol: "bag.fill") { section = .download; page = nil; downloadPage = nil },
         // EmuPC: Mods, for the game that's focused on Home (or every game).
         GuideItem(title: "Mods", symbol: "puzzlepiece.extension.fill") {
             page = nil; downloadPage = nil
             modsSelect = section == .games ? current?.id : nil
             openMods(nil)
         },
         GuideItem(title: "Touch library", symbol: "hand.tap.fill") { openLibrary() },
         GuideItem(title: "Steam Friends and invites", symbol: "person.2.fill", tab: 1) { steamFriendsPage = true },
         GuideItem(title: "Wi-Fi controllers", symbol: "iphone.radiowaves.left.and.right", tab: 1, value: pads.running ? "On" : "Off") { pads.setEnabled(!pads.running) },
         GuideItem(title: "Music", symbol: "music.note", music: true, tab: 2) { MusicNow.shared.toggle() },
         GuideItem(title: "Settings", symbol: "gearshape.fill", tab: 3) { section = .settings; page = nil; downloadPage = nil },
         GuideItem(title: "Restart EmuPC", symbol: "arrow.clockwise", tab: 3) { AppRelaunch.closeAndOffer("guide") },
         GuideItem(title: "Close EmuPC", symbol: "power", tab: 3) { AppRelaunch.close() }]
    }

    private static let guideSpring = Animation.spring(response: 0.32, dampingFraction: 0.86)

    /// EmuPC 2.0: floating visionOS Liquid Glass guide panel, blooming cleanly
    /// out of the top-left Profile corner with a readable dark glass backing.
    private var guidePanel: some View {
        let items = visibleGuideItems
        let totalMinutes = store.playtime.values.reduce(0) { $0 + $1.minutes }
        return ZStack(alignment: .leading) {
            Color.black.opacity(0.3).ignoresSafeArea()
                .onTapGesture { UISound.shared.play(.back); withAnimation(Self.guideSpring) { guide = false } }
                .transition(.opacity)
            VStack(alignment: .leading, spacing: 14) {
                // Tabs: a glass lens slides between them (LB / RB).
                HStack(spacing: 0) {
                    ForEach(Self.guideTabs.indices, id: \.self) { t in
                        Image(systemName: Self.guideTabs[t].0)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(t == guideTab ? .white : .white.opacity(0.55))
                            .frame(maxWidth: .infinity).frame(height: 34)
                            .background {
                                if t == guideTab {
                                    Capsule().fill(.white.opacity(0.22))
                                        .overlay(Capsule().stroke(.white.opacity(0.5), lineWidth: 0.7))
                                        .matchedGeometryEffect(id: "guideTabLens", in: cardSpace)
                                }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { withAnimation(.spring(response: 0.35, dampingFraction: 0.78)) { guideTab = t; guideFocus = 0 } }
                            .accessibilityLabel(Self.guideTabs[t].1)
                    }
                }
                .padding(4)
                .background(.white.opacity(0.08), in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.14), lineWidth: 0.6))
                // Profile: picture with the online ring, name, hours played.
                HStack(spacing: 12) {
                    ProfileAvatar(size: 50)
                        .overlay(Circle().stroke(Color.green, lineWidth: 2.5).padding(-3))
                        .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 1).padding(-6))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(ProfileSettings.shared.displayName).font(.title3.weight(.bold)).lineLimit(1)
                        HStack(spacing: 8) {
                            if totalMinutes > 0 { Text("\(totalMinutes / 60) h played") }
                            Text("Online").foregroundStyle(.green)
                        }
                        .font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.7))
                    }
                    Spacer(minLength: 0)
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(now.formatted(date: .omitted, time: .shortened)).font(.subheadline.weight(.semibold)).monospacedDigit()
                        BatteryIndicator(compact: true).font(.caption2.weight(.semibold)).foregroundStyle(.white.opacity(0.7))
                    }
                }
                .padding(.horizontal, 4)
                Text(Self.guideTabs[guideTab].1.uppercased()).font(.caption2.weight(.heavy)).kerning(1).foregroundStyle(.white.opacity(0.5))
                    .padding(.horizontal, 6).padding(.top, 2)
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: 2) {
                            ForEach(items.indices, id: \.self) { i in
                                let item = items[i]
                                let on = i == guideFocus
                                Group {
                                    if item.music { MusicGuideRow(focused: on) }
                                    else {
                                        HStack(spacing: 12) {
                                            Image(systemName: item.symbol).font(.system(size: 15, weight: .semibold)).frame(width: 22)
                                            Text(item.title).font(.subheadline.weight(on ? .bold : .medium)).lineLimit(1)
                                            Spacer(minLength: 4)
                                            if let value = item.value { Text(value).font(.subheadline).foregroundStyle(.white.opacity(0.65)) }
                                        }
                                    }
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14).frame(minHeight: 42)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background {
                                    if on {
                                        Capsule().fill(theme.accent.color.opacity(0.45))
                                            .overlay(Capsule().stroke(.white.opacity(0.55), lineWidth: 0.8))
                                            .matchedGeometryEffect(id: "homeGuideFocusLens", in: cardSpace)
                                    }
                                }
                                .contentShape(Rectangle())
                                .onTapGesture { guideFocus = i; UISound.shared.play(.select); if !item.music { guide = false }; item.action() }
                                .id(i)
                            }
                        }
                        .animation(.spring(response: 0.3, dampingFraction: 0.78), value: guideFocus)
                    }
                    .onChange(of: guideFocus) { _, i in
                        UISound.shared.play(.move)
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) { proxy.scrollTo(i, anchor: .center) }
                    }
                }
                .id(guideTab)
                .transition(.opacity)
                HStack(spacing: 16) {
                    ButtonHint(glyph: "a.circle.fill", label: "Select")
                    ButtonHint(glyph: "b.circle.fill", label: "Close")
                    Text("LB  RB").font(.caption2.weight(.heavy)).foregroundStyle(.white.opacity(0.6))
                }
                .opacity(0.85)
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.8), value: guideTab)
            .foregroundStyle(.white)
            .padding(16)
            .frame(width: 340)
            .frame(maxHeight: .infinity, alignment: .top)
            .modifier(GlassPanel(cornerRadius: 34))
            .padding(.leading, max(side - 4, 12))
            .padding(.vertical, 12)
        }
        .transition(.scale(scale: 0.2, anchor: .topLeading).combined(with: .opacity))
    }

    private func handle(_ command: String) {
        // The launch screen: B before the game takes over goes back.
        if launchingGame != nil {
            if command == "back" { UISound.shared.play(.back); withAnimation(.spring(response: 0.5, dampingFraction: 0.86)) { launchingGame = nil } }
            return
        }
        // The photo picker is up: the pad would act on the page behind it.
        if PhotoPick.showing { return }
        // The friends overlay reads the pad itself.
        if SteamOverlayPad.open { return }
        // Test a controller shows every press itself (hold B to close it).
        if controllerTest { return }
        // The layout editor has the pad while it is open (B closes it).
        if layoutEditor.open { layoutEditor.command(command); return }
        // Mods reads the pad itself while it is open (ControllerMods.swift).
        if modsOpen { return }
        if command == "guide" {
            pendingLibrary = nil
            UISound.shared.play(guide ? .back : .select)
            withAnimation(Self.guideSpring) { guide.toggle() }
            guideFocus = 0; guideTab = 0
            return
        }
        if profilePage {
            // Typing the name: the keyboard has the input.
            if ProfilePageModel.shared.editingName { if command == "back" { ProfilePageModel.shared.editingName = false }; return }
            ProfilePageModel.shared.command(command, profile: profile) { profilePage = false }
            return
        }
        if guide {
            let items = visibleGuideItems
            switch command {
            case "up": guideFocus = max(guideFocus - 1, 0)
            case "down": guideFocus = min(guideFocus + 1, items.count - 1)
            case "tab", "tabBack":
                UISound.shared.play(.move)
                withAnimation(.spring(response: 0.35, dampingFraction: 0.78)) {
                    guideTab = (guideTab + (command == "tab" ? 1 : Self.guideTabs.count - 1)) % Self.guideTabs.count
                    guideFocus = 0
                }
            case "left", "right": if items[guideFocus].music { MusicNow.shared.skip(command == "left" ? -1 : 1) }
            // Music plays or pauses and the guide stays open.
            case "accept" where items[guideFocus].music: UISound.shared.play(.select); items[guideFocus].action()
            case "accept": UISound.shared.play(.select); withAnimation(Self.guideSpring) { guide = false }; items[guideFocus].action()
            case "back", "menu": UISound.shared.play(.back); withAnimation(Self.guideSpring) { guide = false }
            default: break
            }
            return
        }
        if !viewerURLs.isEmpty {
            switch command {
            case "left": viewerIndex = max(viewerIndex - 1, 0)
            case "right": viewerIndex = min(viewerIndex + 1, viewerURLs.count - 1)
            case "back", "accept", "add": viewerURLs = []
            default: break
            }
            return
        }
        if let entry = confirmDelete {
            switch command {
            case "accept":
                GameDeletion.shared.delete(entry)
                confirmDelete = nil; page = nil; focused = nil
            case "back", "add": confirmDelete = nil
            default: break
            }
            return
        }
        if let item = downloadPage {
            let rows = downloadRows(item)
            let key: String = { switch item { case .steam(let id): return "steam:\(id)"; case .gog(let id): return "gog:\(id)"; case .epic(let a): return "epic:\(a)" } }()
            let shots = StoreDetailsModel.shared.info[key]?.screenshots.count ?? 0
            // The screenshot row: left/right between pictures, A opens one, up returns.
            if let i = shotFocus {
                switch command {
                case "left": shotFocus = max(i - 1, 0)
                case "right": shotFocus = min(i + 1, max(shots - 1, 0))
                case "up": shotFocus = nil
                case "accept":
                    let hero: URL? = { switch item {
                        case .steam(let id): return SteamCatalog.hero(id)
                        case .gog(let id): return gog.owned.first { $0.id == id }?.image.flatMap(URL.init(string:))
                        case .epic(let a): return epic.owned.first { $0.appName == a }?.banner } }()
                    openViewer(key, hero: hero, at: i + (hero == nil ? 0 : 1))
                case "back": shotFocus = nil; downloadPage = nil
                default: break
                }
                return
            }
            if command == "down", downloadPageFocus == rows.count - 1, shots > 0 { shotFocus = 0; return }
            switch command {
            case "up": downloadPageFocus = max(downloadPageFocus - 1, 0)
            case "down": downloadPageFocus = min(downloadPageFocus + 1, rows.count - 1)
            case "left", "right": if downloadPageFocus > 0 { rows[downloadPageFocus].action(1) }
            case "accept": rows[downloadPageFocus].action(1)
            case "back", "add": downloadPage = nil
            default: break
            }
            return
        }
        if let entry = card {
            switch command {
            case "left", "right": withAnimation(.snappy(duration: 0.2)) { cardFocus = cardFocus == 0 ? 1 : 0 }
            case "accept": cardAction(entry)
            case "add": closeCard(); pageFocus = 0; page = entry
            case "back": closeCard()
            default: break
            }
            return
        }
        if let entry = panelMods, section == .games {
            let mods = ModLibrary.shared.mods(entry)
            let count = mods.count + 1   // the last row opens the full Mods page
            switch command {
            case "up": panelModsFocus = max(panelModsFocus - 1, 0); UISound.shared.play(.move)
            case "down": panelModsFocus = min(panelModsFocus + 1, count - 1); UISound.shared.play(.move)
            case "accept", "left", "right":
                if panelModsFocus < mods.count {
                    let mod = mods[panelModsFocus]
                    try? GameMods.setEnabled(!mod.enabled, mod, entry)
                    ModLibrary.shared.refresh()
                    UISound.shared.play(.select)
                } else if command == "accept" {
                    UISound.shared.play(.select); panelMods = nil; modsSelect = entry.id; openMods(nil)
                }
            case "back", "x":
                UISound.shared.play(.back)
                withAnimation(.spring(response: 0.45, dampingFraction: 0.88)) { panelMods = nil }
            default: break
            }
            return
        }
        if let entry = page {
            let rows = pageRows(entry)
            switch command {
            case "up": pageFocus = max(pageFocus - 1, 0)
            case "down": pageFocus = min(pageFocus + 1, rows.count - 1)
            case "left": if pageFocus > 0 { rows[pageFocus].action(-1) }
            case "right": if pageFocus > 0 { rows[pageFocus].action(1) }
            case "accept": rows[pageFocus].action(pageFocus == 0 ? 0 : 1)
            case "back", "add": page = nil
            default: break
            }
            return
        }
        switch command {
        case "tab" where section == .download && storeRowKinds.indices.contains(storeRow - 1) && storeRowKinds[storeRow - 1] == .library:
            switchLibraryTab(1)
        case "tabBack" where section == .download && storeRowKinds.indices.contains(storeRow - 1) && storeRowKinds[storeRow - 1] == .library:
            switchLibraryTab(-1)
        case "tab" where showTabs: section = Section(rawValue: (section.rawValue + 1) % 3) ?? .games
        case "tabBack" where showTabs: section = Section(rawValue: (section.rawValue + 2) % 3) ?? .games
        // Menu alone opens the touch library, a moment later, so pressing View
        // with it opens the guide instead.
        case "menu":
            let token = UUID(); pendingLibrary = token
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { if pendingLibrary == token { pendingLibrary = nil; openLibrary() } }
        default: break
        }
        switch section {
        case .games:
            switch command {
            case "left", "right":
                let ids = homeShelfIDs
                guard !ids.isEmpty else { return }
                let i = ids.firstIndex(of: focusedHomeID) ?? 0
                let next = ids[command == "left" ? max(i - 1, 0) : min(i + 1, ids.count - 1)]
                if next != focusedHomeID {
                    UISelectionFeedbackGenerator().selectionChanged()
                    UISound.shared.play(.move)
                }
                focused = next
            case "accept": openHomeSelection()
            case "add": if let game = current {
                UISound.shared.play(.select); pageFocus = 0; panelMods = nil
                withAnimation(.spring(response: 0.45, dampingFraction: 0.88)) { page = game; flowDetails = true }
            }
            case "x": if let game = current {
                UISound.shared.play(.select); panelModsFocus = 0
                withAnimation(.spring(response: 0.45, dampingFraction: 0.88)) { panelMods = game; flowDetails = true }
            }
            default: break
            }
        case .download:
            handleStore(command)
        case .settings where false:
            let list = filteredStore
            let cols = max(storeColumns, 1)
            let i = min(downloadFocus, max(list.count - 1, 0))
            if storeInSidebar {
                let filters = StoreFilter.allCases
                switch command {
                case "up": storeFilter = filters[max(storeFilter.rawValue - 1, 0)]; downloadFocus = 0; UISound.shared.play(.move)
                case "down": storeFilter = filters[min(storeFilter.rawValue + 1, filters.count - 1)]; downloadFocus = 0; UISound.shared.play(.move)
                case "right", "accept": if !list.isEmpty { storeInSidebar = false; UISound.shared.play(.select) }
                case "back": UISound.shared.play(.back); withAnimation(.easeInOut(duration: 0.2)) { section = .games }
                default: break
                }
            } else {
                switch command {
                case "left": if i == 0 || (cols > 1 && i % cols == 0) { storeInSidebar = true } else { downloadFocus = i - 1 }; UISound.shared.play(.move)
                case "right": downloadFocus = min(i + 1, max(list.count - 1, 0)); UISound.shared.play(.move)
                case "up": if i - cols >= 0 { downloadFocus = i - cols; UISound.shared.play(.move) }
                case "down": if i + cols < list.count { downloadFocus = i + cols; UISound.shared.play(.move) } else if i / cols < (list.count - 1) / cols { downloadFocus = list.count - 1; UISound.shared.play(.move) }
                // A opens the game's page (A there downloads); Y downloads from the grid.
                case "accept": if let item = focusedStore { UISound.shared.play(.select); downloadPageFocus = 0; downloadPage = item }
                case "add": if let item = focusedStore { UISound.shared.play(.select); runStoreAction(item) }
                case "back": UISound.shared.play(.back); withAnimation(.easeInOut(duration: 0.2)) { section = .games }
                default: break
                }
            }
        case .settings:
            let categories = settingsCategories()
            let items = categories[min(settingsCategory, categories.count - 1)].items
            if inOptions {
                let i = min(settingsFocus, max(items.count - 1, 0))
                switch command {
                case "up": settingsFocus = max(i - 1, 0); UISound.shared.play(.move)
                case "down": settingsFocus = min(i + 1, max(items.count - 1, 0)); UISound.shared.play(.move)
                case "left": if items.indices.contains(i) { items[i].change(-1); UISound.shared.play(.select) }
                case "right", "accept": if items.indices.contains(i) { items[i].change(1); UISound.shared.play(.select) }
                case "back": inOptions = false; UISound.shared.play(.back)
                default: break
                }
            } else {
                switch command {
                case "up": settingsCategory = max(settingsCategory - 1, 0); settingsFocus = 0; UISound.shared.play(.move)
                case "down": settingsCategory = min(settingsCategory + 1, categories.count - 1); settingsFocus = 0; UISound.shared.play(.move)
                case "right", "accept": inOptions = true; UISound.shared.play(.select)
                case "back": UISound.shared.play(.back); withAnimation(.easeInOut(duration: 0.2)) { section = .games }
                default: break
                }
            }
        }
    }
}

/// A full-screen page over the controller home: the cover on the left, the
/// details and their options on the right, kept inside the screen and scrolling
/// when they are taller than it.
struct DetailPanel<Art: View, Backdrop: View, Content: View>: View {
    var side: CGFloat
    var close: () -> Void
    var hints: [(String, String)] = []
    /// An id in the content to scroll to (the focused part, for the controller).
    var scrollTo: String? = nil
    @ViewBuilder var art: Art
    @ViewBuilder var backdrop: Backdrop
    @ViewBuilder var content: Content

    var body: some View {
        GeometryReader { geo in
            let portrait = geo.size.width < geo.size.height
            let margins = IslandMargins.current(tight: false)
            // EmuPC: a card over Home, not a page of its own (PS5's game hub, the Xbox
            // "Manage game" panel): Home stays in view behind it, blurred and dimmed,
            // and B or a tap outside goes back. Portrait: a sheet from the bottom.
            let cardH = portrait ? min(geo.size.height * 0.78, 760) : min(geo.size.height - 24, 640)
            let cardW = portrait ? geo.size.width - 20
                : min(geo.size.width - margins.leading - margins.trailing - 16, max(cardH * 2.05, 620))
            let shape = RoundedRectangle(cornerRadius: portrait ? 36 : 34, style: .continuous)
            ZStack(alignment: portrait ? .bottom : .center) {
                Rectangle().fill(.ultraThinMaterial)
                    .overlay(Color.black.opacity(0.42))
                    .ignoresSafeArea()
                    .onTapGesture { close() }
                VStack(spacing: 0) {
                    if portrait {
                        Capsule().fill(.white.opacity(0.35)).frame(width: 40, height: 5).padding(.top, 8)
                        VStack(alignment: .leading, spacing: 16) {
                            HStack(alignment: .bottom, spacing: 14) {
                                art
                                    .frame(width: cardH * 0.17, height: cardH * 0.255)
                                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    .shadow(color: .black.opacity(0.6), radius: 14, y: 6)
                                Spacer(minLength: 0)
                            }
                            scroller(padding: 0)
                        }
                        .padding(.horizontal, 20).padding(.top, 12)
                    } else {
                        let artH = cardH - 96
                        HStack(alignment: .center, spacing: 22) {
                            art
                                .frame(width: artH * 2 / 3, height: artH)
                                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(.white.opacity(0.22), lineWidth: 1))
                                .shadow(color: .black.opacity(0.5), radius: 18, y: 8)
                            scroller(padding: 14)
                                .frame(maxHeight: artH)
                                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 0.7))
                        }
                        .padding(.horizontal, 22).padding(.top, 22)
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: 22) {
                        ForEach(hints.indices, id: \.self) { ButtonHint(glyph: hints[$0].0, label: hints[$0].1) }
                    }
                    .opacity(0.85)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, portrait ? max(geo.safeAreaInsets.bottom - 8, 0) : 0)
                }
                .frame(width: cardW, height: cardH)
                .background {
                    ZStack {
                        Color.black
                        backdrop.frame(width: cardW, height: cardH).clipped().blur(radius: 30).opacity(0.6)
                        LinearGradient(colors: [.black.opacity(0.75), .black.opacity(0.45)], startPoint: .leading, endPoint: .trailing)
                    }
                    .clipShape(shape)
                }
                .overlay(shape.stroke(LinearGradient(colors: [.white.opacity(0.28), .white.opacity(0.06)], startPoint: .top, endPoint: .bottom), lineWidth: 1))
                .shadow(color: .black.opacity(0.55), radius: 40, y: 18)
                .padding(.bottom, portrait ? 10 : 0)
                .frame(width: geo.size.width, height: geo.size.height, alignment: portrait ? .bottom : .center)
            }
            .foregroundStyle(.white)
        }
        .ignoresSafeArea(.container, edges: .horizontal)
    }

    /// The options, scrolled to the controller's focus.
    private func scroller(padding: CGFloat) -> some View {
        ScrollViewReader { reader in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 9) {
                    Color.clear.frame(height: 0).id("top")
                    content
                }
                .padding(padding)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: scrollTo) { _, id in
                withAnimation(.easeOut(duration: 0.18)) {
                    reader.scrollTo(id ?? "top", anchor: id == nil ? .top : .center)
                }
            }
        }
    }
}

/// One controller button and what it does, as consoles show them.
/// EmuPC: the device's battery, and the controller's when it reports one,
/// console style (top bar and guides). Red at 20% and below; a bolt while charging.
struct BatteryIndicator: View {
    var compact = false
    @State private var level: Float = -1
    @State private var state: UIDevice.BatteryState = .unknown
    @State private var pad: Float?

    var body: some View {
        HStack(spacing: compact ? 8 : 14) {
            if let pad {
                HStack(spacing: 4) {
                    Image(systemName: "gamecontroller.fill")
                    if !compact { Text("\(Int(pad * 100))%").monospacedDigit() }
                }
                .foregroundStyle(pad <= 0.2 ? Color.red : .secondary)
            } else if !compact {
                Image(systemName: "gamecontroller.fill").foregroundStyle(.secondary)
            }
            if level >= 0 {
                HStack(spacing: 4) {
                    Image(systemName: symbol)
                    Text("\(Int((level * 100).rounded()))%").monospacedDigit()
                }
                .foregroundStyle(level <= 0.2 && state != .charging ? Color.red : .primary)
            }
        }
        .font((compact ? Font.subheadline : .headline))
        .lineLimit(1).fixedSize()
        .onAppear { UIDevice.current.isBatteryMonitoringEnabled = true; read() }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryLevelDidChangeNotification)) { _ in read() }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryStateDidChangeNotification)) { _ in read() }
        // Controllers report no change notification: look again every half minute.
        .onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect()) { _ in read() }
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidConnect)) { _ in read() }
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidDisconnect)) { _ in read() }
    }

    private var symbol: String {
        if state == .charging || state == .full { return "battery.100percent.bolt" }
        switch level {
        case ..<0.13: return "battery.0percent"
        case ..<0.38: return "battery.25percent"
        case ..<0.63: return "battery.50percent"
        case ..<0.88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    private func read() {
        level = UIDevice.current.batteryLevel
        state = UIDevice.current.batteryState
        let controller = GCController.current ?? GCController.controllers().first
        pad = controller?.battery.map { $0.batteryLevel }.flatMap { $0 > 0 ? $0 : nil }
            ?? SteamControllerManager.shared.primaryBatteryLevel
    }
}

struct ButtonHint: View {
    let glyph: String
    let label: String
    /// Xbox face-button colours, as the hint bar of a console shows them.
    static func tint(_ glyph: String) -> Color {
        switch glyph.prefix(2) {
        case "a.": return Color(red: 0.36, green: 0.73, blue: 0.27)
        case "b.": return Color(red: 0.86, green: 0.27, blue: 0.24)
        case "x.": return Color(red: 0.2, green: 0.5, blue: 0.95)
        case "y.": return Color(red: 0.95, green: 0.75, blue: 0.15)
        default: return .white.opacity(0.35)
        }
    }
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: glyph).font(.title3)
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, Self.tint(glyph))
            Text(label).font(.subheadline.weight(.semibold)).lineLimit(1).fixedSize()
        }
        .foregroundStyle(.white)
        .accessibilityElement(children: .combine)
    }
}

/// Settings › Interface.
struct InterfaceSettingsSection: View {
    @AppStorage(InterfaceMode.key) private var mode = InterfaceMode.automatic.rawValue

    var body: some View {
        Section {
            Picker("Interface", selection: $mode) {
                ForEach(InterfaceMode.allCases) { Text($0.label).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
        } header: { Text("Interface") } footer: {
            Text("Touch: the library with cards, tabs and search. Controller: a full-screen home made for playing with a controller — move with the D-pad, A to play, Y for details, ☰ for the library and Settings. Automatic shows the controller home whenever a controller is connected.")
        }
    }
}

/// EmuPC: horizontal margins that keep clear of the Dynamic Island on its
/// side only. Read from the window: a view that ignores the safe area reports
/// no insets of its own. iOS reports the same inset on both sides in landscape;
/// the island is at the top of the phone, on the left with the interface in
/// landscapeRight (home edge on the right) and on the right in landscapeLeft.
enum IslandMargins {
    /// tight: the island side trimmed to what the island needs (a game's details page,
    /// where the full inset left a wide band beside the cover). The home keeps the full
    /// inset: its focused tile grows and glows, and is clipped without the room.
    static func current(tight: Bool = false) -> (leading: CGFloat, trailing: CGFloat) {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive } ?? UIApplication.shared.connectedScenes.first as? UIWindowScene
        let insets = scene?.windows.first { $0.isKeyWindow }?.safeAreaInsets ?? scene?.windows.first?.safeAreaInsets ?? .zero
        switch scene?.interfaceOrientation {
        case .landscapeRight?: return (tight ? max(insets.left - 18, 30) : max(insets.left, 16) + 4, 30)
        case .landscapeLeft?: return (30, tight ? max(insets.right - 18, 30) : max(insets.right, 16) + 4)
        default: return (max(insets.left, 16), max(insets.right, 16))
        }
    }
}

// MARK: - Console chrome

/// EmuPC 2.0: visionOS Liquid Glass surfaces — real `.glassEffect` on iOS 26+
/// with a specular top-leading rim and soft ambient shadow, falling back cleanly
/// to `.ultraThinMaterial` on earlier iOS versions.
struct HomeGlass<S: Shape>: ViewModifier {
    let shape: S
    var tint: Color? = nil
    func body(content: Content) -> some View {
        let rim = LinearGradient(
            colors: [.white.opacity(0.32), .white.opacity(0.08), .white.opacity(0.03)],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
        if #available(iOS 26, *) {
            content
                .background(tint?.opacity(0.16) ?? Color.clear, in: shape)
                .glassEffect(.regular, in: shape)
                .overlay(shape.stroke(rim, lineWidth: 1))
        } else {
            content
                .background(tint?.opacity(0.16) ?? Color.clear, in: shape)
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.stroke(rim, lineWidth: 1))
        }
    }
}

extension View {
    func homeGlass(tint: Color? = nil) -> some View { modifier(HomeGlass(shape: Capsule(), tint: tint)) }
    /// Floating visionOS glass panel (guide sidebars, settings rails, game cards).
    func homePanelGlass(cornerRadius: CGFloat = 28, tint: Color? = nil) -> some View {
        modifier(HomeGlass(shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous), tint: tint))
    }
    /// The game card's larger rounded glass.
    func homeCardGlass() -> some View { homePanelGlass(cornerRadius: 30) }
}

/// A bumper's key label in the tab pill.
private struct BumperKey: View {
    let text: String
    var body: some View {
        Text(text).font(.caption2.weight(.heavy)).foregroundStyle(.white.opacity(0.8))
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(.white.opacity(0.28), lineWidth: 1))
    }
}

/// EmuPC: iOS 26 Liquid Glass for the controller panels (the guide, the cover flow's
/// details): the system glass, dark-tinted so white text reads over any game art.
struct GlassPanel: ViewModifier {
    var cornerRadius: CGFloat = 30
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(iOS 26.0, *) {
            content
                .background(Color.black.opacity(0.28), in: shape)
                .glassEffect(.regular, in: shape)
        } else {
            content.homePanelGlass(cornerRadius: cornerRadius)
        }
    }
}

// MARK: - Game music and trailers

/// EmuPC: the focused game's trailer (and so its music) behind the controller Home and
/// Get games. Steam's store lists each game's trailers (appdetails, movies) as HLS streams
/// from its servers, the same ones the Steam app plays. It starts after the focus has
/// rested a moment, fades in quietly, and fades out on the next move. Silent mode mutes it
/// (ambient audio), and Settings › General turns it off.
@MainActor
final class GameTheme: ObservableObject {
    static let shared = GameTheme()
    static let key = "emupcGameTheme"
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    @Published private(set) var player: AVPlayer?
    @Published private(set) var appID: Int?
    @Published private(set) var showing = false
    /// Games whose music is off: their trailer still plays, silent.
    @Published private(set) var muted: Set<Int> = Set(UserDefaults.standard.array(forKey: "emupcGameThemeMuted") as? [Int] ?? [])
    static let volume: Float = 0.85
    /// Controller Home is up: the touch library underneath does not start or stop the music.
    var controllerOwns = false
    /// The touch banner scrolled partly away: the music gets quieter with it (as in Plex).
    private var duck: Float = 1
    func setDuck(_ value: Float) {
        let v = max(0, min(1, value))
        guard abs(v - duck) > 0.01 else { return }
        duck = v
        if let player, let id = appID, fade == nil || fade?.isValid == false { player.volume = targetVolume(id) }
    }

    init() {
        // Nothing plays behind the app's back: going to the background stops the trailer.
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { GameTheme.shared.stop() }
        }
    }

    /// Store trailers mostly open on an ESRB/PEGI card: a trailer longer than 40 s starts 5 s in.
    nonisolated static func skip(_ item: AVPlayerItem) -> CMTime {
        let d = item.duration.seconds
        return d.isFinite && d > 40 ? CMTime(seconds: 5, preferredTimescale: 600) : .zero
    }

    func isMuted(_ id: Int?) -> Bool { id.map { muted.contains($0) } ?? false }

    /// Turns one game's music on or off; the playing trailer follows at once.
    func toggleMute(_ id: Int) {
        if muted.contains(id) { muted.remove(id) } else { muted.insert(id) }
        UserDefaults.standard.set(Array(muted), forKey: "emupcGameThemeMuted")
        if let player, appID == id { ramp(player, to: targetVolume(id), over: 0.5) }
    }

    /// Silent when the game is muted or another app is playing audio (its music keeps going).
    private func targetVolume(_ id: Int) -> Float {
        if muted.contains(id) || AVAudioSession.sharedInstance().secondaryAudioShouldBeSilencedHint { return 0 }
        return Self.volume * (controllerOwns ? 1 : duck)
    }

    private var trailers: [Int: URL] = [:]
    private var missing = Set<Int>()
    private var token = UUID()
    private var loop: NSObjectProtocol?
    private var ready: NSKeyValueObservation?
    private var fade: Timer?

    /// What is asked for: a Steam app ("s2320") or, for a GOG/Epic/other game, its name.
    @Published private(set) var requested: String?
    static func key(appID: Int?, title: String?) -> String? { appID.map { "s\($0)" } ?? title }
    private var byTitle: [String: Int] = [:]

    /// Plays the game's Steam trailer and music after a short rest. A game from
    /// another store borrows its Steam store trailer, found by its name.
    func focus(appID id: Int?, title: String? = nil, from: String = "") {
        if from.hasPrefix("hero"), controllerOwns { return }
        if !from.hasPrefix("hero") { duck = 1 }
        let wanted = Self.key(appID: id, title: title)
        LogStore.shared.log("[game-theme] focus \(wanted ?? "-") from=\(from) enabled=\(Self.enabled)")
        guard wanted != requested || player == nil else { return }
        token = UUID()
        let t = token
        fadeOut()
        requested = wanted
        guard Self.enabled, id != nil || title != nil else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1100))
            guard t == self.token else { return }
            var appID = id
            if appID == nil, let title { appID = await self.steamID(title) }
            guard t == self.token, let appID, !self.missing.contains(appID),
                  let url = await self.trailer(appID), t == self.token else { return }
            self.start(url, appID: appID)
        }
    }

    /// Steam's store search for a game's name; "(Original)", "GOTY" and the like are dropped.
    private func steamID(_ title: String) async -> Int? {
        if let known = byTitle[title] { return known }
        var name = title.replacingOccurrences(of: "\\s*[\\(\\[].*?[\\)\\]]", with: "", options: .regularExpression)
        for junk in ["™", "®", " GOTY", " Game of the Year Edition", " - Enhanced Edition"] { name = name.replacingOccurrences(of: junk, with: "") }
        var c = URLComponents(string: "https://store.steampowered.com/api/storesearch/")!
        c.queryItems = [.init(name: "term", value: name.trimmingCharacters(in: .whitespaces)), .init(name: "cc", value: "us"), .init(name: "l", value: "en")]
        guard let url = c.url, let (data, _) = try? await URLSession.shared.data(from: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["items"] as? [[String: Any]], let first = items.first,
              let id = first["id"] as? Int else {
            LogStore.shared.log("[game-theme] no steam match for name"); return nil
        }
        byTitle[title] = id
        return id
    }

    func stop(from: String = "") {
        if from.hasPrefix("hero"), controllerOwns { return }
        if player != nil { LogStore.shared.log("[game-theme] stop from=\(from)") }
        requested = nil
        token = UUID()
        fadeOut()
    }

    private func trailer(_ id: Int) async -> URL? {
        if let known = trailers[id] { return known }
        guard let url = URL(string: "https://store.steampowered.com/api/appdetails?appids=\(id)&filters=movies"),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let app = root["\(id)"] as? [String: Any], let info = app["data"] as? [String: Any],
              let movies = info["movies"] as? [[String: Any]] else { missing.insert(id); LogStore.shared.log("[game-theme] no trailer app=\(id)"); return nil }
        let picked = movies.first { $0["highlight"] as? Bool == true } ?? movies.first
        let stream = (picked?["hls_h264"] as? String).flatMap(URL.init(string:))
            ?? ((picked?["mp4"] as? [String: Any])?["max"] as? String).flatMap(URL.init(string:))
        guard let stream else { missing.insert(id); return nil }
        trailers[id] = stream
        return stream
    }

    private func start(_ url: URL, appID id: Int) {
        // Playback so the music is heard with the ring switch on silent, as in console
        // dashboards; mixing, so the player's own music is never stopped.
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 4
        let next = AVPlayer(playerItem: item)
        next.volume = 0
        next.preventsDisplaySleepDuringVideoPlayback = false
        loop = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak next] _ in
            next?.seek(to: GameTheme.skip(item)); next?.play()
        }
        ready = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .readyToPlay else { return }
            // Past the rating card most store trailers open with.
            let skip = GameTheme.skip(item)
            if skip.seconds > 0, item.currentTime().seconds < skip.seconds { item.seek(to: skip, completionHandler: nil) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.player === next else { return }
                    self.showing = true
                    self.ramp(next, to: self.targetVolume(id), over: 1.6)
                }
            }
        }
        player = next
        appID = id
        next.play()
        LogStore.shared.log("[game-theme] trailer app=\(id)")
    }

    private func fadeOut() {
        let old = player
        player = nil
        showing = false
        appID = nil
        ready = nil
        if let loop { NotificationCenter.default.removeObserver(loop); self.loop = nil }
        guard let old else { return }
        ramp(old, to: 0, over: 0.45) {
            old.pause()
            old.replaceCurrentItem(with: nil)
            if self.player == nil { MusicNow.applyMix() }
        }
    }

    private func ramp(_ p: AVPlayer, to target: Float, over seconds: Double, done: (() -> Void)? = nil) {
        if p === player { fade?.invalidate() }
        let start = p.volume
        let steps = max(Int(seconds * 30), 1)
        var n = 0
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { timer in
            n += 1
            p.volume = start + (target - start) * Float(min(Double(n) / Double(steps), 1))
            if n >= steps { timer.invalidate(); MainActor.assumeIsolated { done?() } }
        }
        RunLoop.main.add(timer, forMode: .common)
        if p === player { fade = timer }
    }
}

/// The trailer's picture, filling its space.
struct TrailerLayer: UIViewRepresentable {
    let player: AVPlayer
    var fit = false
    final class View: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
    func makeUIView(context: Context) -> View {
        let v = View()
        v.playerLayer.videoGravity = fit ? .resizeAspect : .resizeAspectFill
        v.playerLayer.player = player
        v.isUserInteractionEnabled = false
        return v
    }
    func updateUIView(_ v: View, context: Context) {
        if v.playerLayer.player !== player { v.playerLayer.player = player }
    }
}

// MARK: - EmuPC Store (P3)
//
// A banner that turns between the game most of your friends are playing and a pick
// for you, then shelves: Friends are playing, Downloading, In your library (LB/RB:
// Steam, GOG, Epic) and Free this week. Moving down folds the banner into a slim
// header and the page scrolls; friends' faces sit on the covers.

private extension ControllerHome {
    enum StoreRowKind: Equatable { case friends, downloading, library, free }

    /// One friend-played game: its Steam app, the friends in it now.
    struct FriendGame: Hashable {
        let appID: Int
        let name: String
        let friends: [SteamFriend]
        static func == (a: FriendGame, b: FriendGame) -> Bool { a.appID == b.appID && a.friends.map(\.id) == b.friends.map(\.id) }
        func hash(into h: inout Hasher) { h.combine(appID) }
    }

    var friendGames: [FriendGame] {
        let playing = friendsModel.friends.values.filter { $0.inGame && $0.appID != 0 }
        return Dictionary(grouping: playing, by: \.appID).map { id, list in
            FriendGame(appID: id, name: list.first { !$0.gameName.isEmpty }?.gameName ?? store.game(id)?.name ?? "Steam game",
                       friends: list.sorted { $0.name < $1.name })
        }
        .sorted { $0.friends.count != $1.friends.count ? $0.friends.count > $1.friends.count : $0.name < $1.name }
    }

    var storeAll: [StoreItem] { filteredStore }
    var storeDownloading: [StoreItem] { storeAll.filter(isDownloading) }
    var storeLibrary: [StoreItem] {
        storeAll.filter { item in
            guard !isDownloading(item) else { return false }
            switch (item, storeLibraryTab) {
            case (.steam, 0), (.gog, 1), (.epic, 2): return true
            default: return false
            }
        }
    }

    var storeRowKinds: [StoreRowKind] {
        var rows: [StoreRowKind] = []
        if !friendGames.isEmpty { rows.append(.friends) }
        if !storeDownloading.isEmpty { rows.append(.downloading) }
        rows.append(.library)
        if !freeGames.items.isEmpty { rows.append(.free) }
        return rows
    }

    func storeRowCount(_ kind: StoreRowKind) -> Int {
        switch kind {
        case .friends: return friendGames.count
        case .downloading: return storeDownloading.count
        case .library: return storeLibrary.count
        case .free: return freeGames.items.count
        }
    }

    /// Banner pages: the friends' game (when anyone is playing), then a pick for you.
    enum BannerPage: Hashable { case friends(FriendGame), pick(StoreItem) }
    var bannerPages: [BannerPage] {
        var pages: [BannerPage] = []
        if let top = friendGames.first { pages.append(.friends(top)) }
        let pick = storeAll.first { !isDownloading($0) && [.tested, .likely].contains(verdict($0)) } ?? storeAll.first { !isDownloading($0) }
        if let pick { pages.append(.pick(pick)) }
        return pages
    }
    var currentBanner: BannerPage? {
        let pages = bannerPages
        return pages.isEmpty ? nil : pages[storeBanner % pages.count]
    }

    func friendColor(_ id: UInt64) -> Color {
        let palette: [Color] = [Color(red: 0.11, green: 0.62, blue: 0.46), Color(red: 0.83, green: 0.33, blue: 0.49),
                                Color(red: 0.22, green: 0.54, blue: 0.87), Color(red: 0.94, green: 0.62, blue: 0.15),
                                Color(red: 0.5, green: 0.47, blue: 0.87), Color(red: 0.85, green: 0.35, blue: 0.19)]
        return palette[Int(id % UInt64(palette.count))]
    }

    func friendFace(_ f: SteamFriend, size: CGFloat, border: Color = .black) -> some View {
        Text(String(f.name.prefix(1)).uppercased())
            .font(.system(size: size * 0.45, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(friendColor(f.id), in: Circle())
            .overlay(Circle().stroke(border.opacity(0.9), lineWidth: 2))
    }

    // MARK: Layout

    @ViewBuilder func storeHome(height: CGFloat) -> some View {
        let kinds = storeRowKinds
        GeometryReader { geo in
            let slim = storeRow > 0
            let bannerH = slim ? 64 : min(geo.size.height * 0.6, 260)
            let coverH = min(max(geo.size.height * 0.36, 96), 150)
            ScrollViewReader { reader in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 14) {
                        storeBannerView(height: bannerH, slim: slim)
                            .id("store-top")
                        ForEach(Array(kinds.enumerated()), id: \.offset) { index, kind in
                            storeShelf(kind, row: index + 1, coverH: coverH).id("store-row-\(index + 1)")
                        }
                        Color.clear.frame(height: max(geo.size.height - bannerH - coverH - 60, 0))
                    }
                    .padding(.top, 8)
                }
                .scrollDisabled(true)
                .onChange(of: storeRow) { _, row in
                    withAnimation(.timingCurve(0.2, 0.8, 0.2, 1, duration: 0.5)) {
                        reader.scrollTo(row <= 1 ? "store-top" : "store-row-\(row)", anchor: .top)
                    }
                }
            }
        }
        .animation(.timingCurve(0.2, 0.8, 0.2, 1, duration: 0.5), value: storeRow > 0)
        .onAppear {
            storeFilter = .all
            freeGames.load()
            friendsModel.startMonitoring()
            storeRow = min(storeRow, kinds.count)
            syncStoreFocus()
        }
        .onReceive(Timer.publish(every: 8, on: .main, in: .common).autoconnect()) { _ in
            // The banner turns on its own while it is in view and no page is open.
            guard section == .download, storeRow == 0, downloadPage == nil, bannerPages.count > 1 else { return }
            withAnimation(.spring(response: 0.5, dampingFraction: 0.85)) { storeBanner += 1 }
            syncStoreFocus()
        }
    }

    func storeBannerView(height: CGFloat, slim: Bool) -> some View {
        let page = currentBanner
        let appID: Int? = {
            switch page {
            case .friends(let g)?: return g.appID
            case .pick(.steam(let id))?: return id
            default: return nil
            }
        }()
        let title: String = {
            switch page {
            case .friends(let g)?: return g.name
            case .pick(let item)?: return storeTileInfo(item).title
            case nil: return "Nothing to show yet"
            }
        }()
        let eyebrow: String = {
            switch page {
            case .friends?: return "POPULAR WITH YOUR FRIENDS"
            case .pick?: return "PICKED FOR YOU"
            case nil: return "STORE"
            }
        }()
        let focused = storeRow == 0
        return ZStack(alignment: .leading) {
            // The game's wide art, and its trailer over it once playing (GameTheme).
            Color.clear
                .overlay {
                    if let appID {
                        AsyncImage(url: SteamCatalog.hero(appID)) { $0.resizable().scaledToFill() } placeholder: { Color.white.opacity(0.05) }
                    } else if case .pick(let item)? = page, let url = storeTileInfo(item).image {
                        AsyncImage(url: url) { $0.resizable().scaledToFill() } placeholder: { Color.white.opacity(0.05) }
                    }
                }
                .overlay {
                    if let player = gameTheme.player, gameTheme.showing, appID != nil, gameTheme.appID == appID {
                        TrailerLayer(player: player).transition(.opacity)
                    }
                }
                .overlay(LinearGradient(colors: [.black.opacity(0.85), .black.opacity(0.35), .clear], startPoint: .leading, endPoint: .trailing))
                .overlay(LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .center, endPoint: .bottom))
                .clipped()
                .opacity(slim ? 0.55 : 1)
            HStack(alignment: slim ? .center : .center, spacing: slim ? 12 : 20) {
                storeBannerCover(page, appID: appID)
                    .frame(width: (slim ? 40 : height * 0.68) * 2 / 3 * 1.0, height: slim ? 40 / 2 * 3 * 0.8 : height * 0.68)
                    .clipShape(RoundedRectangle(cornerRadius: slim ? 6 : 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: slim ? 9 : 16, style: .continuous)
                        .stroke(theme.accent.color, lineWidth: 2.5).padding(-4).opacity(focused ? 1 : 0))
                    .shadow(color: .black.opacity(0.5), radius: 12, y: 6)
                    .rotation3DEffect(.degrees(0), axis: (x: 0, y: 1, z: 0))
                    .id("banner-cover-\(storeBanner)")
                    .transition(.asymmetric(insertion: .modifier(active: FlipIn(angle: -90), identity: FlipIn(angle: 0)),
                                            removal: .opacity))
                VStack(alignment: .leading, spacing: slim ? 2 : 6) {
                    Text(eyebrow).font(.caption.weight(.heavy)).tracking(0.8).foregroundStyle(.white.opacity(0.7))
                    Text(title).font(slim ? .headline.weight(.bold) : .title.weight(.heavy)).lineLimit(slim ? 1 : 2).minimumScaleFactor(0.7)
                    if !slim {
                        if case .friends(let g)? = page {
                            HStack(spacing: 10) {
                                HStack(spacing: -8) {
                                    ForEach(Array(g.friends.prefix(5).enumerated()), id: \.element.id) { i, f in
                                        friendFace(f, size: 30)
                                            .transition(.scale(scale: 0.1).combined(with: .opacity).animation(.spring(response: 0.35, dampingFraction: 0.55).delay(0.25 + Double(i) * 0.09)))
                                    }
                                }
                                Text(friendSentence(g.friends)).font(.subheadline.weight(.semibold)).foregroundStyle(.white.opacity(0.8)).lineLimit(1)
                            }
                        } else if case .pick(let item)? = page {
                            HStack(spacing: 8) {
                                Text(storeTileInfo(item).source).font(.caption2.weight(.heavy)).kerning(1)
                                    .padding(.horizontal, 8).padding(.vertical, 3)
                                    .background(theme.accent.color.opacity(0.45), in: Capsule())
                                if let v = verdict(item) { Label(v.title, systemImage: v.symbol).font(.caption.weight(.semibold)).foregroundStyle(v.color) }
                            }
                        }
                        HStack(spacing: 8) {
                            storePill("a.circle.fill", bannerActionTitle(page), filled: true)
                            if case .friends(let g)? = page, let f = g.friends.first(where: { $0.connect != nil }) {
                                storePill("x.circle.fill", "Join \(f.name)", filled: false)
                            }
                        }
                        .padding(.top, 6)
                    }
                }
                .foregroundStyle(.white)
                .id("banner-text-\(storeBanner)")
                .transition(.opacity.combined(with: .offset(y: 8)))
                Spacer(minLength: 0)
                if !slim, bannerPages.count > 1 {
                    HStack(spacing: 5) {
                        ForEach(0..<bannerPages.count, id: \.self) { i in
                            Capsule().fill(.white.opacity(i == storeBanner % bannerPages.count ? 1 : 0.4))
                                .frame(width: i == storeBanner % bannerPages.count ? 16 : 6, height: 6)
                        }
                    }
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 14)
                }
            }
            .padding(.horizontal, slim ? 14 : 22)
        }
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: slim ? 18 : 26, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: slim ? 18 : 26, style: .continuous).stroke(.white.opacity(0.12), lineWidth: 0.8))
        .padding(.horizontal, side)
        .animation(.spring(response: 0.5, dampingFraction: 0.85), value: storeBanner)
        .animation(.easeInOut(duration: 0.8), value: gameTheme.showing)
        .onTapGesture { if storeRow == 0 { bannerAccept() } else { storeRow = 0; syncStoreFocus() } }
    }

    @ViewBuilder func storeBannerCover(_ page: BannerPage?, appID: Int?) -> some View {
        ZStack {
            LinearGradient(colors: [Color(white: 0.2), Color(white: 0.09)], startPoint: .top, endPoint: .bottom)
            if let appID {
                AsyncImage(url: SteamCatalog.cover(appID)) { $0.resizable().scaledToFill() } placeholder: { Color.clear }
            } else if case .pick(let item)? = page {
                AsyncImage(url: storeTileInfo(item).image) { $0.resizable().scaledToFill() } placeholder: { Color.clear }
            }
        }
    }

    func friendSentence(_ friends: [SteamFriend]) -> String {
        let names = friends.map { $0.name.isEmpty ? "A friend" : $0.name }
        switch names.count {
        case 0: return ""
        case 1: return "\(names[0]) is playing now"
        case 2: return "\(names[0]) and \(names[1]) are playing now"
        default: return "\(names[0]), \(names[1]) and \(names.count - 2) more are playing now"
        }
    }

    func bannerActionTitle(_ page: BannerPage?) -> String {
        switch page {
        case .friends(let g)?:
            if games.contains(where: { $0.steamAppID == g.appID }) { return "Play" }
            return storeAll.contains(.steam(g.appID)) ? "Get" : "Details"
        case .pick?: return "Get"
        case nil: return "Get"
        }
    }

    func storePill(_ glyph: String, _ label: String, filled: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: glyph).foregroundStyle(filled ? .white : ButtonHint.tint(glyph))
            Text(label).lineLimit(1)
        }
        .font(.subheadline.weight(.semibold))
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background { if filled { Capsule().fill(theme.accent.color) } else { Capsule().fill(.black.opacity(0.25)) } }
        .overlay { if !filled { Capsule().stroke(.white.opacity(0.35), lineWidth: 0.8) } }
    }

    func storeShelf(_ kind: StoreRowKind, row: Int, coverH: CGFloat) -> some View {
        let focusedRow = storeRow == row
        let focus = storeRowFocus[row] ?? 0
        let coverW = coverH * 2 / 3
        let title: String = {
            switch kind {
            case .friends: return "Friends are playing"
            case .downloading: return "Downloading"
            case .library: return "In your library · not installed"
            case .free: return "Free this week on Epic"
            }
        }()
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(title).font(.headline.weight(.bold)).foregroundStyle(.white.opacity(focusedRow ? 1 : 0.75))
                if kind == .library {
                    HStack(spacing: 2) {
                        if focusedRow { BumperText("LB") }
                        ForEach(Array(["Steam", "GOG", "Epic"].enumerated()), id: \.offset) { i, name in
                            Text(name).font(.caption.weight(.semibold))
                                .foregroundStyle(i == storeLibraryTab ? theme.accent.onAccent : .white.opacity(0.75))
                                .padding(.horizontal, 10).padding(.vertical, 4)
                                .background { if i == storeLibraryTab { Capsule().fill(theme.accent.color) } }
                                .onTapGesture { storeLibraryTab = i; storeRowFocus[row] = 0; syncStoreFocus() }
                        }
                        if focusedRow { BumperText("RB") }
                    }
                    .padding(3)
                    .background(Color.white.opacity(0.08), in: Capsule())
                    .animation(.snappy(duration: 0.2), value: storeLibraryTab)
                }
            }
            .padding(.horizontal, side)
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        Color.clear.frame(width: max(side - 14, 0), height: 1).id("start")
                        if storeRowCount(kind) == 0 {
                            Text(kind == .library ? "Everything here is installed, or sign in to this store in the touch library." : "Nothing here")
                                .font(.subheadline).foregroundStyle(.white.opacity(0.6))
                                .frame(height: coverH)
                        }
                        ForEach(0..<storeRowCount(kind), id: \.self) { i in
                            storeShelfCover(kind, index: i, w: coverW, h: coverH, focused: focusedRow && i == focus)
                                .id(i)
                                .onTapGesture {
                                    if focusedRow && i == focus { storeAccept() } else { storeRow = row; storeRowFocus[row] = i; syncStoreFocus() }
                                }
                        }
                    }
                    .padding(.vertical, 8)
                    .padding(.trailing, side)
                }
                .scrollClipDisabled()
                .onChange(of: storeRowFocus[row] ?? 0) { _, i in
                    withAnimation(.easeInOut(duration: 0.25)) { reader.scrollTo(i <= 2 ? AnyHashable("start") : AnyHashable(i), anchor: i <= 2 ? .leading : .center) }
                }
                .onChange(of: storeLibraryTab) { _, _ in if kind == .library { reader.scrollTo("start", anchor: .leading) } }
            }
            // The focused game's name and line, under the shelf.
            if focusedRow, let line = storeFocusLine(kind, index: focus) {
                Text(line).font(.subheadline.weight(.semibold)).foregroundStyle(.white.opacity(0.85)).lineLimit(1)
                    .padding(.horizontal, side)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: focusedRow)
    }

    @ViewBuilder func storeShelfCover(_ kind: StoreRowKind, index: Int, w: CGFloat, h: CGFloat, focused: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: [Color(white: 0.2), Color(white: 0.09)], startPoint: .top, endPoint: .bottom)
            switch kind {
            case .friends:
                let g = friendGames[index]
                AsyncImage(url: SteamCatalog.cover(g.appID)) { $0.resizable().scaledToFill() } placeholder: { Color.clear }
                HStack(spacing: -5) {
                    ForEach(g.friends.prefix(3), id: \.id) { friendFace($0, size: 20) }
                    // Green: a friend is in this game right now.
                    Circle().fill(Color(red: 0.36, green: 0.79, blue: 0.65)).frame(width: 9, height: 9)
                        .overlay(Circle().stroke(.black, lineWidth: 2)).padding(.leading, 8)
                }
                .padding(6)
            case .downloading, .library:
                let list = kind == .downloading ? storeDownloading : storeLibrary
                let item = list[index]
                let info = storeTileInfo(item)
                let url: URL? = { if case .steam(let id) = item { return SteamCatalog.cover(id) }; return info.image }()
                AsyncImage(url: url) { $0.resizable().scaledToFill() } placeholder: {
                    Text(info.title).font(.caption.weight(.bold)).foregroundStyle(.white.opacity(0.7)).multilineTextAlignment(.center).padding(6)
                }
                .onAppear { requestInfo(item) }
                if let f = info.fraction {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.25))
                            Capsule().fill(theme.accent.color).frame(width: g.size.width * f)
                        }
                    }
                    .frame(height: 5).padding(6)
                }
                if case .steam(let id) = item, kind == .library {
                    let owners = friendsModel.friends.values.filter { $0.appID == id }
                    if !owners.isEmpty {
                        HStack(spacing: -5) { ForEach(owners.prefix(3), id: \.id) { friendFace($0, size: 20) } }.padding(6)
                    }
                }
            case .free:
                let game = freeGames.items[index]
                AsyncImage(url: game.image) { $0.resizable().scaledToFill() } placeholder: {
                    Text(game.title).font(.caption.weight(.bold)).foregroundStyle(.white.opacity(0.7)).padding(6)
                }
                Text("FREE").font(.caption2.weight(.heavy)).kerning(0.8).foregroundStyle(.black)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Color(red: 0.98, green: 0.78, blue: 0.46), in: Capsule())
                    .padding(6)
            }
        }
        .frame(width: w, height: h)
        .clipShape(shape)
        .overlay(shape.stroke(.white.opacity(0.14), lineWidth: 0.8))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(theme.accent.color, lineWidth: 2.5).padding(-4).opacity(focused ? 1 : 0))
        .shadow(color: .black.opacity(0.4), radius: focused ? 12 : 5, y: 6)
        .scaleEffect(focused ? 1.1 : 1)
        .zIndex(focused ? 1 : 0)
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: focused)
    }

    func storeFocusLine(_ kind: StoreRowKind, index: Int) -> String? {
        switch kind {
        case .friends:
            guard friendGames.indices.contains(index) else { return nil }
            let g = friendGames[index]
            return "\(g.name) · \(friendSentence(g.friends))"
        case .downloading, .library:
            let list = kind == .downloading ? storeDownloading : storeLibrary
            guard list.indices.contains(index) else { return nil }
            let info = storeTileInfo(list[index])
            var parts = [info.title, info.source.capitalized]
            if let v = verdict(list[index]) { parts.append(v.title) }
            if let f = info.fraction { parts.append("\(Int(f * 100))%") }
            return parts.joined(separator: " · ")
        case .free:
            guard freeGames.items.indices.contains(index) else { return nil }
            return freeGames.items[index].title + " · Free until " + freeGames.items[index].ends.formatted(.dateTime.month().day())
        }
    }

    // MARK: Focus and actions

    /// Keeps the shared store focus (the game page, the backdrop and the trailer) on what the store has selected.
    func syncStoreFocus() {
        var themeID: Int?
        var item: StoreItem?
        if storeRow == 0 {
            switch currentBanner {
            case .friends(let g)?: themeID = g.appID; if storeAll.contains(.steam(g.appID)) { item = .steam(g.appID) }
            case .pick(let p)?: item = p; if case .steam(let id) = p { themeID = id }
            case nil: break
            }
        } else if storeRowKinds.indices.contains(storeRow - 1) {
            let i = storeRowFocus[storeRow] ?? 0
            switch storeRowKinds[storeRow - 1] {
            case .friends: if friendGames.indices.contains(i) { themeID = friendGames[i].appID; if storeAll.contains(.steam(themeID!)) { item = .steam(themeID!) } }
            case .downloading: if storeDownloading.indices.contains(i) { item = storeDownloading[i] }
            case .library: if storeLibrary.indices.contains(i) { item = storeLibrary[i] }
            case .free: break
            }
            if themeID == nil, case .steam(let id)? = item { themeID = id }
        }
        if let item, let index = storeAll.firstIndex(of: item) { downloadFocus = index }
        storeThemeID = themeID
        restartDwell()
    }

    func switchLibraryTab(_ step: Int) {
        UISound.shared.play(.move)
        storeLibraryTab = (storeLibraryTab + step + 3) % 3
        storeRowFocus[storeRow] = 0
        syncStoreFocus()
    }

    func bannerAccept() {
        switch currentBanner {
        case .friends(let g)?:
            if let game = games.first(where: { $0.steamAppID == g.appID }) { startLaunch(game); return }
            UISound.shared.play(.select)
            downloadPageFocus = 0; downloadPage = .steam(g.appID)
        case .pick(let item)?:
            UISound.shared.play(.select)
            downloadPageFocus = 0; downloadPage = item
        case nil: break
        }
    }

    func storeAccept() {
        guard storeRow > 0, storeRowKinds.indices.contains(storeRow - 1) else { bannerAccept(); return }
        let i = storeRowFocus[storeRow] ?? 0
        switch storeRowKinds[storeRow - 1] {
        case .friends:
            guard friendGames.indices.contains(i) else { return }
            let g = friendGames[i]
            if let game = games.first(where: { $0.steamAppID == g.appID }) { startLaunch(game); return }
            UISound.shared.play(.select); downloadPageFocus = 0; downloadPage = .steam(g.appID)
        case .downloading:
            if storeDownloading.indices.contains(i) { UISound.shared.play(.select); downloadPageFocus = 0; downloadPage = storeDownloading[i] }
        case .library:
            if storeLibrary.indices.contains(i) { UISound.shared.play(.select); downloadPageFocus = 0; downloadPage = storeLibrary[i] }
        case .free:
            if freeGames.items.indices.contains(i) { UISound.shared.play(.select); UIApplication.shared.open(freeGames.items[i].url) }
        }
    }

    /// X: join the first friend in the focused game who can be joined.
    func storeJoin() {
        let game: FriendGame? = {
            if storeRow == 0, case .friends(let g)? = currentBanner { return g }
            if storeRow > 0, storeRowKinds.indices.contains(storeRow - 1), storeRowKinds[storeRow - 1] == .friends {
                let i = storeRowFocus[storeRow] ?? 0
                return friendGames.indices.contains(i) ? friendGames[i] : nil
            }
            return nil
        }()
        guard let g = game, let f = g.friends.first(where: { $0.connect != nil }), let args = f.connect else { return }
        UISound.shared.play(.launch)
        _ = friendsModel.join(appID: f.appID, arguments: args, friendID: f.id, lobbyID: f.joinableLobbyID)
    }

    func handleStore(_ command: String) {
        let kinds = storeRowKinds
        switch command {
        case "up":
            guard storeRow > 0 else { return }
            UISound.shared.play(.move)
            storeRow -= 1
        case "down":
            guard storeRow < kinds.count else { return }
            UISound.shared.play(.move)
            storeRow += 1
        case "left", "right":
            let step = command == "left" ? -1 : 1
            if storeRow == 0 {
                let n = bannerPages.count
                guard n > 1 else { return }
                UISound.shared.play(.move)
                storeBanner = (storeBanner + step + n) % n
            } else if kinds.indices.contains(storeRow - 1) {
                let n = storeRowCount(kinds[storeRow - 1])
                let i = storeRowFocus[storeRow] ?? 0
                let next = max(0, min(n - 1, i + step))
                guard next != i else { return }
                UISound.shared.play(.move)
                storeRowFocus[storeRow] = next
            }
        case "accept": storeAccept()
        case "x": storeJoin()
        case "add":
            if let item = focusedStore, storeRow > 0, kinds.indices.contains(storeRow - 1), [.downloading, .library].contains(kinds[storeRow - 1]) {
                UISound.shared.play(.select); runStoreAction(item)
            }
        case "back":
            if storeRow > 0 { UISound.shared.play(.back); storeRow = 0 }
            else { UISound.shared.play(.back); withAnimation(.easeInOut(duration: 0.2)) { section = .games } }
        default: return
        }
        syncStoreFocus()
    }
}

/// A cover turning in on its vertical axis (the banner's page change).
struct FlipIn: ViewModifier {
    let angle: Double
    func body(content: Content) -> some View {
        content.rotation3DEffect(.degrees(angle), axis: (x: 0, y: 1, z: 0), perspective: 0.5)
    }
}

/// Epic's free games of the week (its public promotions feed); A opens the game in the Epic store.
@MainActor
final class EpicFreeGames: ObservableObject {
    static let shared = EpicFreeGames()
    struct Game: Identifiable, Hashable {
        let id: String
        let title: String
        let image: URL?
        let url: URL
        let ends: Date
    }
    @Published private(set) var items: [Game] = []
    private var loaded: Date?

    func load() {
        if let loaded, Date().timeIntervalSince(loaded) < 3600 { return }
        loaded = Date()
        Task {
            guard let url = URL(string: "https://store-site-backend-static.ak.epicgames.com/freeGamesPromotions?locale=en-US&country=US&allowCountries=US"),
                  let (data, _) = try? await URLSession.shared.data(from: url),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let elements = (((root["data"] as? [String: Any])?["Catalog"] as? [String: Any])?["searchStore"] as? [String: Any])?["elements"] as? [[String: Any]]
            else { return }
            let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let now = Date()
            var games: [Game] = []
            for e in elements {
                guard let promos = (e["promotions"] as? [String: Any])?["promotionalOffers"] as? [[String: Any]],
                      let offer = (promos.first?["promotionalOffers"] as? [[String: Any]])?.first,
                      (((offer["discountSetting"] as? [String: Any])?["discountPercentage"]) as? Int) == 0,
                      let startS = offer["startDate"] as? String, let endS = offer["endDate"] as? String,
                      let start = iso.date(from: startS), let end = iso.date(from: endS), start <= now, now < end,
                      let title = e["title"] as? String else { continue }
                let images = e["keyImages"] as? [[String: Any]] ?? []
                let tall = images.first { ($0["type"] as? String) == "OfferImageTall" } ?? images.first
                let slug = (e["productSlug"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    ?? ((e["catalogNs"] as? [String: Any])?["mappings"] as? [[String: Any]])?.first?["pageSlug"] as? String
                    ?? ""
                let page = URL(string: "https://store.epicgames.com/p/\(slug)") ?? URL(string: "https://store.epicgames.com/free-games")!
                games.append(Game(id: (e["id"] as? String) ?? title, title: title,
                                  image: (tall?["url"] as? String).flatMap(URL.init(string:)), url: page, ends: end))
            }
            self.items = games
        }
    }
}
