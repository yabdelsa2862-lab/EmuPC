// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Combine
import SwiftUI
import UIKit

// EmuPC: the Mods tab, and the models it shares with the controller home's Mods
// (ControllerMods.swift).
//
//   - ModLibrary: which of the library's games have mods from a source EmuPC trusts
//     (ModCatalog.swift: Thunderstore, the Hollow Knight mod list, Steam Workshop).
//   - ModBrowser: one game's catalogue (search, sort, pages) and Get.
//   - ModsTabView: the tab. Games ready to mod as wide art cards, every other game
//     to add a mod by hand, and what EmuPC trusts.
//   - GameModsBrowser: one game. Its art, its added mods, then the catalogue as
//     App Store style rows with a Get button; a mod opens a details sheet.

// MARK: - Models

@MainActor
final class ModLibrary: ObservableObject {
    static let shared = ModLibrary()
    @Published private(set) var thunderstore: [ThunderstoreGame] = []
    @Published private(set) var loaded = false
    @Published private(set) var failure: String?
    /// Every game with its sources and mods, rebuilt when the library or a game's mods
    /// change, not on every redraw (each game's mods are a file on disk).
    @Published private(set) var all: [Game] = []
    private var loading = false
    private var watchers: Set<AnyCancellable> = []

    private init() {
        ModInstaller.shared.$revision.map { _ in () }
            .merge(with: LibraryModel.shared.$entries.map { _ in () })
            .debounce(for: .milliseconds(80), scheduler: DispatchQueue.main)
            .sink { [weak self] in self?.refresh() }
            .store(in: &watchers)
    }

    struct Game: Identifiable {
        let entry: LibraryEntry
        let thunderstore: ThunderstoreGame?
        let hollowKnight: Bool
        let workshop: Bool
        let mods: [GameMod]
        var id: UUID { entry.id }
        var on: Int { mods.filter(\.enabled).count }
        var hasSource: Bool { thunderstore != nil || hollowKnight || workshop }
        var sources: [(title: String, symbol: String)] {
            (hollowKnight ? [("Hollow Knight list", "ladybug.fill")] : [])
                + (thunderstore != nil ? [("Thunderstore", "bolt.fill")] : [])
                + (workshop ? [("Steam Workshop", "square.stack.3d.up.fill")] : [])
        }
    }

    func load() async {
        guard !loaded, !loading else { return }
        loading = true
        do { thunderstore = try await Thunderstore.games() } catch { failure = "Thunderstore didn't load: \(error.localizedDescription)" }
        loaded = true; loading = false
        refresh()
    }

    func refresh() {
        all = LibraryModel.shared.entries
            .filter { $0.desktop != true }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
            .map(game)
    }

    /// A game's mods from the cache (the file when the game isn't in it yet).
    func mods(_ entry: LibraryEntry) -> [GameMod] {
        all.first { $0.id == entry.id }?.mods ?? GameMods.list(entry)
    }

    func game(_ entry: LibraryEntry) -> Game {
        let workshop = entry.steamAppID.map { id in
            SteamOwnedLibrary.workshopEnabled && SteamOwnedLibrary.shared.game(id)?.workshop == true
        } ?? false
        return Game(entry: entry, thunderstore: Thunderstore.match(entry, in: thunderstore),
                    hollowKnight: HollowKnightMods.isHollowKnight(entry), workshop: workshop, mods: GameMods.list(entry))
    }

    /// The library's games (desktops left out), A to Z.
    func games(search: String = "") -> [Game] {
        if all.isEmpty, !LibraryModel.shared.entries.isEmpty { refresh() }
        let q = search.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? all : all.filter { $0.entry.title.localizedCaseInsensitiveContains(q) }
    }
}

/// A mod from a source, as both front ends show it.
struct ModItem: Identifiable, Hashable {
    enum Origin: Hashable { case thunderstore(ThunderstorePackage), hollowKnight(HollowKnightMod) }
    let origin: Origin

