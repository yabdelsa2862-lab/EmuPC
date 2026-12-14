// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 EmuPC contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import SwiftUI
import WebKit

// The library's Amazon Games section, a game's download sheet, its Game details
// section, Settings › Amazon Games and the sign-in sheet (docs/AMAZON.md).

/// One game in the section: owned, installed by EmuPC, or both.
struct AmazonItem: Identifiable {
    let id: String
    var title: String
    var cover: URL?
    var owned: AmazonOwnedGame?
    var installed: AmazonInstalledGame?
}

enum AmazonGamesRules {
    /// Installed games and the account's other games, by title, filtered by the search.
    @MainActor static func items(_ amazon: AmazonLibrary, search: String) -> [AmazonItem] {
        var items: [String: AmazonItem] = [:]
        for game in amazon.owned {
            items[game.productID] = AmazonItem(id: game.productID, title: game.title, cover: game.cover, owned: game)
        }
        for (id, record) in amazon.installed {
            items[id, default: AmazonItem(id: id, title: record.title)].installed = record
        }
        let query = search.trimmingCharacters(in: .whitespaces)
        return items.values
            .filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
}

extension LibraryModel {
    /// An installed Amazon game's library entry; a game without one gets a new entry,
    /// saved when its details page closes.
    func amazonEntry(_ game: AmazonInstalledGame) -> LibraryEntry {
        if var entry = entries.first(where: { $0.amazonProductID == game.productID }) {
            entry.relativePath = game.programPath
            return entry
        }
        var entry = LibraryEntry(title: game.title, relativePath: game.programPath, bits: 0)
        entry.amazonProductID = game.productID
        entry.arguments = game.arguments
        entry.workingDirectory = game.workingWindowsPath
        entry.folderBytes = game.installBytes
        return entry
    }
}

// MARK: - Library section

struct AmazonGamesSection: View {
    let search: String
    var layout = "cards"
    var width: CGFloat = 390
    let open: (LibraryEntry) -> Void
    @ObservedObject private var amazon = AmazonLibrary.shared
    @ObservedObject private var library = LibraryModel.shared
    @AppStorage("madeiraLibraryHideAmazon") private var hidden = false
    @AppStorage("madeiraAmazonShowUninstalled") private var showUninstalled = true
    var inGrid = false
    @ObservedObject private var sheets = LibraryStoreSheets.shared

    var body: some View {
        let items = AmazonGamesRules.items(amazon, search: search)
        let mine = items.filter { $0.installed != nil || amazon.downloads[$0.id] != nil }
        let others = items.filter { $0.installed == nil && amazon.downloads[$0.id] == nil }
        let collapsible = SteamGamesSection.collapsible
        VStack(alignment: .leading, spacing: 14) {
            LibrarySectionHeader(title: "Amazon Games", count: mine.count, collapsed: collapsible ? $hidden : nil) {
                if amazon.refreshing { ProgressView().accessibilityLabel("Refreshing Amazon Games library") }
            }
            if !(hidden && collapsible) {
                if !amazon.signedIn {
                    StoreSignInCard(title: "Sign in to Amazon Games",
                                    detail: "See your Amazon Games and Prime Gaming games here and install them without leaving EmuPC.") {
                        sheets.amazonSignIn = true
                    }
                }
                if !mine.isEmpty {
                    LibraryCells(items: mine, layout: layout, width: width) { item, list, dense in cell(item, list: list, dense: dense) }
                } else if amazon.signedIn && !amazon.refreshing && others.isEmpty && search.isEmpty {
                    Text(amazon.libraryUpdated == nil ? "Pull down to load your Amazon Games library."
                         : "No games were found in this Amazon Games library.").foregroundStyle(.secondary)
                }
                if amazon.signedIn && !others.isEmpty {
                    Button {
                        withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .easeInOut(duration: 0.2)) { showUninstalled.toggle() }
                    } label: {
                        HStack {
                            Text("Not installed").font(.headline)
                            Text("\(others.count)").font(.subheadline).foregroundStyle(.secondary)
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                                .rotationEffect(.degrees(showUninstalled ? 90 : 0)).foregroundStyle(.secondary)
                        }.contentShape(Rectangle()).frame(minHeight: 44)
                    }.buttonStyle(.plain)
                        .accessibilityValue(showUninstalled ? "Shown" : "Hidden")
                    if showUninstalled {
                        LibraryCells(items: others, layout: layout, width: width) { item, list, dense in cell(item, list: list, dense: dense) }
                    }
                }
            }
        }
        .modifier(AmazonSheets(open: open, attached: !inGrid))
    }

