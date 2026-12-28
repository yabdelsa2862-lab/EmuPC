// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

struct Game: Identifiable, Hashable, Sendable {
    /// How a game runs: Steam's own Mac build, or its Windows build in EmuPC's engine.
    enum Kind: String, Sendable { case mac, windows }

    var id: Int
    var title: String
    var kind: Kind
    /// Steam lists a Mac build, but it is an old 32-bit one that macOS no longer runs.
    var oldMacBuild = false
    var installDir = ""
    var launches: [LaunchOption] = []
    var releaseYear: Int?
    var controller = false
    var minutesPlayed = 0
    var lastPlayed: Date?
    /// Games known to have no DirectX 11 mode, which is the newest EmuPC runs.
    var needsDirectX12: Bool { [3240220].contains(id) } // Grand Theft Auto V Enhanced
    var playTime: String? {
        if minutesPlayed == 0 { return nil }
        return minutesPlayed < 60 ? "\(minutesPlayed) min" : "\((Double(minutesPlayed) / 60).formatted(.number.precision(.fractionLength(0...1)))) hours"
    }
    var cover: URL?
    var hero: URL?
    var logo: URL?
    var header: URL?

    /// The same pictures on Steam's public image server, best first: newer games name
    /// theirs in the app list, older ones use fixed names.
    var webCovers: [URL] = []
    var webHeaders: [URL] = []

    static func webPictures(_ id: Int, _ names: VDF?, fallback: String) -> [URL] {
        let named = names?.items["english"]?.string ?? names?.items.sorted { $0.key < $1.key }.first?.value.string
        return [named, fallback].compactMap { $0 }.filter { !$0.contains("..") }
            .compactMap { URL(string: "https://shared.steamstatic.com/store_item_assets/steam/apps/\(id)/\($0)") }
    }
}

/// One way to start a game's Windows build, from Steam's own launch list.
struct LaunchOption: Hashable, Sendable {
    /// Steam's own number for the entry.
    var key = 0
    var executable: String
    var arguments = ""
    var name = ""

    /// The Windows entries in Steam's order. EmuPC's graphics layer covers DirectX 10
    /// and 11, so an entry that says it uses DirectX 11 goes first.
    static func parse(_ config: VDF?) -> [LaunchOption] {
        let entries = (config?["launch"]?.items ?? [:]).sorted { (Int($0.key) ?? .max) < (Int($1.key) ?? .max) }
        let options = entries.compactMap { key, entry -> LaunchOption? in
            let system = entry["config", "oslist"]?.string ?? ""
            guard system.isEmpty || system.contains("windows"), entry["config", "betakey"] == nil,
                  let program = entry["executable"]?.string, program.lowercased().hasSuffix(".exe"), let key = Int(key) else { return nil }
            return LaunchOption(key: key, executable: program.replacingOccurrences(of: "\\", with: "/"), arguments: entry["arguments"]?.string ?? "",
                                name: entry["description"]?.string ?? "")
        }
        return options.filter(\.usesDirectX11) + options.filter { !$0.usesDirectX11 }
    }
    private var usesDirectX11: Bool {
        let text = (arguments + " " + name).lowercased()
        return ["d3d11", "dx11", "directx 11"].contains { text.contains($0) }
    }
}

/// What appmanifest_<id>.acf says about an install.
struct InstallState: Equatable, Sendable {
    var installed = false
    var downloading = false
    var done: Int64 = 0
    var total: Int64 = 0
    var size: Int64 = 0
    /// The game has programs that Steam makes for each player.
    var custom = false
    var fraction: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }

    init() {}
    init(manifest: VDF) {
        let state = manifest["AppState"] ?? manifest
        let flags = state["StateFlags"]?.int ?? 0
        // 4: every file is in place (an update may still be waiting).
        installed = flags & 4 != 0
        downloading = !installed && flags != 0
        done = Int64(state["BytesDownloaded"]?.int ?? 0)
        total = Int64(state["BytesToDownload"]?.int ?? 0)
        custom = !(state["CheckGuid"]?.items.isEmpty ?? true)
        size = Int64(state["SizeOnDisk"]?.int ?? 0)
    }

    static func read(_ steam: URL) -> [Int: InstallState] {
        let folder = steam.appending(path: "steamapps")
        var states: [Int: InstallState] = [:]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix("appmanifest_") && name.hasSuffix(".acf") {
            guard let id = Int(name.dropFirst(12).dropLast(4)),
                  let text = try? String(contentsOf: folder.appending(path: name), encoding: .utf8) else { continue }
            states[id] = InstallState(manifest: VDF.parse(text))
        }
        return states
    }
}

