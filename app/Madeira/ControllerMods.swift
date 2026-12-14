// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import SwiftUI
import UIKit

// EmuPC: Mods on the controller home, the console version of the Mods tab
// (ModsTab.swift). Opened from the Mods tile on the home shelf, or from a game's
// page (Mods row) straight into that game.
//
//   - The games: a row of covers (games with a trusted source, or with mods
//     added), the focused one's sources and count under it. A opens, B closes.
//   - A game: its cover on the left, a glass panel on the right with two tabs,
//     Added and Get mods (LB/RB or left/right). Added: A turns a mod on or off,
//     X removes it. Get mods: A gets the mod and what it needs, Y changes the
//     sort; the next page loads as focus nears the end.
//
// It reads the pad itself while open; ControllerHome passes nothing through.
// Log tag: [mods].

struct ControllerModsView: View {
    var start: LibraryEntry? = nil
    /// The game focused first.
    var select: UUID? = nil
    var side: CGFloat
    var close: () -> Void
    @ObservedObject private var mods = ModLibrary.shared
    @ObservedObject private var installer = ModInstaller.shared
    @ObservedObject private var theme = ThemeSettings.shared
    @State private var games: [ModLibrary.Game] = []
    @State private var focus = 0
    @State private var open: ModLibrary.Game?

    private var current: ModLibrary.Game? { games.indices.contains(focus) ? games[focus] : nil }