    private func cell(_ item: AmazonItem, list: Bool, dense: Bool) -> some View {
        Button {
            if let installed = item.installed, amazon.downloads[item.id] == nil {
                open(library.amazonEntry(installed))
            } else {
                sheets.amazonGame = .init(id: item.id)
            }
        } label: { AmazonGameCell(item: item, list: list, dense: dense) }
            .libraryCardButtonStyle(grid: !list)
    }
}

/// The section's library start, reconcile after every session, sheets and error alert (as EpicSheets).
struct AmazonSheets: ViewModifier {
    let open: (LibraryEntry) -> Void
    var attached = true
    @ObservedObject private var amazon = AmazonLibrary.shared
    @ObservedObject private var sheets = LibraryStoreSheets.shared
    @Environment(\.scenePhase) private var scenePhase

    @ViewBuilder func body(content: Content) -> some View {
        if attached {
            content
                .onAppear { if AmazonLibrary.enabled { amazon.start(); amazon.reconcileSession() } }
                .onChange(of: scenePhase) { _, phase in if phase == .active && AmazonLibrary.enabled { amazon.reconcileSession() } }
                .sheet(item: $sheets.amazonGame) { selection in
                    AmazonGameSheet(productID: selection.id) { entry in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { open(entry) }
                    }
                }
                .sheet(isPresented: $sheets.amazonSignIn) { AmazonSignInView() }
                .alert("Amazon Games", isPresented: Binding(get: { amazon.error != nil }, set: { if !$0 { amazon.error = nil } })) {
                    Button("OK", role: .cancel) { amazon.error = nil }
                } message: { Text(amazon.error ?? "") }
        } else {
            content
        }
    }
}

/// A signed-out store section's invitation to sign in.
struct StoreSignInCard: View {
    let title: String
    let detail: String
    var signIn: () -> Void
    var body: some View {
        Button(action: signIn) {
            HStack(spacing: 14) {
                Image(systemName: "person.crop.circle.badge.plus").font(.system(size: 30)).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }.padding(14)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }.buttonStyle(.plain)
    }
}

/// A game's artwork: the library entry's cover once installed, else Amazon's.
struct AmazonGameArtwork: View {
    let item: AmazonItem
    @ObservedObject private var library = LibraryModel.shared
    var body: some View {
        if let entry = library.entries.first(where: { $0.amazonProductID == item.id }), entry.coverFile != nil {
            LibraryArtwork(entry: entry)
        } else {
            GeometryReader { geometry in
                ZStack {
                    Color(uiColor: .secondarySystemFill)
                    Image(systemName: "gamecontroller.fill").font(.largeTitle).foregroundStyle(.secondary)
                    AsyncImage(url: item.cover) { image in
                        image.resizable().scaledToFill().frame(width: geometry.size.width, height: geometry.size.height).clipped()
                    } placeholder: { Color.clear }
                }.frame(width: geometry.size.width, height: geometry.size.height).clipped()
            }.accessibilityHidden(true)
        }
    }
}

struct AmazonGameCell: View {
    let item: AmazonItem
    var list = false
    var dense = false
    @ObservedObject private var amazon = AmazonLibrary.shared
    @ObservedObject private var library = LibraryModel.shared