/// The owner's Steam games, read from what the Mac's Steam app keeps on disk:
/// no sign-in and no network. Only app details, play times and pictures are read,
/// never Steam's account or token files.
enum SteamLibrary {
    static func load(_ steam: URL = Paths.macSteam) throws -> [Game] {
        let fm = FileManager.default
        let folder = steam.appending(path: "appcache/appinfo")
        guard let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
            throw EmuError("Open Steam once and sign in, so EmuPC can find your games.")
        }
        var apps: [Int: VDF] = [:]
        var failure: Error?
        for file in files where file.pathExtension == "vdf" {
            do { try apps.merge(AppInfoFile.parse(Data(contentsOf: file))) { $1 } } catch { failure = error }
        }
        if apps.isEmpty { throw failure ?? EmuError("Steam has no games listed on this Mac yet. Open Steam once, then reload.") }

        let played = playTimes(steam)
        let art = steam.appending(path: "appcache/librarycache")
        let owned = Set(((try? fm.contentsOfDirectory(atPath: art.path)) ?? []).compactMap { Int($0) }).union(played.keys)
        return apps.compactMap { id, info in
            guard owned.contains(id), var game = game(id: id, info: info) else { return nil }
            game.minutesPlayed = played[id]?.minutes ?? 0
            game.lastPlayed = played[id]?.last
            let pictures = pictures(in: art.appending(path: String(id)))
            game.cover = pictures["library_600x900.jpg"]
            game.hero = pictures["library_hero.jpg"]
            game.logo = pictures["logo.png"]
            game.header = pictures["header.jpg"]
            return game
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// nil for anything that is not a game (tools, DLC, soundtracks, demos and test servers).
    static func game(id: Int, info: VDF) -> Game? {
        guard let common = info["common"], common["type"]?.string?.lowercased() == "game",
              let title = common["name"]?.string, !title.isEmpty else { return nil }
        let lower = title.lowercased()
        if lower.hasSuffix("test server") || lower.hasSuffix("experimental server") { return nil }
        let systems = (common["oslist"]?.string ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let mac = systems.contains("macos")
        let release = common["original_release_date"]?.int ?? common["steam_release_date"]?.int
        let year = release.flatMap { $0 > 0 ? Calendar.current.component(.year, from: Date(timeIntervalSince1970: Double($0))) : nil }
        // macOS dropped 32-bit programs in 2019. Steam marks 64-bit Mac builds in
        // osextended; newer games without the mark are 64-bit anyway.
        let marks = common["osextended"]?.string ?? ""
        let runs = mac && (marks.contains("macos64") || marks.contains("macosapplesilicon") || (year ?? 0) >= 2020)
        var game = Game(id: id, title: title, kind: runs ? .mac : .windows)
        game.oldMacBuild = mac && !runs
        game.installDir = info["config", "installdir"]?.string ?? ""
        game.launches = LaunchOption.parse(info["config"])
        game.releaseYear = year
        game.webCovers = Game.webPictures(id, common["library_assets_full", "library_capsule", "image"], fallback: "library_600x900.jpg")
        game.webHeaders = Game.webPictures(id, common["header_image"], fallback: "header.jpg")
        game.controller = common["controller_support"]?.string != nil
        return game
    }

    private static func playTimes(_ steam: URL) -> [Int: (minutes: Int, last: Date?)] {
        var result: [Int: (minutes: Int, last: Date?)] = [:]
        let users = steam.appending(path: "userdata")
        for user in (try? FileManager.default.contentsOfDirectory(atPath: users.path)) ?? [] {
            guard let text = try? String(contentsOf: users.appending(path: "\(user)/config/localconfig.vdf"), encoding: .utf8) else { continue }
            let root = VDF.parse(text)
            let apps = root["UserLocalConfigStore", "Software", "Valve", "Steam", "apps"]?.items ?? [:]
            for (key, value) in apps {
                guard let id = Int(key) else { continue }
                let last = value["LastPlayed"]?.int ?? 0
                result[id] = (value["Playtime"]?.int ?? 0, last > 86_400 ? Date(timeIntervalSince1970: Double(last)) : nil)
            }
        }
        return result
    }

    /// File name to file: Steam keeps some pictures in a subfolder named by a hash.
    private static func pictures(in folder: URL) -> [String: URL] {
        var found: [String: URL] = [:]
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
        while let file = files?.nextObject() as? URL { found[file.lastPathComponent] = file }
        return found
    }
}