    /// The key ModInstaller and GameMod.source use.
    var id: String {
        switch origin {
        case .thunderstore(let p): return "ts:" + p.id
        case .hollowKnight(let m): return "hk:" + m.name
        }
    }
    var title: String {
        switch origin { case .thunderstore(let p): return p.title; case .hollowKnight(let m): return m.displayName }
    }
    var author: String {
        switch origin {
        case .thunderstore(let p): return p.namespace.replacingOccurrences(of: "_", with: " ")
        case .hollowKnight(let m): return m.authors.isEmpty ? "Hollow Knight community" : m.authors.joined(separator: ", ")
        }
    }
    var summary: String {
        switch origin { case .thunderstore(let p): return p.description; case .hollowKnight(let m): return m.description }
    }
    var icon: URL? { if case .thunderstore(let p) = origin { return p.icon }; return nil }
    var downloads: Int? { if case .thunderstore(let p) = origin { return p.downloads }; return nil }
    var likes: Int? { if case .thunderstore(let p) = origin { return p.rating }; return nil }
    var updated: Date? { if case .thunderstore(let p) = origin { return p.updated }; return nil }
    var version: String? { if case .hollowKnight(let m) = origin { return m.version }; return nil }
    var tags: [String] {
        switch origin { case .thunderstore(let p): return p.categories; case .hollowKnight(let m): return m.tags }
    }
    var isLibrary: Bool { tags.contains { ["Libraries", "Library", "Modpacks"].contains($0) } }
    var isModpack: Bool { if case .thunderstore(let p) = origin { return p.isModpack }; return false }
}

@MainActor
final class ModBrowser: ObservableObject {
    enum Source: String, CaseIterable, Identifiable {
        case thunderstore, hollowKnight
        var id: String { rawValue }
        var title: String { self == .thunderstore ? "Thunderstore" : "Hollow Knight" }
    }

    let entry: LibraryEntry
    let game: ThunderstoreGame?
    let sources: [Source]
    @Published var source: Source
    @Published var text = ""
    @Published var order = Thunderstore.Order.popular
    @Published private(set) var items: [ModItem] = []
    @Published private(set) var loading = false
    @Published private(set) var more = false
    @Published private(set) var failure: String?
    private var page = 1
    private var generation = 0
    private var hk: [HollowKnightMod] = []
    private var hkAPI: HollowKnightMod?

    init(entry: LibraryEntry, thunderstore: ThunderstoreGame?, hollowKnight: Bool) {
        self.entry = entry
        game = thunderstore
        sources = (hollowKnight ? [Source.hollowKnight] : []) + (thunderstore != nil ? [.thunderstore] : [])
        source = sources.first ?? .thunderstore
    }

    var hasCatalog: Bool { !sources.isEmpty }

    func start() { if items.isEmpty, !loading, hasCatalog { reload() } }

    func reload() {
        guard hasCatalog else { return }
        generation += 1
        items = []; page = 1; more = false; failure = nil
        let gen = generation
        Task { await load(1, gen) }
    }

    func loadMore() {
        guard more, !loading else { return }
        let gen = generation
        Task { await load(page + 1, gen) }
    }

    /// The next sort, for the controller's Y.
    func cycleOrder() {
        let all = Thunderstore.Order.allCases
        order = all[((all.firstIndex(of: order) ?? 0) + 1) % all.count]
        reload()
    }

    private func load(_ next: Int, _ gen: Int) async {
        loading = true
        let query = text.trimmingCharacters(in: .whitespaces)
        do {
            switch source {
            case .thunderstore:
                guard let game else { break }
                let result = try await Thunderstore.search(game.community, text: query, order: order, page: next)
                guard gen == generation else { return }
                let new = result.packages.map { ModItem(origin: .thunderstore($0)) }
                items = next == 1 ? new : items + new.filter { n in !items.contains { $0.id == n.id } }
                page = next; more = result.more
            case .hollowKnight:
                if hk.isEmpty { (hk, hkAPI) = try await HollowKnightMods.load() }
                guard gen == generation else { return }
                let list = query.isEmpty ? hk : hk.filter {
                    $0.displayName.localizedCaseInsensitiveContains(query) || $0.description.localizedCaseInsensitiveContains(query)
                        || $0.tags.contains { $0.localizedCaseInsensitiveContains(query) }
                }
                items = list.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
                    .map { ModItem(origin: .hollowKnight($0)) }
                more = false
            }
            if items.isEmpty { failure = query.isEmpty ? "No mods yet." : "No mods match \u{201C}\(query)\u{201D}." }
        } catch {
            if gen == generation { failure = error.localizedDescription }
        }
        if gen == generation { loading = false }
    }