    var body: some View {
        let download = amazon.downloads[item.id]
        let entry = library.entries.first { $0.amazonProductID == item.id }
        Group {
            if list && dense {
                HStack(spacing: 10) {
                    AmazonGameArtwork(item: item).frame(width: 28, height: 42).clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Spacer(minLength: 6)
                    pills(download, entry).fixedSize()
                }.padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else if list {
                HStack(spacing: 14) {
                    AmazonGameArtwork(item: item).frame(width: 48, height: 72)
                        .overlay { overlay(download) }.clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    VStack(alignment: .leading, spacing: 8) {
                        Text(item.title).font(.headline).lineLimit(2)
                        if let download { EpicDownloadStatus(download: download) } else { pills(nil, entry) }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }.padding(10).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    AmazonGameArtwork(item: item).aspectRatio(2.0 / 3.0, contentMode: .fit)
                        .overlay { overlay(download) }
                        .overlay { if item.installed == nil && download == nil { notDownloaded } }
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                    pills(download, entry)
                }.padding(4)
            }
        }
        .foregroundStyle(.primary)
        .accessibilityElement(children: .combine)
        .task(id: entry?.id, priority: .utility) { if let id = entry?.id { await library.refreshMetadata(id) } }
    }

    @ViewBuilder private func pills(_ download: AmazonLibrary.Download?, _ entry: LibraryEntry?) -> some View {
        if let download {
            badge(state(download))
        } else if item.installed != nil, let entry {
            LibraryBadges(entry: entry, note: amazon.updateAvailable(item.id) ? "Update" : nil).foregroundStyle(.secondary)
        } else if item.installed == nil {
            badge("Not installed")
        }
    }

    private func state(_ download: AmazonLibrary.Download) -> String {
        switch download.state {
        case .queued: return "Waiting"
        case .active: return download.progress.phase == .verifying ? "Checking files" : "Downloading \(Int(download.progress.fraction * 100))%"
        case .paused: return "Paused"
        case .failed: return "Download failed"
        }
    }

    private func badge(_ text: String) -> some View {
        Text(text).font(.caption2.weight(.medium)).lineLimit(1)
            .padding(.horizontal, 5).padding(.vertical, 4)
            .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .foregroundStyle(.secondary)
    }

    private var notDownloaded: some View {
        ZStack {
            Color.black.opacity(0.4)
            Image(systemName: "icloud.and.arrow.down").font(.largeTitle.weight(.medium)).foregroundStyle(.white.opacity(0.5))
        }
    }

    @ViewBuilder private func overlay(_ download: AmazonLibrary.Download?) -> some View {
        if let download {
            ZStack {
                Color.black.opacity(0.45)
                switch download.state {
                case .active: ProgressView(value: download.progress.fraction).progressViewStyle(.circular).tint(.white)
                case .queued: Image(systemName: "clock").font(.title2).foregroundStyle(.white)
                case .paused: Image(systemName: "pause.circle.fill").font(.title).foregroundStyle(.white)
                case .failed: Image(systemName: "exclamationmark.triangle.fill").font(.title2).foregroundStyle(.yellow)
                }
            }
        }
    }
}

// MARK: - Download sheet

struct AmazonGameSheet: View {
    let productID: String
    var open: (LibraryEntry) -> Void
    @ObservedObject private var amazon = AmazonLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var freeSpace: Int64?
    @State private var confirmCancel = false

