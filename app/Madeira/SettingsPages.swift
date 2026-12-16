// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import SwiftUI

// Settings in pages, as Game details is: the Settings tab lists a few groups of rows,
// and each row opens a page with the sections that were on the one long page. Each
// section is the same view it was there. While the search field holds text, the tab
// shows the one long page filtered, as before, so a match is found wherever it lives.
// env.MADEIRA_SETTINGS_PAGES = 0 keeps the one long page.

enum SettingsPages {
    /// On by default: the Settings tab lists its pages, each opening the sections it holds.
    /// 0: the one long page with every section, as before.
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_SETTINGS_PAGES") }

    enum Page: Hashable, CaseIterable {
        case steam, gog, itch, epic, ea, amazon, runtimes, graphics, display, memory, pointer, controllers, jit, signing, saves, drives,
             appearance, advanced, credits

        var title: String {
            switch self {
            case .steam: return "Steam and Dock"
            case .gog: return "GOG"
            case .itch: return "itch.io"
            case .epic: return "Epic Games"
            case .ea: return "EA app"
            case .amazon: return "Amazon Games"
            case .runtimes: return "Runtimes"
            case .graphics: return "Graphics"
            case .display: return "Display"
            case .memory: return "Memory and sync"
            case .pointer: return "Pointer and touch"
            case .controllers: return "Controllers"
            case .jit: return "JIT"
            case .signing: return "Signing"
            case .saves: return "Saves and backups"
            case .drives: return "External drives"
            case .appearance: return "Appearance"
            case .advanced: return "Advanced"
            case .credits: return "Credits"
            }
        }

        /// EmuPC: each page's own colour, as in iOS Settings.
        var color: Color {
            switch self {
            case .steam: return Color(red: 0.11, green: 0.24, blue: 0.42)
            case .gog: return .purple
            case .itch: return Color(red: 0.98, green: 0.36, blue: 0.36)
            case .epic: return Color(white: 0.22)
            case .ea: return .red
            case .amazon: return .orange
            case .runtimes: return .indigo
            case .graphics: return .teal
            case .display: return .blue
            case .memory: return .green
            case .pointer: return .cyan
            case .controllers: return .mint
            case .jit: return .yellow
            case .signing: return .pink
            case .saves: return .brown
            case .drives: return .gray
            case .appearance: return .blue
            case .advanced: return .gray
            case .credits: return .red
            }
        }

        var symbol: String {
            switch self {
            case .steam: return "shippingbox.fill"
            case .gog: return "bag.fill"
            case .itch: return "arrow.down.app"
            case .epic: return "gamecontroller"
            case .ea: return "arrow.down.circle"
            case .amazon: return "shippingbox.circle"
            case .runtimes: return "puzzlepiece.extension.fill"
            case .graphics: return "cpu"
            case .display: return "display"
            case .memory: return "memorychip"
            case .pointer: return "cursorarrow"
            case .controllers: return "gamecontroller.fill"
            case .jit: return "bolt.fill"
            case .signing: return "signature"
            case .saves: return "externaldrive.badge.timemachine"
            case .drives: return "externaldrive.fill"
            case .appearance: return "paintpalette.fill"
            case .advanced: return "wrench.and.screwdriver"
            case .credits: return "heart.fill"
            }
        }

        // A page shows when the long page would show its sections: the same switches.
        @MainActor var shown: Bool {
            switch self {
            case .steam: return SteamSettingsSection.shown
            case .gog: return GOGLibrary.enabled
            case .itch: return ItchLibrary.enabled
            case .epic: return EpicLibrary.enabled
            case .ea: return EALibrary.enabled
            case .amazon: return AmazonLibrary.enabled
            case .signing: return SigningRefresh.enabled
            case .graphics: return GraphicsSettings.shown
            case .display, .memory: return LibraryView.runtimeSettingsShown
            default: return true
            }
        }
    }

    /// The rows of the Settings tab, in groups.
    static let groups: [(String?, [Page])] = [
        ("Getting games", [.steam, .gog, .itch, .epic, .ea, .amazon, .runtimes]),
        ("Running games", [.graphics, .display, .memory, .pointer, .controllers]),
        ("Device", [.jit, .signing, .saves, .drives]),
        (nil, [.appearance, .advanced, .credits]),
    ]
}

