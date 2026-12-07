// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 EmuPC contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import CryptoKit
import Foundation
import UIKit

// The Amazon Games (Prime Gaming) account's games and their downloads (docs/AMAZON.md).
//
// Amazon decides ownership: the list is the account's entitlements, and a build is
// only served for an entitlement. Games download unmodified from Amazon into
// C:\Amazon Games\Library\<title> and start as their own program in Wine, from the
// command in the build's fuel.json, with the environment the Amazon Games app gives
// a game (FUEL_DIR, AMAZON_GAMES_SDK_PATH and the entitlement), as Nile does. The
// Fuel SDK those variables point to is the Amazon Games app's own, downloaded from
// Amazon on the device the first time a game starts. There is no Amazon launcher in
// the prefix. `env.MADEIRA_AMAZON = 0` turns the whole thing off.
// Log tags: [amazon-library], [amazon-download], [amazon-launch] (product ids,
// counts and short reason codes; never account data).

/// A game the account is entitled to.
struct AmazonOwnedGame: Codable, Identifiable, Hashable, Sendable {
    var productID: String
    var entitlementID: String
    var title: String
    var sku: String
    var cover: URL?
    var wide: URL?
    var id: String { productID }
}

/// A game EmuPC installed: where, which build and how it starts.
struct AmazonInstalledGame: Codable, Sendable {
    var productID: String
    var entitlementID: String
    var title: String
    var sku: String
    /// The install folder, relative to drive_c ("Amazon Games/Library/Some Game").
    var folder: String
    var version: String
    /// fuel.json's Main.Command, relative to the install folder, with "/" separators.
    var launchExe: String
    /// fuel.json's Main.Args, as one command line.
    var arguments: String
    /// fuel.json's Main.WorkingSubdirOverride, "/" separators; nil = the install folder.
    var workingSubdir: String?
    var installBytes: Int64
    var programPath: String { folder + "/" + launchExe }
    /// The working folder Nile uses: the install folder, or fuel.json's override in it.
    var workingWindowsPath: String {
        "C:\\" + ((workingSubdir.map { folder + "/" + $0 } ?? folder).replacingOccurrences(of: "/", with: "\\"))
    }
}

@MainActor final class AmazonLibrary: ObservableObject {
    static let shared = AmazonLibrary()

    /// Off with `env.MADEIRA_AMAZON = 0`.
    static var enabled: Bool { SteamSignIn.flag("MADEIRA_AMAZON", default: true) }

    @Published private(set) var signedIn = false
    @Published private(set) var accountName: String?
    @Published private(set) var owned: [AmazonOwnedGame] = []
    @Published private(set) var installed: [String: AmazonInstalledGame] = [:]
    /// The live build version of each owned product (update checks).
    @Published private(set) var liveVersions: [String: String] = [:]
    @Published private(set) var refreshing = false
    @Published private(set) var libraryUpdated: Date?
    @Published var error: String?

    typealias Download = EpicLibrary.Download
    @Published private(set) var downloads: [String: Download] = [:]
    private var queue: [String] = []
    private var active: (id: String, task: Task<Void, Never>)?
    private var inSession = false
    private var resumeAfterSession = Set<String>()
    private var resumeAfterBackground = Set<String>()
    private var started = false
    private var timer: Timer?
    private lazy var background = SteamDownloadBackground(source: "Amazon Games", suffix: "amazon")
    private let api = AmazonAPI.shared
    private let downloader = AmazonDownloader()

    private init() { loadInstalled() }

    var hasActiveDownload: Bool { downloads.values.contains { $0.state == .active || $0.state == .queued } }
    func game(_ id: String) -> AmazonOwnedGame? { owned.first { $0.productID == id } }

    // MARK: Files