    func get(_ item: ModItem) {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        Task {
            switch item.origin {
            case .thunderstore(let package): await ModInstaller.shared.install(package, for: entry)
            case .hollowKnight(let mod): await ModInstaller.shared.install(mod, all: hk, api: hkAPI, for: entry)
            }
        }
    }

    func page(_ item: ModItem) -> URL? {
        guard case .thunderstore(let p) = item.origin, let game else { return nil }
        return URL(string: "https://thunderstore.io/c/\(game.community)/p/\(p.namespace)/\(p.name)/")
    }
}

// MARK: - Shared pieces

/// A mod's icon, or its initials on a colour picked from its name.
struct ModGlyph: View {
    let title: String
    var icon: URL? = nil
    var size: CGFloat = 56

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        ZStack {
            LinearGradient(colors: Self.colors(title), startPoint: .topLeading, endPoint: .bottomTrailing)
            Text(initials).font(.system(size: size * 0.36, weight: .bold, design: .rounded)).foregroundStyle(.white.opacity(0.95))
            if let icon { ModIconImage(url: icon, pixels: size * 3) }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay(shape.stroke(.white.opacity(0.14), lineWidth: 0.8))
    }

    private var initials: String {
        let words = title.split { !$0.isLetter && !$0.isNumber }.prefix(2)
        return words.compactMap(\.first).map { String($0).uppercased() }.joined()
    }

    /// Stable across launches (String.hashValue is not).
    static func colors(_ text: String) -> [Color] {
        let seed = text.unicodeScalars.reduce(7) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        let hue = Double(seed % 360) / 360
        return [Color(hue: hue, saturation: 0.55, brightness: 0.85),
                Color(hue: (hue + 0.08).truncatingRemainder(dividingBy: 1), saturation: 0.75, brightness: 0.45)]
    }

    /// A Thunderstore mod's icon from its id ("Ns-Name") and version.
    static func icon(_ mod: GameMod) -> URL? {
        guard let source = mod.source, source.hasPrefix("ts:"), let version = mod.version, !version.isEmpty else { return nil }
        return URL(string: "https://ccdn.thunderstore.io/live/repository/icons/\(source.dropFirst(3))-\(version).png")
    }
}

/// Mod icons, downloaded once and kept small: AsyncImage fetched each icon again
/// whenever its row came back on screen, at full size.
@MainActor
final class ModIconCache {
    static let shared = ModIconCache()
    private let cache = NSCache<NSURL, UIImage>()
    private var tasks: [URL: Task<UIImage?, Never>] = [:]
    private init() { cache.countLimit = 400 }

    func cached(_ url: URL) -> UIImage? { cache.object(forKey: url as NSURL) }

    func load(_ url: URL, pixels: CGFloat) async -> UIImage? {
        if let image = cached(url) { return image }
        if let task = tasks[url] { return await task.value }
        let task = Task<UIImage?, Never> {
            guard let (data, _) = try? await URLSession.shared.data(from: url), let image = UIImage(data: data) else { return nil }
            return await image.byPreparingThumbnail(ofSize: CGSize(width: pixels, height: pixels)) ?? image
        }
        tasks[url] = task
        let image = await task.value
        tasks[url] = nil
        if let image { cache.setObject(image, forKey: url as NSURL) }
        return image
    }
}

struct ModIconImage: View {
    let url: URL
    var pixels: CGFloat = 168
    @State private var image: UIImage?
    var body: some View {
        Group {
            if let image { Image(uiImage: image).resizable().scaledToFill().transition(.opacity) } else { Color.clear }
        }
        .task(id: url) {
            if let hit = ModIconCache.shared.cached(url) { image = hit; return }
            let loaded = await ModIconCache.shared.load(url, pixels: pixels)
            withAnimation(.easeOut(duration: 0.15)) { image = loaded }
        }
    }
}