    var body: some View {
        ZStack {
            backdrop
            VStack(alignment: .leading, spacing: 0) {
                header
                Spacer(minLength: 8)
                if !mods.loaded {
                    HStack(spacing: 12) { ProgressView().tint(.white); Text("Finding mods for your games…").font(.headline) }
                        .frame(maxWidth: .infinity)
                } else if games.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "puzzlepiece.extension").font(.system(size: 44, weight: .semibold))
                        Text("No games with mods yet").font(.title2.weight(.bold))
                        Text("Games with mods on Thunderstore, the Hollow Knight list or Steam Workshop show up here. Mods you add by hand in the Mods tab do too.")
                            .font(.subheadline).foregroundStyle(.white.opacity(0.7)).multilineTextAlignment(.center).frame(maxWidth: 460)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(28)
                    .homePanelGlass()
                    .padding(.horizontal, side)
                } else {
                    shelf.frame(maxHeight: .infinity).padding(.vertical, 6)
                    info.padding(.top, 4)
                }
                Spacer(minLength: 8)
                HStack(spacing: 22) {
                    ButtonHint(glyph: "a.circle.fill", label: "Open")
                    ButtonHint(glyph: "b.circle.fill", label: "Back")
                }
                .padding(.horizontal, 18).padding(.vertical, 9)
                .homeGlass()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            }
            .padding(.top, 14)
            .opacity(open == nil ? 1 : 0)
            if let game = open {
                ControllerModsGame(game: game, side: side) {
                    UISound.shared.play(.back)
                    // After this press reaches every listener, so B isn't read twice.
                    DispatchQueue.main.async {
                        if start != nil { close() } else { withAnimation(.easeInOut(duration: 0.2)) { open = nil }; refresh() }
                    }
                }
                .id(game.id)
                .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
        }
        .foregroundStyle(.white)
        .animation(.easeInOut(duration: 0.2), value: open?.id)
        .onReceive(LibraryController.shared.commands) { handle($0) }
        .task {
            await mods.load()
            refresh()
            if let select, let i = games.firstIndex(where: { $0.id == select }) { focus = i }
            if let start { open = mods.game(start) }
            LogStore.shared.log("[mods] controller games=\(games.count)\(start.map { " start=\($0.title)" } ?? "")")
        }
        // The cached list (ModLibrary) is rebuilt after a change: follow it.
        .onReceive(mods.$all) { _ in refresh() }
    }

    private func refresh() {
        let id = current?.id
        games = mods.games().filter { $0.hasSource || !$0.mods.isEmpty }
        focus = games.firstIndex { $0.id == id } ?? min(focus, max(games.count - 1, 0))
    }

    private func handle(_ command: String) {
        // A game is open: it reads the pad.
        guard open == nil else { return }
        switch command {
        case "left", "right":
            let next = command == "left" ? max(focus - 1, 0) : min(focus + 1, games.count - 1)
            if next != focus, next >= 0 {
                UISelectionFeedbackGenerator().selectionChanged()
                UISound.shared.play(.move)
                focus = next
            }
        case "accept":
            guard let game = current else { return }
            UISound.shared.play(.select)
            withAnimation(.easeInOut(duration: 0.2)) { open = game }
        case "back", "menu":
            UISound.shared.play(.back)
            DispatchQueue.main.async { close() }
        default: break
        }
    }

    private var backdrop: some View {
        GeometryReader { full in
            ZStack {
                // EmuPC: over Home, not in place of it: Home shows through, blurred, with
                // the focused game's art washed over it.
                Rectangle().fill(.ultraThinMaterial)
                if let game = open ?? current {
                    LibraryArtwork(entry: game.entry, backdrop: true, soft: true)
                        .frame(width: full.size.width, height: full.size.height).clipped()
                        .scaleEffect(1.12)
                        .opacity(0.55)
                        .id(game.id).transition(.opacity)
                }
                Color.black.opacity(0.4)
                LinearGradient(colors: [.black.opacity(0.4), .clear, .black.opacity(0.85)], startPoint: .top, endPoint: .bottom)
                RadialGradient(colors: [.clear, .black.opacity(0.7)], center: .center, startRadius: 160, endRadius: 900)
            }
            .animation(.easeInOut(duration: 0.35), value: current?.id)
        }
        .ignoresSafeArea()
    }

    private var header: some View {
        // A glass pill like Home's profile pill, not a big title block.
        HStack(spacing: 10) {
            Image(systemName: "puzzlepiece.extension.fill")
                .font(.subheadline.weight(.bold))
                .frame(width: 34, height: 34)
                .background(theme.accent.color, in: Circle())
            VStack(alignment: .leading, spacing: 0) {
                Text("Mods").font(.headline.weight(.bold))
                Text("Thunderstore · Workshop").font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.65))
            }
        }
        .padding(.leading, 6).padding(.trailing, 16).padding(.vertical, 6)
        .homeGlass()
        .padding(.horizontal, side)
    }

    /// The same 3D cover flow as Home: the focused cover in the middle with a ring just
    /// outside it, the others turned away and fading.
    private var shelf: some View {
        GeometryReader { geo in
            let ch = min(geo.size.height / 1.06, geo.size.width * 0.42 * 1.5)
            let cw = ch * 2 / 3
            ZStack {
                ForEach(Array(games.enumerated()), id: \.element.id) { i, game in
                    let o = i - focus
                    let a = abs(o)
                    if a <= 4 {
                        let x = CGFloat(o) * cw * 0.62 + (o == 0 ? 0 : CGFloat(o.signum()) * cw * 0.35)
                        LibraryArtwork(entry: game.entry)
                            .frame(width: cw, height: ch)
                            .background(LinearGradient(colors: [Color(white: 0.2), Color(white: 0.09)], startPoint: .top, endPoint: .bottom))
                            .overlay(alignment: .topTrailing) {
                                if game.on > 0 {
                                    Text("\(game.on) ON").font(.caption2.weight(.heavy)).kerning(0.6)
                                        .foregroundStyle(.black)
                                        .padding(.horizontal, 8).padding(.vertical, 4)
                                        .background(Color.green, in: Capsule())
                                        .padding(8)
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.8))
                            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .stroke(theme.accent.color, lineWidth: 2.5).padding(-5).opacity(o == 0 ? 1 : 0))
                            .shadow(color: .black.opacity(0.45), radius: o == 0 ? 18 : 8, y: 10)
                            .rotation3DEffect(.degrees(o == 0 ? 0 : Double(-o.signum()) * 45), axis: (x: 0, y: 1, z: 0), perspective: 0.5)
                            .scaleEffect(o == 0 ? 1.06 : 0.82)
                            .opacity(a > 3 ? 0 : 1 - Double(a) * 0.18)
                            .zIndex(Double(10 - a))
                            .position(x: geo.size.width / 2 + x, y: geo.size.height / 2)
                            .onTapGesture {
                                if o == 0 { UISound.shared.play(.select); withAnimation { open = game } } else { focus = i }
                            }
                    }
                }
            }
            .animation(.timingCurve(0.2, 0.8, 0.2, 1, duration: 0.45), value: focus)
        }
    }

    private var info: some View {
        VStack(spacing: 8) {
            if let game = current {
                Text(game.entry.title).font(.title2.weight(.heavy)).lineLimit(1).minimumScaleFactor(0.7)
                    .shadow(color: .black.opacity(0.65), radius: 10)
                HStack(spacing: 10) {
                    ForEach(game.sources, id: \.title) { source in
                        Label(source.title, systemImage: source.symbol)
                    }
                    if game.sources.isEmpty { Label("Added by hand", systemImage: "hand.raised.fill") }
                    if !game.mods.isEmpty {
                        Text("·").foregroundStyle(.white.opacity(0.4))
                        Text("\(game.mods.count) added")
                    }
                }
                .font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 14).padding(.vertical, 6)
                .homeGlass()
            }
        }
        .frame(maxWidth: .infinity)
        .id(current?.id).transition(.opacity)
        .animation(.easeInOut(duration: 0.2), value: current?.id)
    }
}