    static var drive: URL { LibraryModel.drive }
    static let installRoot = "Amazon Games/Library"
    /// The Amazon Games app's Fuel SDK, under drive_c (fetched from Amazon on first use).
    static let sdkRoot = "madeira-amazon/SDK"
    private static var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Madeira", isDirectory: true)
    }
    private static var cacheURL: URL { support.appendingPathComponent("amazon-library.json") }
    private static var installedURL: URL { support.appendingPathComponent("amazon-installed.json") }
    private static func manifestURL(_ id: String) -> URL {
        support.appendingPathComponent("amazon-manifests", isDirectory: true).appendingPathComponent(EpicLibrary.safeName(id) + ".proto")
    }
    private static func journalURL(_ id: String) -> URL {
        support.appendingPathComponent("amazon-downloads", isDirectory: true).appendingPathComponent(EpicLibrary.safeName(id) + ".journal")
    }
    private struct Cache: Codable { var version: Int; var updated: Date; var account: String; var games: [AmazonOwnedGame] }
    private static func accountKey(_ id: String) -> String {
        SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Lifecycle

    /// Called when the library shows the Amazon section; once per app run.
    func start() {
        guard Self.enabled, !started else { return }
        started = true
        background.attach(active: { [weak self] in self?.hasActiveDownload == true },
                          pause: { [weak self] in self?.pauseForBackground() },
                          resume: { [weak self] in self?.resumeFromBackground(); self?.reconcileSession() })
        Task {
            let account = await api.account()
            signedIn = account != nil
            accountName = account?.name
            if let account { loadCache(account: account.id) }
            AmazonLog.event("[amazon-library] start signed-in=\(signedIn ? 1 : 0) cached=\(owned.count) installed=\(installed.count)")
            if signedIn, Date().timeIntervalSince(libraryUpdated ?? .distantPast) > 6 * 3600 {
                await refreshLibrary(interactive: false)
            }
        }
    }

    private func loadCache(account: String) {
        guard let data = try? Data(contentsOf: Self.cacheURL), data.count <= 32 << 20,
              let cache = try? JSONDecoder().decode(Cache.self, from: data), cache.version == 1,
              cache.account == Self.accountKey(account) else { return }
        owned = cache.games; libraryUpdated = cache.updated
    }

    private func writeCache(account: String) {
        guard let updated = libraryUpdated else { return }
        try? FileManager.default.createDirectory(at: Self.support, withIntermediateDirectories: true)
        try? JSONEncoder().encode(Cache(version: 1, updated: updated, account: Self.accountKey(account), games: owned))
            .write(to: Self.cacheURL, options: .atomic)
    }

    private func loadInstalled() {
        guard let data = try? Data(contentsOf: Self.installedURL),
              let records = try? JSONDecoder().decode([String: AmazonInstalledGame].self, from: data) else { return }
        // A record whose program is gone (the folder was deleted in Files) is dropped.
        installed = records.filter { FileManager.default.fileExists(atPath: Self.drive.appendingPathComponent($0.value.programPath).path) }
    }

    private func writeInstalled() {
        try? FileManager.default.createDirectory(at: Self.support, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(installed).write(to: Self.installedURL, options: .atomic)
    }

    // MARK: Account

    /// The code from Amazon's login page (AmazonSignInView), for the login it started.
    func signIn(code: String, login: AmazonLogin) async throws {
        let session = try await api.signIn(code: code, login: login)
        signedIn = true
        accountName = session.name.isEmpty ? nil : session.name
        owned = []; libraryUpdated = nil
        await refreshLibrary(interactive: true)
    }

    /// Deregisters this device and removes the tokens and the cached list. Installed
    /// games stay; they need a sign-in again to update.
    func signOut() {
        for id in Array(downloads.keys) { pause(id) }
        Task { await api.signOut() }
        try? FileManager.default.removeItem(at: Self.cacheURL)
        signedIn = false; accountName = nil; owned = []; libraryUpdated = nil; liveVersions = [:]
    }

    private func handle(_ error: Error, context: String, report: Bool) {
        if case AmazonAPIError.signedOut = error { signedIn = false; accountName = nil }
        let reason = (error as? AmazonAPIError)?.reason ?? (error as? URLError).map { "url-\($0.code.rawValue)" } ?? String(describing: type(of: error))
        AmazonLog.event("[amazon-library] \(context) failed reason=\(reason)")
        if report { self.error = error.localizedDescription }
    }

    // MARK: Library

    func refreshLibrary(interactive: Bool = true) async {
        guard Self.enabled, signedIn, !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            let entitlements = try await api.entitlements()
            owned = entitlements.map {
                AmazonOwnedGame(productID: $0.productID, entitlementID: $0.entitlementID, title: $0.title, sku: $0.sku, cover: $0.cover, wide: $0.wide)
            }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            libraryUpdated = Date()
            if let account = await api.account() { writeCache(account: account.id); accountName = account.name.isEmpty ? nil : account.name }
            AmazonLog.event("[amazon-library] owned games=\(owned.count)")
            if !installed.isEmpty, let versions = try? await api.liveVersions(productIDs: Array(installed.keys)) {
                liveVersions = versions
            }
        } catch {
            handle(error, context: "library", report: interactive)
        }
    }

    func updateAvailable(_ id: String) -> Bool {
        guard let record = installed[id], let live = liveVersions[id], !live.isEmpty, !record.version.isEmpty else { return false }
        return live != record.version
    }

    func hasPartialDownload(_ id: String) -> Bool { FileManager.default.fileExists(atPath: Self.journalURL(id).path) }

    // MARK: Downloads

    func install(_ id: String) { enqueue(id, kind: installed[id] == nil ? .install : .update) }
    func repair(_ id: String) { enqueue(id, kind: .repair) }

    private func enqueue(_ id: String, kind: Download.Kind) {
        guard Self.enabled else { return }
        guard signedIn else { error = "Sign in to Amazon Games to download games."; return }
        if active?.id == id || queue.contains(id) { return }
        if inSession { resumeAfterSession.insert(id); downloads[id] = Download(kind: kind, state: .paused); return }
        var item = downloads[id] ?? Download(kind: kind, state: .queued)
        item.state = .queued
        downloads[id] = item
        queue.append(id)
        startTimer()
        pump()
    }

    func pause(_ id: String) {
        if let current = active, current.id == id {
            current.task.cancel()
        } else if let index = queue.firstIndex(of: id) {
            queue.remove(at: index)
            downloads[id]?.state = .paused
        }
        resumeAfterSession.remove(id)
    }

    /// Stops a download. A first install also loses its partial files.
    func cancel(_ id: String) {
        let running = active?.id == id ? active?.task : nil
        let firstInstall = installed[id] == nil
        pause(id)
        downloads[id] = nil
        guard firstInstall, let game = game(id) else { return }
        let folder = Self.drive.appendingPathComponent(Self.installRoot).appendingPathComponent(EpicLibrary.safeName(game.title))
        Task {
            await running?.value
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: Self.journalURL(id))
            AmazonLog.event("[amazon-download] cancelled id=\(id) partial-files-removed=1")
        }
    }

    /// Deletes the game's files and its library entry.
    func uninstall(_ id: String) {
        guard let record = installed[id], !inSession else { return }
        pause(id); downloads[id] = nil
        installed[id] = nil
        writeInstalled()
        LibraryModel.shared.removeAmazon(productID: id)
        let folder = Self.drive.appendingPathComponent(record.folder, isDirectory: true)
        let manifest = Self.manifestURL(id), journal = Self.journalURL(id)
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: manifest)
            try? FileManager.default.removeItem(at: journal)
        }
        AmazonLog.event("[amazon-download] uninstalled id=\(id)")
    }

    private func pump() {
        guard active == nil, !inSession, !queue.isEmpty else { return }
        let id = queue.removeFirst()
        downloads[id]?.state = .active
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.run(id)
        }
        active = (id, task)
        background.downloadStarted(appID: 0, name: game(id)?.title ?? installed[id]?.title ?? "Amazon game")
    }

    private func run(_ id: String) async {
        let kind = downloads[id]?.kind ?? .install
        var outcome = SteamDownloadBackground.Outcome.paused
        do {
            guard let game = game(id) ?? installed[id].map({
                AmazonOwnedGame(productID: $0.productID, entitlementID: $0.entitlementID, title: $0.title, sku: $0.sku)
            }) else { throw AmazonAPIError.invalid("unknown-game") }
            let (base, version, cookie) = try await api.gameDownload(entitlementID: game.entitlementID)
            let (manifest, data) = try await api.manifest(base: base, cookie: cookie)
            let record = installed[id]
            let folder = record?.folder ?? (Self.installRoot + "/" + EpicLibrary.safeName(game.title))
            let previousData = try? Data(contentsOf: Self.manifestURL(id))
            let previous: AmazonManifest? = kind == .repair ? nil
                : await Task.detached(priority: .utility) { previousData.flatMap { try? AmazonManifest.parse($0) } }.value
            AmazonLog.event("[amazon-download] start id=\(id) kind=\(kind.rawValue) files=\(manifest.files.count)")
            let folderURL = Self.drive.appendingPathComponent(folder, isDirectory: true)
            let result = try await downloader.install(
                manifest: manifest, build: version, base: base, cookie: cookie, folder: folderURL, previous: previous, verifyAll: kind == .repair,
                journal: Self.journalURL(id)) { progress in
                    Task { @MainActor in
                        AmazonLibrary.shared.downloads[id]?.progress = progress
                        AmazonLibrary.shared.background.progress(doneBytes: progress.doneBytes, totalBytes: progress.totalBytes)
                    }
                }
            let fuel = try Self.readFuel(folderURL)
            try? FileManager.default.createDirectory(at: Self.manifestURL(id).deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: Self.manifestURL(id), options: .atomic)
            let finished = AmazonInstalledGame(
                productID: id, entitlementID: game.entitlementID, title: game.title, sku: game.sku, folder: folder, version: version,
                launchExe: fuel.command, arguments: fuel.arguments, workingSubdir: fuel.workingSubdir, installBytes: result.installBytes)
            installed[id] = finished
            liveVersions[id] = version
            writeInstalled()
            downloads[id] = nil
            outcome = .completed
            await LibraryModel.shared.upsertAmazon(finished, previous: record, cover: game.cover)
            AmazonLog.event("[amazon-download] done id=\(id) written=\(result.filesWritten) kept=\(result.filesKept) fetched=\(result.bytesFetched)")
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                if downloads[id] != nil { downloads[id]?.state = .paused }
                AmazonLog.event("[amazon-download] paused id=\(id)")
            } else {
                downloads[id]?.state = .failed(error.localizedDescription)
                outcome = .failed(error.localizedDescription)
                handle(error, context: "download id=\(id)", report: false)
            }
        }
        active = nil
        background.downloadEnded(appID: 0, name: game(id)?.title ?? installed[id]?.title ?? "Amazon game",
                                 outcome: outcome, queueEmpty: queue.isEmpty)
        pump()
    }

    /// fuel.json at the top of the build: how the Amazon Games app starts the game.
    /// JSON5 as Nile reads it (comments, trailing commas).
    nonisolated static func readFuel(_ folder: URL) throws -> (command: String, arguments: String, workingSubdir: String?) {
        let url = folder.appendingPathComponent("fuel.json")
        guard let data = try? Data(contentsOf: url) else {
            throw AmazonAPIError.invalid("no fuel.json, the build does not say how it starts")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data, options: [.json5Allowed]) as? [String: Any],
              let main = json["Main"] as? [String: Any], let command = main["Command"] as? String, !command.isEmpty else {
            throw AmazonAPIError.invalid("fuel.json without a start command")
        }
        let program = command.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard AmazonDownloader.components(program) != nil else { throw AmazonAPIError.invalid("fuel.json start command") }
        let args = (main["Args"] as? [Any] ?? []).compactMap { $0 as? String }
            .map { $0.contains(" ") && !$0.hasPrefix("\"") ? "\"\($0)\"" : $0 }
            .joined(separator: " ")
        let work = (main["WorkingSubdirOverride"] as? String)?.replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return (program, args, (work?.isEmpty ?? true) || AmazonDownloader.components(work ?? "") == nil ? nil : work)
    }

    // MARK: Sessions and the background

    func sessionChanged(active running: Bool) {
        guard running != inSession else { return }
        inSession = running
        if running {
            if let current = active { resumeAfterSession.insert(current.id); current.task.cancel() }
            for id in queue { resumeAfterSession.insert(id); downloads[id]?.state = .paused }
            queue.removeAll()
            if !resumeAfterSession.isEmpty { AmazonLog.event("[amazon-download] paused for a game session count=\(resumeAfterSession.count)") }
        } else {
            let resume = resumeAfterSession.sorted()
            resumeAfterSession.removeAll()
            for id in resume { enqueue(id, kind: downloads[id]?.kind ?? .install) }
        }
    }

    var sessionRunning: Bool {
        LibraryModel.shared.current != nil || wine_process_is_running() != 0 || wineserver_is_running() != 0
    }

    func reconcileSession() { sessionChanged(active: sessionRunning) }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.reconcileSession()
                if !self.hasActiveDownload { self.timer?.invalidate(); self.timer = nil }
            }
        }
    }

    private func pauseForBackground() {
        if let current = active { resumeAfterBackground.insert(current.id); current.task.cancel() }
        for id in queue { resumeAfterBackground.insert(id); downloads[id]?.state = .paused }
        queue.removeAll()
        AmazonLog.event("[amazon-download] paused for the background count=\(resumeAfterBackground.count)")
    }

    private func resumeFromBackground() {
        let ids = resumeAfterBackground.sorted()
        resumeAfterBackground.removeAll()
        for id in ids { enqueue(id, kind: downloads[id]?.kind ?? .install) }
    }

    // MARK: Launch

    /// What the Amazon Games app gives a game: these variables, set for an Amazon
    /// game's session and removed before any other start.
    nonisolated static let environmentNames = ["FUEL_DIR", "AMAZON_GAMES_SDK_PATH", "AMAZON_GAMES_FUEL_ENTITLEMENT_ID",
                                               "AMAZON_GAMES_FUEL_PRODUCT_SKU", "AMAZON_GAMES_FUEL_DISPLAY_NAME"]

    nonisolated static func clearEnvironment() {
        for name in environmentNames { unsetenv(name) }
    }

    /// The Fuel SDK in place (fetched once from Amazon), then the game's environment.
    /// A game that never loads the SDK still starts when it cannot be fetched.
    func prepareLaunch(_ entry: LibraryEntry) async throws {
        guard let id = entry.amazonProductID, let record = installed[id] else { throw AmazonAPIError.invalid("not-installed") }
        var sdk = Self.sdkReady
        if !sdk {
            do { try await fetchSDK(); sdk = true } catch {
                AmazonLog.event("[amazon-launch] sdk unavailable reason=\((error as? AmazonAPIError)?.reason ?? (error as? URLError).map { "url-\($0.code.rawValue)" } ?? "other")")
            }
        }
        Self.clearEnvironment()
        let root = "C:\\" + Self.sdkRoot.replacingOccurrences(of: "/", with: "\\") + "\\Amazon Games Services"
        let name = (await api.account()?.name ?? accountName ?? "").replacingOccurrences(of: "\"", with: "")
        let environment = ["FUEL_DIR": root + "\\Legacy", "AMAZON_GAMES_SDK_PATH": root + "\\AmazonGamesSDK",
                           "AMAZON_GAMES_FUEL_ENTITLEMENT_ID": record.entitlementID, "AMAZON_GAMES_FUEL_PRODUCT_SKU": record.sku,
                           "AMAZON_GAMES_FUEL_DISPLAY_NAME": name]
        for (key, value) in environment { setenv(key, value, 1) }
        AmazonLog.event("[amazon-launch] id=\(id) sdk=\(sdk ? 1 : 0)")
    }

    private static var sdkFolder: URL { drive.appendingPathComponent(sdkRoot, isDirectory: true) }
    private static var sdkReady: Bool {
        FileManager.default.fileExists(atPath: sdkFolder.appendingPathComponent(".complete").path)
    }

    /// The Amazon Games app's FuelSDK_x64.dll and AmazonGamesSDK_* files, as Nile
    /// takes them from the app's own build.
    private func fetchSDK() async throws {
        let (base, cookie) = try await api.launcherDownload()
        let (manifest, _) = try await api.manifest(base: base, cookie: cookie)
        // The app's build also lists macOS "._" resource-fork files; only the real ones.
        let wanted = manifest.files.filter {
            let name = $0.path.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map(String.init) ?? ""
            return !name.hasPrefix("._") && ($0.path.contains("FuelSDK_x64.dll") || $0.path.contains("AmazonGamesSDK_"))
        }
        guard !wanted.isEmpty else { throw AmazonAPIError.invalid("sdk-files") }
        let folder = Self.sdkFolder
        _ = try await downloader.install(manifest: AmazonManifest(files: wanted), build: "sdk", base: base, cookie: cookie, folder: folder, previous: nil,
                                         verifyAll: false, journal: Self.journalURL("amazon-sdk")) { _ in }
        try Data().write(to: folder.appendingPathComponent(".complete"))
        AmazonLog.event("[amazon-launch] sdk fetched files=\(wanted.count)")
    }
}