/// The Settings tab's first page: the status, then a row for each page.
struct SettingsPagesList: View {
    var startDock: (DockGame, Bool) -> Void
    @ObservedObject private var jitState = LibraryJITState.shared
    @ObservedObject private var liquidMetal = LiquidMetalSetting.shared
    @ObservedObject private var theme = ThemeSettings.shared
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Form {
            Section { LibraryStatus().listRowBackground(Color.clear) }
            ForEach(Array(SettingsPages.groups.enumerated()), id: \.offset) { _, group in
                let pages = group.1.filter(\.shown)
                if !pages.isEmpty {
                    Section {
                        ForEach(pages, id: \.self) { page in
                            NavigationLink { SettingsPageView(page: page, startDock: startDock) } label: { row(page) }
                                .listRowBackground(colorScheme == .dark ? Color.white.opacity(0.07) : nil)
                        }
                    } header: { if let title = group.0 { Text(title) } }
                }
            }
        }
        .scrollContentBackground(colorScheme == .dark ? .hidden : .automatic)
        // The status row has no section header, so the grouped list's default top margin left a tall
        // empty band under the search field (same as the download store); pull it up.
        .contentMargins(.top, 4, for: .scrollContent)
        .background {
            if colorScheme == .dark { AmbientGlassBackdrop() }
        }
    }

    @ViewBuilder private func row(_ page: SettingsPages.Page) -> some View {
        // iOS Settings' icons: a white glyph on the page's own colour, with a soft top light.
        let icon = Image(systemName: page.symbol)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(page == .jit ? Color.black.opacity(0.8) : .white)
            .frame(width: 30, height: 30)
            .background {
                let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
                shape.fill(page.color.gradient)
                    .overlay(shape.fill(LinearGradient(colors: [.white.opacity(0.22), .clear], startPoint: .top, endPoint: .center)))
            }
        if let value = summary(page) {
            LabeledContent { Text(value).lineLimit(1) } label: {
                HStack(spacing: 12) { icon; Text(page.title) }
            }
        } else {
            HStack(spacing: 12) { icon; Text(page.title) }
        }
    }

    private func summary(_ page: SettingsPages.Page) -> String? {
        switch page {
        case .jit: return jitState.enabled ? "On" : "Off"
        case .appearance: return liquidMetal.on ? "Liquid metal" : "Liquid Glass"
        default: return nil
        }
    }
}

/// One page. Its sheets hang off its own Form, as the long page's did, never off a
/// page the navigation has covered.
struct SettingsPageView: View {
    let page: SettingsPages.Page
    var startDock: (DockGame, Bool) -> Void
    @State private var sheet: SettingsSheet?
    @State private var refresh = 0
    @ObservedObject private var input = InputSettings.shared
    @ObservedObject private var liquidMetal = LiquidMetalSetting.shared
    @AppStorage(LibraryGridArm.key) private var zoomableGrid = false
    @AppStorage(PlayReplay.enabledKey) private var replayOn = true
    @AppStorage(GridZoomHapticPlayer.key) private var zoomHaptics = true
    @AppStorage(TouchControlStyle.key) private var controlStyle = "glass"
    @State private var developerUI = !FrontendChoice.preferNew
    @State private var gameThemeOn = GameTheme.enabled
    @State private var restartNotice = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Form { content }
            // EmuPC: the same backdrop as the list it opened from, so pushing in doesn't flash to plain grey.
            .scrollContentBackground(colorScheme == .dark ? .hidden : .automatic)
            .background { if colorScheme == .dark { AmbientGlassBackdrop() } }
            .navigationTitle(page.title).navigationBarTitleDisplayMode(.inline)
            .alert("Restart EmuPC", isPresented: $restartNotice) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Close EmuPC from the app switcher and open it again to switch interfaces.")
            }
            .sheet(item: $sheet, onDismiss: { refresh += 1 }) { sheet in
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

    @ViewBuilder private var content: some View {
        switch page {
        case .steam: SteamSettingsSection(open: { sheet = $0 })
        case .gog: GOGSettingsSection(open: { sheet = $0 })
        case .itch: ItchSettingsSection()
        case .epic: EpicSettingsSection(open: { sheet = $0 })
        case .ea: EASettingsSection(open: { sheet = $0 })
        case .amazon: AmazonSettingsSection(open: { sheet = $0 })
        case .runtimes:
            WineMonoSettingsSection()
            if VCRedistModel.enabled { VCRedistSettingsSection() }
            WineGeckoSettingsSection()
        case .graphics: GraphicsSettings(refresh: refresh)
        case .display: DisplayRateSettings()
        case .memory: RuntimeMemorySyncSettings(open: { sheet = $0 }, refresh: refresh)
        case .pointer: Section("Pointer") { LibraryPointerSettings() }
        case .controllers:
            ControllerTestSection()
            RemotePadSettingsSection()
            SteamControllerSettingsSection()
        case .jit: JITSettingsSection()
        case .signing: SigningSettingsSection()
        case .saves: SavesSection()
        case .drives: ExternalDrivesSection()
        case .appearance: appearance
        case .advanced:
            AutoFitSettingsSection()
            HeatGuardSettingsSection()
            InstantReplaySettingsSection()
            if LaptopMode.shared.foldable { LaptopModeSettingsSection() }
            Section {
                Toggle("Extended logging", isOn: $input.diagnostics)
                // ClaudeHelp.swift: the fixes guide, logs and madeira.cfg to a chat.
                ClaudeHelpButton(entry: nil)
            } header: { Text("Diagnostics") } footer: {
                Text("Get Help from Claude shares a guide to known fixes, the last logs and madeira.cfg. For one game's config too, use the button on its Game details page.")
            }
            Section {
                Button("All settings") { sheet = .allSettings }
            } footer: {
                Text("Every option Madeira reads from madeira.cfg, by subsystem.")
            }
        case .credits: SettingsCreditsSection()
        }
    }

    @ViewBuilder private var appearance: some View {
        Section {
            Toggle("Liquid metal", isOn: $liquidMetal.on)
        } footer: {
            Text("Flowing chrome on the bars and the Desktop button. Off, they use the system's Liquid Glass.")
        }
        Section {
            Picker("Touch control buttons", selection: $controlStyle) {
                ForEach(TouchControlStyle.styles, id: \.id) { Text($0.name).tag($0.id) }
            }
        } footer: {
            Text("Glass is the system's Liquid Glass. Solid draws each button as a plain opaque disc; a game's Opacity slider still fades them.")
        }
        Section {
            Toggle("New library grid", isOn: $zoomableGrid)
            if zoomableGrid {
                Toggle("Zoom haptics", isOn: $zoomHaptics)
            }
        } footer: {
            Text("Pinch the library's cards to change how many fit across. Off, the cards use the original grid. Zoom haptics click as the pinch crosses a size.")
        }
        Section {
            Toggle("Replay", isOn: Binding(get: { replayOn }, set: { on in
                replayOn = on; PlayReplay.shared.objectWillChange.send()
            }))
        } footer: {
            Text("Your year of play as a story: hours, top games, the year day by day and your play style. On, it is the Library's banner in December and the first week of January, and in the Library's sort menu all year. EmuPC still keeps track of your play while it's off.")
        }
        Section {
            Toggle("Game music and trailers", isOn: Binding(get: { gameThemeOn }, set: { on in
                gameThemeOn = on; GameTheme.enabled = on; if !on { GameTheme.shared.stop() }
            }))
        } footer: {
            Text("The last game you played shows its Steam trailer behind its art on Library, and the focused game's in controller mode, with its music. Mute one game with the speaker button next to Play.")
        }
        Section {
            Toggle("Use developer interface", isOn: Binding(get: { developerUI }, set: { on in
                developerUI = on; FrontendChoice.choose(new: !on); restartNotice = true
            }))
        } header: { Text("Interface") } footer: {
            Text("The developer interface is EmuPC's original diagnostic screen. The change applies after EmuPC restarts.")
        }
    }
}