/// One game's mods with the controller.
private struct ControllerModsGame: View {
    let game: ModLibrary.Game
    var side: CGFloat
    var back: () -> Void
    @StateObject private var browser: ModBrowser
    @ObservedObject private var installer = ModInstaller.shared
    @ObservedObject private var theme = ThemeSettings.shared
    @State private var tab = 0
    @State private var focus = 0
    @State private var added: [GameMod] = []
    @State private var addedKeys = Set<String>()
    @State private var removing: GameMod?
    @State private var note: String?
    @Namespace private var tabSpace

    init(game: ModLibrary.Game, side: CGFloat, back: @escaping () -> Void) {
        self.game = game
        self.side = side
        self.back = back
        _browser = StateObject(wrappedValue: ModBrowser(entry: game.entry, thunderstore: game.thunderstore, hollowKnight: game.hollowKnight))
    }

    private var tabs: [String] { browser.hasCatalog ? ["Added", "Get mods"] : ["Added"] }
    private var count: Int { tab == 0 ? added.count : browser.items.count }

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                HStack(alignment: .center, spacing: 26) {
                    VStack(alignment: .leading, spacing: 12) {
                        LibraryArtwork(entry: game.entry)
                            .frame(width: geo.size.height * 0.36, height: geo.size.height * 0.54)
                            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(.white.opacity(0.24), lineWidth: 1.2))
                            .shadow(color: .black.opacity(0.55), radius: 22, y: 10)
                        Text(game.entry.title).font(.title3.weight(.heavy)).lineLimit(2).minimumScaleFactor(0.7)
                            .frame(width: geo.size.height * 0.36, alignment: .leading)
                        Text("\(added.count) added · \(added.filter(\.enabled).count) on")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(.white.opacity(0.7))
                    }
                    panel
                        .frame(maxHeight: geo.size.height - 92)
                }
                .frame(maxHeight: .infinity)
                hints
                    .padding(.vertical, 10)
            }
            .padding(.leading, IslandMargins.current(tight: false).leading)
            .padding(.trailing, IslandMargins.current(tight: false).trailing)
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea(.container, edges: .horizontal)
        .overlay { if let mod = removing { confirm(mod) } }
        .onReceive(LibraryController.shared.commands) { handle($0) }
        .onAppear { reload(); browser.start() }
        .onChange(of: installer.revision) { reload() }
        .onChange(of: installer.notice) { _, text in
            if let text { note = text; installer.notice = nil }
        }
        .onChange(of: installer.error) { _, text in
            if let text { note = text; installer.error = nil }
        }
        .onChange(of: focus) { _, f in
            if tab == 1, browser.more, f >= browser.items.count - 4 { browser.loadMore() }
        }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                if tabs.count > 1 { BumperText("LB") }
                HStack(spacing: 2) {
                    ForEach(tabs.indices, id: \.self) { i in
                        Text(tabs[i]).font(.subheadline.weight(.semibold))
                            .foregroundStyle(i == tab ? theme.accent.onAccent : .white.opacity(0.75))
                            .padding(.horizontal, 16).padding(.vertical, 7)
                            .background {
                                if i == tab { Capsule().fill(theme.accent.color).matchedGeometryEffect(id: "modsTab", in: tabSpace) }
                            }
                            .contentShape(Capsule())
                            .onTapGesture { switchTab(to: i) }
                    }
                }
                .padding(3)
                .background(Color.white.opacity(0.08), in: Capsule())
                if tabs.count > 1 { BumperText("RB") }
                Spacer()
                if tab == 1, browser.source == .thunderstore {
                    HStack(spacing: 6) {
                        Image(systemName: "y.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, ButtonHint.tint("y."))
                        Text(browser.order.title)
                    }
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .homeGlass()
                }
            }
            .animation(.snappy(duration: 0.18), value: tab)
            if let status = installer.working[ModInstaller.profileKey] {
                HStack(spacing: 8) { ProgressView().controlSize(.small).tint(.white); Text("Importing profile: " + status) }
                    .font(.footnote.weight(.semibold))
            } else if let note {
                Text(note).font(.footnote.weight(.semibold)).foregroundStyle(.yellow).lineLimit(3)
            }
            ScrollViewReader { reader in
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        Color.clear.frame(height: 0).id("top")
                        if tab == 0 {
                            if added.isEmpty {
                                empty(browser.hasCatalog ? "No mods yet. Press RB for Get mods." : "No mods yet. Add one by hand in the Mods tab (touch).")
                            }
                            // Identified by position, the id scrollTo uses: in a lazy stack a
                            // row's own .id() isn't known until it's built, so focus ran off
                            // the screen instead of scrolling.
                            ForEach(added.indices, id: \.self) { i in
                                addedRow(added[i], focused: i == focus)
                                    .onTapGesture { focus = i; toggle(added[i]) }
                            }
                        } else {
                            ForEach(browser.items.indices, id: \.self) { i in
                                getRow(browser.items[i], focused: i == focus)
                                    .onTapGesture { focus = i; get(browser.items[i]) }
                            }
                            if browser.loading {
                                HStack { Spacer(); ProgressView().tint(.white); Spacer() }.padding(.vertical, 10)
                            } else if browser.items.isEmpty, let failure = browser.failure {
                                empty(failure)
                            }
                        }
                    }
                    .padding(.horizontal, 2).padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: focus) { _, f in
                    withAnimation(.easeOut(duration: 0.18)) {
                        if f == 0 { reader.scrollTo("top", anchor: .top) } else { reader.scrollTo(f, anchor: .center) }
                    }
                }
                .onChange(of: tab) { _, _ in reader.scrollTo("top", anchor: .top) }
            }
        }
        .padding(16)
        .modifier(GlassPanel(cornerRadius: 24))
    }

    private func empty(_ text: String) -> some View {
        Text(text).font(.headline).foregroundStyle(.white.opacity(0.7))
            .frame(maxWidth: .infinity).padding(.vertical, 30)
    }

    private func rowBackground(_ focused: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        // Inset strokes and no scale or shadow: the focused row grew past the list and
        // was cut at its edge, and a blurred shadow per row cost every scroll frame.
        return shape.fill(focused ? Color.white.opacity(0.14) : Color.white.opacity(0.05))
            .overlay(shape.strokeBorder(focused ? theme.accent.color : Color.clear, lineWidth: 2))
    }

    private func addedRow(_ mod: GameMod, focused: Bool) -> some View {
        HStack(spacing: 14) {
            ModGlyph(title: mod.name, icon: ModGlyph.icon(mod), size: 46)
                .saturation(mod.enabled ? 1 : 0).opacity(mod.enabled ? 1 : 0.6)
            VStack(alignment: .leading, spacing: 2) {
                Text(mod.name).font(.headline).lineLimit(1)
                Text(detail(mod)).font(.caption.weight(.medium)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
            }
            Spacer(minLength: 8)
            // Drawn like the system switch (the row is the control: A turns it on or off).
            Capsule().fill(mod.enabled ? Color.green : Color.white.opacity(0.2))
                .frame(width: 50, height: 30)
                .overlay(alignment: mod.enabled ? .trailing : .leading) {
                    Circle().fill(.white).padding(2.5).shadow(color: .black.opacity(0.2), radius: 2, y: 1)
                }
                .animation(.spring(response: 0.3, dampingFraction: 0.75), value: mod.enabled)
                .accessibilityLabel(mod.enabled ? "On" : "Off")
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(rowBackground(focused))
        .animation(.easeOut(duration: 0.12), value: focused)
        .contentShape(Rectangle())
    }

    private func getRow(_ item: ModItem, focused: Bool) -> some View {
        HStack(spacing: 14) {
            ModGlyph(title: item.title, icon: item.icon, size: 52)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.headline).lineLimit(1)
                Text(item.summary).font(.caption).foregroundStyle(.white.opacity(0.65)).lineLimit(1)
                HStack(spacing: 10) {
                    Text(item.author)
                    if let downloads = item.downloads {
                        Label(downloads.formatted(.number.notation(.compactName)), systemImage: "arrow.down.circle")
                    }
                    if let version = item.version { Text("v" + version) }
                }
                .font(.caption2.weight(.semibold)).foregroundStyle(.white.opacity(0.5)).lineLimit(1)
            }
            Spacer(minLength: 8)
            Group {
                if let status = installer.working[item.id] {
                    HStack(spacing: 6) { ProgressView().controlSize(.small).tint(.white); Text(status).lineLimit(1) }
                        .font(.caption.weight(.semibold)).frame(maxWidth: 130)
                } else if addedKeys.contains(item.id) {
                    Label("Added", systemImage: "checkmark").font(.caption.weight(.heavy)).foregroundStyle(.white.opacity(0.7))
                } else {
                    Text("GET").font(.caption.weight(.heavy)).kerning(0.8)
                        .foregroundStyle(focused ? theme.accent.onAccent : .white)
                        .frame(width: 58).padding(.vertical, 6)
                        .background(focused ? theme.accent.color : Color.white.opacity(0.16), in: Capsule())
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(rowBackground(focused))
        .animation(.easeOut(duration: 0.12), value: focused)
        .contentShape(Rectangle())
    }

    private var hints: some View {
        HStack(spacing: 22) {
            if tab == 0 {
                if !added.isEmpty {
                    ButtonHint(glyph: "a.circle.fill", label: "Turn On/Off")
                    ButtonHint(glyph: "x.circle.fill", label: "Remove")
                }
            } else {
                ButtonHint(glyph: "a.circle.fill", label: "Get")
                if browser.source == .thunderstore {
                    ButtonHint(glyph: "y.circle.fill", label: "Sort")
                    ButtonHint(glyph: "x.circle.fill", label: "Paste Friend's Code")
                }
            }
            ButtonHint(glyph: "b.circle.fill", label: "Back")
        }
        .padding(.horizontal, 18).padding(.vertical, 9)
        .homeGlass()
        .frame(maxWidth: .infinity)
    }

    private func confirm(_ mod: GameMod) -> some View {
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea()
            VStack(spacing: 14) {
                ModGlyph(title: mod.name, icon: ModGlyph.icon(mod), size: 64)
                Text("Remove \(mod.name)?").font(.title2.weight(.bold)).multilineTextAlignment(.center)
                Text("The mod's files come out of the game and the game's own files go back.")
                    .font(.subheadline).foregroundStyle(.white.opacity(0.7)).multilineTextAlignment(.center)
                HStack(spacing: 22) {
                    ButtonHint(glyph: "a.circle.fill", label: "Remove")
                    ButtonHint(glyph: "b.circle.fill", label: "Keep")
                }
                .padding(.top, 4)
            }
            .padding(28)
            .frame(maxWidth: 440)
            .homeCardGlass()
        }
        .transition(.opacity)
    }

    private func detail(_ mod: GameMod) -> String {
        let size = ByteCountFormatter.string(fromByteCount: mod.bytes, countStyle: .file)
        let version = mod.version.map { $0.isEmpty ? "" : " " + $0 } ?? ""
        if let source = mod.source {
            if source.hasPrefix("profile:") { return "\(mod.files.count) settings files · " + size }
            return (source.hasPrefix("ts:") ? "Thunderstore" : "Hollow Knight list") + version + " · " + size
        }
        return (mod.kind == .bepinex ? "BepInEx" : mod.kind == .plugin ? "BepInEx plugin" : "By hand") + " · " + size
    }

    private func reload() {
        added = GameMods.list(game.entry)
        addedKeys = Set(installer.installed(game.entry).keys)
        focus = min(focus, max(count - 1, 0))
    }

    private func switchTab(to next: Int) {
        guard next != tab, tabs.indices.contains(next) else { return }
        UISound.shared.play(.move)
        tab = next; focus = 0; note = nil
    }

    private func toggle(_ mod: GameMod) {
        guard wine_process_is_running() == 0 else { note = "Close the game that's running to change mods."; return }
        UISound.shared.play(.select)
        do { try GameMods.setEnabled(!mod.enabled, mod, game.entry) } catch { note = error.localizedDescription }
        installer.changed()
    }

    private func get(_ item: ModItem) {
        guard installer.working[item.id] == nil, !addedKeys.contains(item.id) else { return }
        UISound.shared.play(.select)
        browser.get(item)
    }

    private func handle(_ command: String) {
        if let mod = removing {
            switch command {
            case "accept":
                removing = nil
                do { try GameMods.remove(mod, game.entry) } catch { note = error.localizedDescription }
                UISound.shared.play(.select)
                installer.changed()
            case "back", "x": removing = nil; UISound.shared.play(.back)
            default: break
            }
            return
        }
        switch command {
        case "up":
            if focus > 0 { focus -= 1; UISound.shared.play(.move) }
        case "down":
            if focus < count - 1 { focus += 1; UISound.shared.play(.move) }
        case "tab", "right": switchTab(to: min(tab + 1, tabs.count - 1))
        case "tabBack", "left": switchTab(to: max(tab - 1, 0))
        case "accept":
            if tab == 0 { if added.indices.contains(focus) { toggle(added[focus]) } }
            else if browser.items.indices.contains(focus) { get(browser.items[focus]) }
        case "x" where tab == 1 && browser.source == .thunderstore:
            // A friend's r2modman / Thunderstore Mod Manager code, copied (from Discord, Messages…).
            guard installer.working[ModInstaller.profileKey] == nil else { return }
            guard let text = UIPasteboard.general.string, Thunderstore.profileCode(in: text) != nil else {
                note = "Copy your friend's profile code first (r2modman: Export profile as code), then press X."
                return
            }
            UISound.shared.play(.select)
            note = nil
            Task { await installer.importProfile(text, for: game.entry) }
        case "x":
            if tab == 0, added.indices.contains(focus) {
                guard wine_process_is_running() == 0 else { note = "Close the game that's running to change mods."; return }
                UISound.shared.play(.select)
                withAnimation(.easeInOut(duration: 0.15)) { removing = added[focus] }
            }
        case "add":
            if tab == 1, browser.source == .thunderstore { UISound.shared.play(.move); focus = 0; browser.cycleOrder() }
        case "back", "menu": back()
        default: break
        }
    }
}

/// A bumper's key label beside the tabs.
struct BumperText: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.caption2.weight(.heavy)).foregroundStyle(.white.opacity(0.8))
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(.white.opacity(0.28), lineWidth: 1))
    }
}