/// Get, the fetch's progress, or Added.
struct ModGetButton: View {
    let status: String?
    let added: Bool
    var large = false
    let get: () -> Void

    var body: some View {
        Group {
            if let status {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(status).font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(maxWidth: large ? .infinity : 110)
                .padding(.vertical, large ? 12 : 6)
            } else if added {
                Label("Added", systemImage: "checkmark")
                    .font((large ? Font.body : .subheadline).weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: large ? .infinity : nil)
                    .padding(.horizontal, 14).padding(.vertical, large ? 12 : 6)
                    .background(Color.secondary.opacity(0.14), in: Capsule())
            } else {
                getButton
            }
        }
        .animation(.snappy, value: status)
        .animation(.snappy, value: added)
    }

    @ViewBuilder private var getButton: some View {
        let label = Text("Get").font((large ? Font.body : .subheadline).weight(.bold))
            .frame(maxWidth: large ? .infinity : nil)
            .padding(.horizontal, large ? 0 : 6)
            .padding(.vertical, large ? 4 : 0)
        if #available(iOS 26, *) {
            Button(action: get) { label }.buttonStyle(.glassProminent).buttonBorderShape(.capsule)
        } else {
            Button(action: get) { label }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
        }
    }
}

/// A source's name and symbol, as a small capsule over art.
struct ModSourceChip: View {
    let title: String
    let symbol: String
    var body: some View {
        Label(title, systemImage: symbol)
            .font(.caption2.weight(.bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(.ultraThinMaterial, in: Capsule())
            .environment(\.colorScheme, .dark)
    }
}

extension View {
    /// A content card: material over the tab's backdrop, with a hairline rim.
    func modCard(_ radius: CGFloat = 22) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(.regularMaterial, in: shape)
            .overlay(shape.stroke(Color.primary.opacity(0.07), lineWidth: 0.8))
    }
}

private struct ModSectionTitle: View {
    let title: String
    var subtitle: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.title3.weight(.bold))
            if let subtitle { Text(subtitle).font(.subheadline).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ModsBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        if colorScheme == .dark { AmbientGlassBackdrop() } else { Color(uiColor: .systemGroupedBackground).ignoresSafeArea() }
    }
}

// MARK: - The tab

struct ModsTabView: View {
    let search: String
    @ObservedObject private var mods = ModLibrary.shared