    var body: some View {
        let item = AmazonGamesRules.items(amazon, search: "").first { $0.id == productID }
        NavigationStack {
            Form {
                if let item {
                    Section {
                        HStack(spacing: 20) {
                            AmazonGameArtwork(item: item).frame(width: 120, height: 180).clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            VStack(alignment: .leading, spacing: 12) {
                                Text(item.title).font(.title2.bold())
                                primaryAction(item)
                            }
                        }.padding(.vertical, 24)
                    }
                    if let download = amazon.downloads[productID] {
                        Section("Download") {
                            EpicDownloadStatus(download: download)
                            Button("Cancel download", role: .destructive) { confirmCancel = true }
                            if case .failed = download.state {
                                Text("Finished files are kept. Try again to continue where it stopped.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Section {
                        if let freeSpace { LabeledContent("Free space on this device", value: ByteCountFormatter.string(fromByteCount: freeSpace, countStyle: .file)) }
                        Text("Games download directly from Amazon with your account into C:\\Amazon Games\\Library. On iOS 26 and later the download continues in the background, with its progress shown by iOS. On earlier iOS, keep EmuPC open while it downloads. A download also pauses while a game is running.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    ContentUnavailableView("Game unavailable", systemImage: "questionmark.square.dashed",
                                           description: Text("Refresh your Amazon Games library and try again."))
                }
            }
            .navigationTitle("Amazon Games").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task(id: amazon.downloads[productID]?.state) {
                freeSpace = EpicDownloader.freeSpace(at: URL.documentsDirectory)
            }
            .confirmationDialog(amazon.installed[productID] == nil ? "Cancel this download? Downloaded files are deleted." : "Stop this download?",
                                isPresented: $confirmCancel, titleVisibility: .visible) {
                Button("Cancel download", role: .destructive) { amazon.cancel(productID) }
                Button("Keep downloading", role: .cancel) {}
            }
        }
    }

    @ViewBuilder private func primaryAction(_ item: AmazonItem) -> some View {
        if let download = amazon.downloads[productID] {
            switch download.state {
            case .active, .queued:
                Button { amazon.pause(productID) } label: { steamActionLabel("Pause", symbol: "pause.fill") }.buttonStyle(.bordered)
            case .paused:
                Button { amazon.install(productID) } label: { steamActionLabel("Resume", symbol: "arrow.down.circle.fill") }.buttonStyle(.borderedProminent)
            case .failed:
                Button { amazon.install(productID) } label: { steamActionLabel("Try again", symbol: "arrow.clockwise") }.buttonStyle(.borderedProminent)
            }
        } else if let installed = item.installed {
            Button {
                let entry = LibraryModel.shared.amazonEntry(installed)
                dismiss(); open(entry)
            } label: {
                HStack(spacing: 10) { Image(systemName: "play.fill"); Text("Open").fontWeight(.semibold) }.frame(minWidth: 100, minHeight: 30)
            }.buttonStyle(.borderedProminent)
        } else if item.owned != nil {
            Button { amazon.install(productID) } label: {
                steamActionLabel(amazon.hasPartialDownload(productID) ? "Resume download" : "Install", symbol: "arrow.down.circle.fill")
            }.buttonStyle(.borderedProminent).disabled(!amazon.signedIn)
        }
    }
}

// MARK: - Game details

/// The Amazon Games section of an Amazon game's Game details page.
struct AmazonEntrySection: View {
    @Binding var entry: LibraryEntry
    var uninstalled: () -> Void
    @ObservedObject private var amazon = AmazonLibrary.shared
    @State private var confirmUninstall = false

    var body: some View {
        let id = entry.amazonProductID ?? ""
        let record = amazon.installed[id]
        let download = amazon.downloads[id]
        Section {
            if !amazon.signedIn {
                Text("Sign in to Amazon Games in Settings › Amazon Games to update this game.")
                    .font(.caption).foregroundStyle(.orange)
            }
            if let download {
                EpicDownloadStatus(download: download)
                switch download.state {
                case .active, .queued: Button("Pause download") { amazon.pause(id) }
                case .paused, .failed: Button("Resume download") { amazon.install(id) }
                }
            } else if amazon.updateAvailable(id) {
                Button { amazon.install(id) } label: { Label("Update available — download", systemImage: "arrow.down.circle") }
                    .disabled(!amazon.signedIn)
            }
            if download == nil, record != nil {
                Button { amazon.repair(id) } label: { Label("Repair installed files", systemImage: "arrow.triangle.2.circlepath") }
                    .disabled(!amazon.signedIn)
                Text("Checks every installed file against Amazon's current build and downloads what is missing or changed.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let record, !record.version.isEmpty {
                LabeledContent("Version", value: String(record.version.prefix(18)))
            }
            if record != nil, download == nil {
                Button("Uninstall", role: .destructive) { confirmUninstall = true }
            }
        } header: {
            Text("Amazon Games")
        } footer: {
            Text("The game starts its own program in Wine, as the Amazon Games app starts it, with the Amazon Games SDK that some games use to check your entitlement. EmuPC downloads that SDK from Amazon the first time a game starts. There is no Amazon launcher in EmuPC.")
        }
        .confirmationDialog("Uninstall \(entry.title)? Its downloaded files are deleted from this device. Saves stored elsewhere are kept.",
                            isPresented: $confirmUninstall, titleVisibility: .visible) {
            Button("Uninstall", role: .destructive) {
                amazon.uninstall(id)
                uninstalled()
            }
        }
    }
}

// MARK: - Settings

struct AmazonSettingsSection: View {
    let open: (SettingsSheet) -> Void
    @ObservedObject private var amazon = AmazonLibrary.shared
    @State private var confirmSignOut = false

    var body: some View {
        Section {
            if amazon.signedIn {
                LabeledContent("Signed in as", value: amazon.accountName ?? "Amazon account")
                Button("Sign out of Amazon Games", role: .destructive) { confirmSignOut = true }
            } else {
                Button { open(.amazonSignIn) } label: { Label("Sign in to Amazon Games", systemImage: "person.crop.circle.badge.plus") }
            }
        } header: {
            Text("Amazon Games")
        } footer: {
            Text("EmuPC registers as a device on your Amazon account, as the Amazon Games app does, and keeps its sign-in token in this device's Keychain. Signing out removes the device and the token; installed games stay.")
        }
        .onAppear { amazon.start() }
        .confirmationDialog("Sign out of Amazon Games?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) { amazon.signOut() }
        }
    }
}

// MARK: - Sign-in

/// Amazon's own login page in a web view. When the login finishes Amazon redirects
/// to amazon.com with a one-use code; EmuPC takes it from that address and
/// registers this device.
struct AmazonSignInView: View {
    @ObservedObject private var amazon = AmazonLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var login = AmazonAPI.newLogin()
    @State private var busy = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Group {
                if amazon.signedIn {
                    Form {
                        LabeledContent("Signed in as", value: amazon.accountName ?? "Amazon account")
                        Button("Sign out", role: .destructive) { amazon.signOut() }
                    }
                } else {
                    AmazonLoginWebView(url: login.url) { code in submit(code) }
                        .id(login.url)
                        .ignoresSafeArea(edges: .bottom)
                        .overlay {
                            if busy {
                                ProgressView("Signing in…").padding(20)
                                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                        }
                }
            }
            .navigationTitle("Amazon Games").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                if !amazon.signedIn {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Reload", systemImage: "arrow.clockwise") { login = AmazonAPI.newLogin() }
                    }
                }
            }
            .alert("Amazon Games", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK", role: .cancel) { failure = nil; login = AmazonAPI.newLogin() }
            } message: { Text(failure ?? "") }
        }
    }

    private func submit(_ code: String) {
        guard !busy else { return }
        busy = true
        let current = login
        Task {
            do {
                try await amazon.signIn(code: code, login: current)
                busy = false
                dismiss()
            } catch {
                busy = false
                failure = error.localizedDescription
            }
        }
    }
}

/// WKWebView with Amazon's login page, in a private (non-persistent) data store. The
/// redirect that carries the code is stopped before it loads amazon.com.
struct AmazonLoginWebView: UIViewRepresentable {
    let url: URL
    var onCode: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.load(URLRequest(url: url))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) { context.coordinator.onCode = onCode }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var onCode: (String) -> Void
        var delivered = false
        init(onCode: @escaping (String) -> Void) { self.onCode = onCode }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            if let code = AmazonAPI.authorizationCode(in: navigationAction.request.url) {
                decisionHandler(.cancel)
                guard !delivered else { return }
                delivered = true
                onCode(code)
                return
            }
            decisionHandler(.allow)
        }

        /// Links that open a new window load in this one.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
            return nil
        }
    }
}