/// The credits, on their own page and last on the long one.
struct SettingsCreditsSection: View {
    var body: some View {
        Section {
            MadeiraCredit(name: "Will Faust", handle: "willfaust", role: "Created Madeira")
            MadeiraCredit(name: "Nick", handle: "125hz", role: "32-bit game support, the game library and Madeira Dock")
            MadeiraCredit(name: "Jfishin", handle: "Jfishin", role: "The original native Steam sign-in, library and downloads")
            MadeiraCredit(name: "Jesse", handle: "JesseLovelace", role: "Steam Cloud saves, faster game launches, and fixes that let more games run")
            MadeiraCredit(name: "Dan Perks", handle: "danperks", role: "In-app JIT without StikDebug, and pairing without a computer")
            MadeiraCredit(name: "bahacan16", handle: "bahacan16", role: "Direct3D 12 and DXMT fixes, game launcher windows, per-game settings, PlayStation controllers, and save backups")
            MadeiraCredit(name: "spitefulowl", handle: "spitefulowl", role: "Wine and FEX runtime fixes, DXMT texture and memory fixes, audio, the swap tier, and library launch options")
            MadeiraCredit(name: "meshoklv", handle: "meshoklv", role: "Controller fixes for games that ship their own XInput or need focus, touch taps that stay off the mouse, and a crash-guard fix")
            MadeiraCredit(name: "TheHadesc", handle: "TheHadesc", role: "Madeira Dock starts for games whose Steam launch entries do not start at zero, and a touch gamepad that survives the in-game keyboard")
        } header: { Text("Credits") } footer: {
            Text("EmuPC is built on Madeira, Wine, FEX-Emu, DXMT by Feifan He (3Shain) with the Direct3D 9 frontend by David Acevedo (dacevedo12), rpmalloc by Mattias Jansson, StikDebug, StikJIT and idevice. Thank you to everyone who contributes to these projects.")
        }
    }
}