    var body: some View {
        let all = mods.games(search: search)
        let ready = all.filter(\.hasSource)
        let others = all.filter { !$0.hasSource }
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                header(all)
                if !mods.loaded {
                    HStack(spacing: 10) { ProgressView(); Text("Finding mods for your games…").foregroundStyle(.secondary) }
                        .frame(maxWidth: .infinity).padding(.vertical, 40)
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        ModSectionTitle(title: "Ready to mod", subtitle: "Mods from sources EmuPC trusts, in one tap.").padding(.horizontal, 20)
                        if ready.isEmpty {
                            emptyCard.padding(.horizontal, 20)
                        } else {
                            carousel(ready)
                        }
                    }
                    if !others.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            ModSectionTitle(title: "Add mods by hand", subtitle: "A .zip, .7z, .dll or folder you downloaded.")
                            byHand(others)
                        }
                        .padding(.horizontal, 20)
                    }
                    if let failure = mods.failure {
                        Text(failure).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 20)
                    }
                }
                safety.padding(.horizontal, 20)
            }
            .padding(.vertical, 16)
        }
        .background(ModsBackdrop())
        .task { await mods.load() }
    }

    private func header(_ all: [ModLibrary.Game]) -> some View {
        let added = all.reduce(0) { $0 + $1.mods.count }
        let on = all.reduce(0) { $0 + $1.on }
        let ready = all.filter(\.hasSource).count
        return VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Mods").font(.largeTitle.weight(.bold))
                Text("Find, add and switch mods for your games.").font(.subheadline).foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                stat("\(ready)", "Games ready", "gamecontroller.fill", .indigo)
                stat("\(added)", "Mods added", "puzzlepiece.extension.fill", .orange)
                stat("\(on)", "Turned on", "power", .green)
            }
        }
        .padding(.horizontal, 20)
    }

    private func stat(_ value: String, _ label: String, _ symbol: String, _ tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: symbol).font(.subheadline.weight(.semibold)).foregroundStyle(tint)
                .frame(width: 30, height: 30).background(tint.opacity(0.16), in: Circle())
            Text(value).font(.title2.weight(.bold)).monospacedDigit().contentTransition(.numericText())
            Text(label).font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .modCard(18)
    }

    private func carousel(_ games: [ModLibrary.Game]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 14) {
                ForEach(games) { game in
                    NavigationLink { GameModsBrowser(game: game) } label: { ModGameCard(game: game) }
                        .buttonStyle(.plain)
                        .containerRelativeFrame(.horizontal) { width, _ in min(width - 60, 420) }
                        .scrollTransition(.interactive, axis: .horizontal) { content, phase in
                            content.scaleEffect(phase.isIdentity ? 1 : 0.93).opacity(phase.isIdentity ? 1 : 0.75)
                        }
                }
            }
            .scrollTargetLayout()
        }
        .contentMargins(.horizontal, 20, for: .scrollContent)
        .scrollTargetBehavior(.viewAligned)
        .scrollClipDisabled()
    }

    private var emptyCard: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "sparkle.magnifyingglass").font(.title2).foregroundStyle(.tint)
            Text(search.isEmpty
                 ? "None of your games has mods on Thunderstore, the Hollow Knight list or Steam Workshop yet. You can still add a mod by hand below."
                 : "No game matches \u{201C}\(search)\u{201D}.")
                .font(.subheadline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .modCard()
    }

    private func byHand(_ games: [ModLibrary.Game]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(games.enumerated()), id: \.element.id) { i, game in
                NavigationLink { GameModsBrowser(game: game) } label: {
                    HStack(spacing: 14) {
                        LibraryArtwork(entry: game.entry)
                            .frame(width: 40, height: 54)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(game.entry.title).font(.body.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                            Text(game.mods.isEmpty ? "No mods yet" : "\(game.mods.count) added · \(game.on) on")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if i < games.count - 1 { Divider().padding(.leading, 68) }
            }
        }
        .modCard()
    }

    private var safety: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "checkmark.shield.fill").font(.title2).foregroundStyle(.green)
                .frame(width: 44, height: 44).background(Color.green.opacity(0.14), in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text("Only trusted sources").font(.headline)
                Text("EmuPC fetches mods only from Thunderstore, the Hollow Knight community's mod list and Steam Workshop. Adult and outdated mods are hidden, and Hollow Knight files are checked against the list's checksums. Mods are made by players: keep them out of online games with anti-cheat.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .modCard()
    }
}

/// A game ready to mod: its wide art, sources and how many mods are on.
private struct ModGameCard: View {
    let game: ModLibrary.Game
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        ZStack(alignment: .bottomLeading) {
            LibraryArtwork(entry: game.entry, backdrop: true)
            LinearGradient(colors: [.clear, .black.opacity(0.25), .black.opacity(0.85)], startPoint: .top, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    ForEach(game.sources, id: \.title) { ModSourceChip(title: $0.title, symbol: $0.symbol) }
                }
                Text(game.entry.title).font(.title2.weight(.bold)).foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.7)
                Text(game.mods.isEmpty ? "Browse mods" : "\(game.mods.count) added · \(game.on) on")
                    .font(.subheadline.weight(.medium)).foregroundStyle(.white.opacity(0.8))
            }
            .padding(16)
        }
        .overlay(alignment: .topTrailing) {
            if game.on > 0 {
                HStack(spacing: 5) {
                    Circle().fill(.green).frame(width: 7, height: 7)
                    Text("\(game.on) on").font(.caption.weight(.bold)).foregroundStyle(.white)
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())
                .environment(\.colorScheme, .dark)
                .padding(12)
            }
        }
        .frame(height: 210)
        .clipShape(shape)
        .overlay(shape.stroke(.white.opacity(0.12), lineWidth: 0.8))
        .shadow(color: .black.opacity(0.25), radius: 14, y: 8)
        .contentShape(shape)
    }
}

// MARK: - One game

struct GameModsBrowser: View {
    let game: ModLibrary.Game
    @StateObject private var browser: ModBrowser
    @ObservedObject private var installer = ModInstaller.shared
    @State private var added = Set<String>()
    @State private var detail: ModItem?
    @State private var askCode = false
    @State private var code = ""

    init(game: ModLibrary.Game) {
        self.game = game
        _browser = StateObject(wrappedValue: ModBrowser(entry: game.entry, thunderstore: game.thunderstore, hollowKnight: game.hollowKnight))
    }

    /// The first few non-library mods, as big cards, while the catalogue is unfiltered.
    private var featured: [ModItem] {
        guard browser.source == .thunderstore, browser.text.isEmpty, browser.order == .popular else { return [] }
        let picks = browser.items.filter { !$0.isLibrary }.prefix(6)
        return picks.count >= 3 ? Array(picks) : []
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                hero
                VStack(alignment: .leading, spacing: 12) {
                    ModSectionTitle(title: "Added", subtitle: "Turned-on mods load when the game starts.")
                    GameModsSection(entry: game.entry, card: true)
                }
                .padding(.horizontal, 20)
                if browser.hasCatalog { catalog }
                if game.workshop, let appID = game.entry.steamAppID, appID > 0, appID <= Int(UInt32.max) {
                    workshopLink(UInt32(appID)).padding(.horizontal, 20)
                }
            }
            .padding(.bottom, 30)
        }
        .background(ModsBackdrop())
        .navigationTitle(game.entry.title)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $detail) { item in
            ModDetailSheet(item: item, browser: browser, added: added.contains(item.id))
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .alert("Mods", isPresented: Binding(get: { installer.error != nil }, set: { if !$0 { installer.error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(installer.error ?? "") }
        .alert("Profile imported", isPresented: Binding(get: { installer.notice != nil }, set: { if !$0 { installer.notice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(installer.notice ?? "") }
        .alert("Import a profile code", isPresented: $askCode) {
            TextField("Profile code", text: $code).autocorrectionDisabled().textInputAutocapitalization(.never)
            Button("Import") {
                let text = code
                Task { await installer.importProfile(text, for: game.entry) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Paste the code your friend got from r2modman or the Thunderstore Mod Manager (Export profile as code). You get the same mods, versions and settings. It should be a code made for \(game.entry.title).")
        }
        .onAppear { refreshAdded(); browser.start() }
        .onChange(of: installer.revision) { refreshAdded() }
        .onChange(of: browser.order) { browser.reload() }
        .onChange(of: browser.source) { browser.text = ""; browser.reload() }
        .onChange(of: browser.text) {
            // The Hollow Knight list is local: filter as you type. Thunderstore searches on Return.
            if browser.source == .hollowKnight || browser.text.isEmpty { browser.reload() }
        }
    }

    private func refreshAdded() { added = Set(installer.installed(game.entry).keys) }

    private var hero: some View {
        let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        return ZStack(alignment: .bottomLeading) {
            LibraryArtwork(entry: game.entry, backdrop: true)
            LinearGradient(colors: [.clear, .black.opacity(0.85)], startPoint: .center, endPoint: .bottom)
            HStack(alignment: .bottom, spacing: 14) {
                LibraryArtwork(entry: game.entry)
                    .frame(width: 64, height: 86)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(.white.opacity(0.2), lineWidth: 0.8))
                    .shadow(color: .black.opacity(0.4), radius: 8, y: 4)
                VStack(alignment: .leading, spacing: 6) {
                    Text(game.entry.title).font(.title2.weight(.bold)).foregroundStyle(.white).lineLimit(2).minimumScaleFactor(0.7)
                    HStack(spacing: 6) {
                        ForEach(game.sources, id: \.title) { ModSourceChip(title: $0.title, symbol: $0.symbol) }
                        if game.sources.isEmpty { ModSourceChip(title: "By hand", symbol: "hand.raised.fill") }
                    }
                }
            }
            .padding(16)
        }
        .frame(height: 230)
        .clipShape(shape)
        .overlay(shape.stroke(.white.opacity(0.12), lineWidth: 0.8))
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }

    private func workshopLink(_ appID: UInt32) -> some View {
        NavigationLink {
            Form { SteamWorkshopSections(appID: appID, title: game.entry.title) }.navigationTitle("Steam Workshop")
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "square.stack.3d.up.fill").font(.title3).foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .background(LinearGradient(colors: [Color(red: 0.11, green: 0.16, blue: 0.27), Color(red: 0.2, green: 0.35, blue: 0.55)],
                                               startPoint: .topLeading, endPoint: .bottomTrailing),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Steam Workshop").font(.headline).foregroundStyle(.primary)
                    Text("Subscribe to items with your Steam account.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(14)
            .modCard()
        }
        .buttonStyle(.plain)
    }

    private var catalog: some View {
        let featured = featured
        let featuredIDs = Set(featured.map(\.id))
        let rest = browser.items.filter { !featuredIDs.contains($0.id) }
        return VStack(alignment: .leading, spacing: 14) {
            ModSectionTitle(title: "Get mods", subtitle: browser.source == .thunderstore
                            ? "From thunderstore.io. Get adds the mod and everything it needs."
                            : "From the Hollow Knight community's mod list. Every file is checksum-checked.")
                .padding(.horizontal, 20)
            if browser.sources.count > 1 {
                Picker("Source", selection: $browser.source) {
                    ForEach(browser.sources) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 20)
            }
            friendsCard.padding(.horizontal, 20)
            searchField.padding(.horizontal, 20)
            if browser.source == .thunderstore { sortChips }
            if !featured.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 12) {
                        ForEach(featured) { item in featuredCard(item) }
                    }
                    .scrollTargetLayout()
                }
                .contentMargins(.horizontal, 20, for: .scrollContent)
                .scrollTargetBehavior(.viewAligned)
                .scrollClipDisabled()
            }
            if !rest.isEmpty {
                LazyVStack(spacing: 0) {
                    ForEach(Array(rest.enumerated()), id: \.element.id) { i, item in
                        modRow(item)
                            // The next page as the list's end comes into view.
                            .onAppear { if item.id == browser.items.last?.id { browser.loadMore() } }
                        if i < rest.count - 1 { Divider().padding(.leading, 84) }
                    }
                }
                .modCard()
                .padding(.horizontal, 20)
            }
            Group {
                if browser.loading {
                    ProgressView().frame(maxWidth: .infinity).padding(.vertical, 12)
                } else if browser.more {
                    Button { browser.loadMore() } label: {
                        Text("Show More").font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered).buttonBorderShape(.capsule)
                } else if let failure = browser.failure {
                    Text(failure).font(.subheadline).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 8)
                }
            }
            .padding(.horizontal, 20)
        }
    }

    /// Import a friend's profile code, to have the same mods and play together.
    private var friendsCard: some View {
        let status = installer.working[ModInstaller.profileKey]
        return HStack(spacing: 14) {
            Image(systemName: "person.2.fill").font(.title3).foregroundStyle(.white)
                .frame(width: 48, height: 48)
                .background(LinearGradient(colors: [.indigo, .purple], startPoint: .topLeading, endPoint: .bottomTrailing),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text("Play with friends").font(.headline)
                Text(status ?? "Import a profile code to get the same mods.")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 8)
            if status != nil {
                ProgressView()
            } else {
                Button("Import") {
                    code = ""
                    askCode = true
                }
                .font(.subheadline.weight(.bold))
                .buttonStyle(.bordered).buttonBorderShape(.capsule)
            }
        }
        .padding(14)
        .modCard()
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search \(browser.source == .thunderstore ? browser.game?.name ?? "" : "Hollow Knight") mods", text: $browser.text)
                .submitLabel(.search).autocorrectionDisabled().textInputAutocapitalization(.never)
                .onSubmit { browser.reload() }
            if !browser.text.isEmpty {
                Button { browser.text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .modCard(16)
    }

    private var sortChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Thunderstore.Order.allCases) { order in
                    let on = browser.order == order
                    Button { browser.order = order } label: {
                        Text(order.title).font(.subheadline.weight(.semibold))
                            .foregroundStyle(on ? Color.white : Color.primary)
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .background(on ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.regularMaterial), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .contentMargins(.horizontal, 20, for: .scrollContent)
        .animation(.snappy, value: browser.order)
    }

    private func featuredCard(_ item: ModItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                ModGlyph(title: item.title, icon: item.icon, size: 64)
                Spacer()
                ModGetButton(status: installer.working[item.id], added: added.contains(item.id)) { browser.get(item) }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.headline).lineLimit(1)
                Text(item.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Text(item.summary).font(.subheadline).foregroundStyle(.secondary).lineLimit(3, reservesSpace: true)
            if let downloads = item.downloads {
                Label(downloads.formatted(.number.notation(.compactName)), systemImage: "arrow.down.circle")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(width: 270, alignment: .leading)
        .modCard(24)
        .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .onTapGesture { detail = item }
    }

    private func modRow(_ item: ModItem) -> some View {
        HStack(spacing: 14) {
            HStack(spacing: 14) {
                ModGlyph(title: item.title, icon: item.icon, size: 56)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title).font(.body.weight(.semibold)).lineLimit(1)
                    Text(item.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    HStack(spacing: 10) {
                        if let downloads = item.downloads {
                            Label(downloads.formatted(.number.notation(.compactName)), systemImage: "arrow.down.circle")
                        }
                        if let likes = item.likes, likes > 0 {
                            Label(likes.formatted(.number.notation(.compactName)), systemImage: "hand.thumbsup")
                        }
                        if let version = item.version { Text("v" + version) }
                        if item.isModpack { Text("Modpack") }
                    }
                    .font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                }
                Spacer(minLength: 4)
            }
            .contentShape(Rectangle())
            .onTapGesture { detail = item }
            ModGetButton(status: installer.working[item.id], added: added.contains(item.id)) { browser.get(item) }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
    }
}

/// A mod's page: its icon, numbers, description, tags and Get.
private struct ModDetailSheet: View {
    let item: ModItem
    @ObservedObject var browser: ModBrowser
    let added: Bool
    @ObservedObject private var installer = ModInstaller.shared
    @State private var isAdded = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .center, spacing: 16) {
                    ModGlyph(title: item.title, icon: item.icon, size: 92)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.title).font(.title2.weight(.bold)).lineLimit(2).minimumScaleFactor(0.7)
                        Text(item.author).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                ModGetButton(status: installer.working[item.id], added: isAdded, large: true) { browser.get(item) }
                HStack(spacing: 0) {
                    if let downloads = item.downloads { fact(downloads.formatted(.number.notation(.compactName)), "Downloads") }
                    if let likes = item.likes { fact(likes.formatted(.number.notation(.compactName)), "Likes") }
                    if let updated = item.updated { fact(updated.formatted(.relative(presentation: .named)), "Updated") }
                    if let version = item.version { fact(version, "Version") }
                }
                .padding(.vertical, 12)
                .modCard(18)
                Text(item.summary.isEmpty ? "No description." : item.summary).font(.body)
                if !item.tags.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(item.tags, id: \.self) { tag in
                                Text(tag).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                    .padding(.horizontal, 10).padding(.vertical, 5)
                                    .background(Color.secondary.opacity(0.14), in: Capsule())
                            }
                        }
                    }
                }
                Label(item.isModpack
                      ? "A modpack: Get adds every mod in it."
                      : "Get adds this mod and anything it needs, such as BepInEx. You can turn it off or remove it later.",
                      systemImage: "info.circle")
                    .font(.footnote).foregroundStyle(.secondary)
                if let url = browser.page(item) {
                    Link(destination: url) { Label("View on Thunderstore", systemImage: "safari") }
                        .font(.subheadline.weight(.semibold))
                }
            }
            .padding(22)
        }
        .onAppear { isAdded = added }
        .onChange(of: installer.revision) { isAdded = installer.installed(browser.entry).keys.contains(item.id) }
    }

    private func fact(_ value: String, _ label: String) -> some View {
        VStack(spacing: 3) {
            Text(value).font(.headline).lineLimit(1).minimumScaleFactor(0.7)
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}
