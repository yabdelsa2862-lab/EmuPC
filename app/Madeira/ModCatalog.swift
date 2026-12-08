// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
import CryptoKit

// EmuPC mod sources (the Mods tab, ModsTab.swift). Only places that host mods with
// their authors' consent and check them in some way:
//
// - Thunderstore (thunderstore.io), the mod site r2modman and Thunderstore Mod Manager
//   use. Its ecosystem schema names each game's Steam app IDs, program names and mod
//   loader; only BepInEx games are offered. Listings ask for nsfw=False and
//   deprecated=False. A package installs as r2modman's legacy installer does
//   (plugins/patchers/core/monomod into BepInEx/<folder>/<Namespace-Name>, config into
//   BepInEx/config, loose files into BepInEx/plugins/<Namespace-Name>), BepInExPack
//   from its BepInExPack folder into the game folder, dependencies first.
// - The Hollow Knight mod list (github.com/hk-modding/modlinks), the list Lumafly and
//   Scarab use: every file has a SHA-256, checked before anything is copied. The
//   Modding API (ApiLinks.xml, Windows) goes into <Game>_Data/Managed, a mod into
//   Managed/Mods/<Name>.
// - Steam Workshop: the game's existing Workshop page (SteamWorkshop.swift).
//
// Everything fetched lands through GameMods (kept game files, on/off, re-applied after
// updates). Log tag: [mod-catalog].

struct ModSourceError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// MARK: - Thunderstore

struct ThunderstoreGame: Codable, Hashable {
    var community: String
    var name: String
    var steamIDs: [Int]
    var exeNames: [String]
}

struct ThunderstorePackage: Identifiable, Hashable {
    var namespace: String
    var name: String
    var description: String
    var downloads: Int
    var rating: Int
    var icon: URL?
    var updated: Date?
    var pinned: Bool
    var categories: [String]
    var id: String { namespace + "-" + name }
    /// "Name_With_Underscores" as people read it.
    var title: String { name.replacingOccurrences(of: "_", with: " ") }
    var isModpack: Bool { categories.contains { $0.caseInsensitiveCompare("Modpacks") == .orderedSame } }
}

enum Thunderstore {
    static let schemaURL = URL(string: "https://thunderstore.io/api/experimental/schema/dev/latest/")!
    /// The packages that are the mod loader itself (modloaderPackages), by Namespace-Name.
    static let loaders: [String: String] = ["BepInEx-BepInExPack": "BepInExPack"]
    /// The BepInEx pack a game's community uses (BepInEx-BepInExPack, bbepis-BepInExPack
    /// for Risk of Rain 2, denikson-BepInExPack_Valheim…): any package named BepInExPack*.
    static func isLoader(_ fullName: String) -> Bool {
        loaders[fullName] != nil
            || fullName.split(separator: "-", maxSplits: 1).last?.lowercased().hasPrefix("bepinexpack") == true
    }
    /// Mod managers listed as packages (r2modman, Gale…): apps for a PC, not mods.
    static func isManager(_ namespace: String, _ name: String) -> Bool {
        let n = name.lowercased().replacingOccurrences(of: "_", with: "")
        return n.contains("r2modman") || n.contains("modmanager") || (namespace == "ebkr")
    }
    enum Order: String, CaseIterable, Identifiable {
        case popular = "most-downloaded", newest = "newest", rated = "top-rated", updated = "last-updated"
        var id: String { rawValue }
        var title: String {
            switch self {
            case .popular: return "Popular"
            case .newest: return "Newest"
            case .rated: return "Top Rated"
            case .updated: return "Updated"
            }
        }
    }

    private static var cacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("thunderstore-games.json")
    }

    /// The BepInEx games Thunderstore has mods for: from the cache when under a week old.
    static func games() async throws -> [ThunderstoreGame] {
        if let values = try? cacheURL.resourceValues(forKeys: [.contentModificationDateKey]),
           let date = values.contentModificationDate, Date().timeIntervalSince(date) < 7 * 86_400,
           let data = try? Data(contentsOf: cacheURL), let games = try? JSONDecoder().decode([ThunderstoreGame].self, from: data) {
            return games
        }
        do {
            let (data, response) = try await URLSession.shared.data(from: schemaURL)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let all = root["games"] as? [String: Any] else { throw ModSourceError("Thunderstore's game list didn't load.") }
            var games: [ThunderstoreGame] = []
            for (_, value) in all {
                guard let game = value as? [String: Any] else { continue }
                let distributions = (game["distributions"] as? [[String: Any]]) ?? []
                let steam = distributions.filter { $0["platform"] as? String == "steam" }.compactMap { Int(($0["identifier"] as? String) ?? "") }
                let r2 = (game["r2modman"] as? [[String: Any]])?.first ?? (game["r2modman"] as? [String: Any])
                guard let r2, (r2["packageLoader"] as? String) == "bepinex",
                      let index = r2["packageIndex"] as? String,
                      let community = index.components(separatedBy: "/c/").last?.components(separatedBy: "/").first, !community.isEmpty
                else { continue }
                let meta = game["meta"] as? [String: Any]
                let exes = ((r2["exeNames"] as? [String]) ?? []).filter { $0.lowercased().hasSuffix(".exe") }
                games.append(ThunderstoreGame(community: community, name: (meta?["displayName"] as? String) ?? community,
                                              steamIDs: steam, exeNames: exes))
            }
            try? JSONEncoder().encode(games).write(to: cacheURL, options: .atomic)
            LogStore.shared.log("[mod-catalog] thunderstore games=\(games.count)")
            return games
        } catch {
            // An old list beats none.
            if let data = try? Data(contentsOf: cacheURL), let games = try? JSONDecoder().decode([ThunderstoreGame].self, from: data) { return games }
            throw error
        }
    }

    static func match(_ entry: LibraryEntry, in games: [ThunderstoreGame]) -> ThunderstoreGame? {
        if let appID = entry.steamAppID, let game = games.first(where: { $0.steamIDs.contains(appID) }) { return game }
        let program = (entry.relativePath.split(separator: "/").last.map(String.init) ?? "").lowercased()
        guard !program.isEmpty else { return nil }
        return games.first { $0.exeNames.contains { $0.lowercased() == program } }
    }

    /// One page (20) of a game's mods, adult and deprecated ones left out.
    static func search(_ community: String, text: String, order: Order, page: Int) async throws -> (packages: [ThunderstorePackage], more: Bool) {
        var c = URLComponents(string: "https://thunderstore.io/api/cyberstorm/listing/\(community)/")!
        c.queryItems = [URLQueryItem(name: "ordering", value: order.rawValue), URLQueryItem(name: "page", value: String(page)),
                        URLQueryItem(name: "nsfw", value: "False"), URLQueryItem(name: "deprecated", value: "False")]
        let q = text.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty { c.queryItems?.append(URLQueryItem(name: "q", value: q)) }
        let (data, response) = try await URLSession.shared.data(from: c.url!)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = root["results"] as? [[String: Any]] else { throw ModSourceError("Thunderstore didn't answer. Try again in a moment.") }
        let dates = ISO8601DateFormatter(); dates.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let packages: [ThunderstorePackage] = results.compactMap { r in
            guard let ns = r["namespace"] as? String, let name = r["name"] as? String,
                  r["is_nsfw"] as? Bool != true, r["is_deprecated"] as? Bool != true,
                  !isManager(ns, name) else { return nil }
            return ThunderstorePackage(namespace: ns, name: name, description: (r["description"] as? String) ?? "",
                                       downloads: (r["download_count"] as? Int) ?? 0, rating: (r["rating_count"] as? Int) ?? 0,
                                       icon: (r["icon_url"] as? String).flatMap(URL.init(string:)),
                                       updated: (r["last_updated"] as? String).flatMap { dates.date(from: $0) },
                                       pinned: (r["is_pinned"] as? Bool) ?? false,
                                       categories: ((r["categories"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String })
        }
        return (packages, root["next"] as? String != nil)
    }

    struct Version { var fullName: String; var version: String; var download: URL; var dependencies: [String] }

    /// The package's newest version: where to download it and what it needs.
    static func latest(_ fullName: String) async throws -> Version {
        let parts = fullName.split(separator: "-", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { throw ModSourceError("\(fullName) isn't a Thunderstore package name.") }
        let url = URL(string: "https://thunderstore.io/api/experimental/package/\(parts[0])/\(parts[1])/")!
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let latest = root["latest"] as? [String: Any],
              let link = (latest["download_url"] as? String).flatMap(URL.init(string:)), link.host?.hasSuffix("thunderstore.io") == true
        else { throw ModSourceError("\(fullName) couldn't be found on Thunderstore.") }
        if root["is_deprecated"] as? Bool == true { throw ModSourceError("\(fullName) is marked outdated on Thunderstore.") }
        return Version(fullName: fullName, version: (latest["version_number"] as? String) ?? "", download: link,
                       dependencies: (latest["dependencies"] as? [String]) ?? [])
    }

    /// "Namespace-Name-1.2.3" → "Namespace-Name".
    static func packageName(_ dependency: String) -> String {
        let parts = dependency.split(separator: "-").map(String.init)
        return parts.count >= 3 ? parts.dropLast().joined(separator: "-") : dependency
    }

    /// Lays an unpacked package out relative to the game folder, as r2modman's legacy
    /// installer does. Returns whether it's the mod loader.
    static func layout(_ unpacked: URL, fullName: String, into staged: URL) throws -> Bool {
        let fm = FileManager.default
        try fm.createDirectory(at: staged, withIntermediateDirectories: true)
        func move(_ from: URL, _ to: URL) throws {
            try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: to.path) { try fm.removeItem(at: to) }
            try fm.moveItem(at: from, to: to)
        }
        func contents(_ url: URL) -> [String] {
            ((try? fm.contentsOfDirectory(atPath: url.path)) ?? []).filter { !$0.hasPrefix(".") && $0 != "__MACOSX" }
        }
        if isLoader(fullName) {
            let root = loaders[fullName] ?? "BepInExPack"
            let pack = contents(unpacked).first { $0.caseInsensitiveCompare(root) == .orderedSame }
                ?? contents(unpacked).first { $0.lowercased().hasPrefix("bepinexpack") }
            let source = pack.map { unpacked.appendingPathComponent($0) } ?? unpacked
            for name in contents(source) where !["manifest.json", "icon.png", "readme.md", "changelog.md"].contains(name.lowercased()) {
                try move(source.appendingPathComponent(name), staged.appendingPathComponent(name))
            }
            return true
        }
        let skip: Set<String> = ["manifest.json", "icon.png", "readme.md", "changelog.md", "license", "license.md", "license.txt"]
        let tracked: Set<String> = ["plugins", "patchers", "core", "monomod"]
        func place(_ item: URL, name: String, inBepInEx: Bool) throws {
            let lower = name.lowercased()
            let bep = staged.appendingPathComponent("BepInEx")
            if tracked.contains(lower) {
                for child in contents(item) { try move(item.appendingPathComponent(child), bep.appendingPathComponent(lower).appendingPathComponent(fullName).appendingPathComponent(child)) }
            } else if lower == "config" {
                for child in contents(item) { try move(item.appendingPathComponent(child), bep.appendingPathComponent("config").appendingPathComponent(child)) }
            } else if inBepInEx {
                try move(item, bep.appendingPathComponent(name))
            } else {
                try move(item, bep.appendingPathComponent("plugins").appendingPathComponent(fullName).appendingPathComponent(name))
            }
        }
        for name in contents(unpacked) where !skip.contains(name.lowercased()) {
            let item = unpacked.appendingPathComponent(name)
            if name.caseInsensitiveCompare("BepInEx") == .orderedSame {
                for child in contents(item) { try place(item.appendingPathComponent(child), name: child, inBepInEx: true) }
            } else {
                try place(item, name: name, inBepInEx: false)
            }
        }
        return false
    }
}

// MARK: - Hollow Knight

struct HollowKnightMod: Identifiable, Hashable {
    var name: String
    var displayName: String
    var description: String
    var version: String
    var link: URL
    var sha256: String
    var dependencies: [String]
    var tags: [String]
    var authors: [String]
    var id: String { name }
}

enum HollowKnightMods {
    static let steamAppID = 367520
    static let listURL = URL(string: "https://raw.githubusercontent.com/hk-modding/modlinks/main/ModLinks.xml")!
    static let apiURL = URL(string: "https://raw.githubusercontent.com/hk-modding/modlinks/main/ApiLinks.xml")!

    static func isHollowKnight(_ entry: LibraryEntry) -> Bool {
        entry.steamAppID == steamAppID || entry.relativePath.lowercased().hasSuffix("/hollow_knight.exe")
    }

    /// The mod list and the Windows Modding API, as (mods, api).
    static func load() async throws -> (mods: [HollowKnightMod], api: HollowKnightMod?) {
        async let list = URLSession.shared.data(from: listURL)
        async let apiList = URLSession.shared.data(from: apiURL)
        let (modData, _) = try await list
        let (apiData, _) = try await apiList
        let mods = ModLinksParser.parse(modData, platform: "Windows")
        let api = ModLinksParser.parse(apiData, platform: "Windows").first.map { m -> HollowKnightMod in
            var api = m; api.name = "Modding API"; api.displayName = "Hollow Knight Modding API"; return api
        }
        guard !mods.isEmpty else { throw ModSourceError("The Hollow Knight mod list didn't load.") }
        LogStore.shared.log("[mod-catalog] hollow knight mods=\(mods.count) api=\(api?.version ?? "-")")
        return (mods.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }, api)
    }
}

/// ModLinks.xml / ApiLinks.xml: <Manifest> elements with Name, DisplayName, Description,
/// Version, Link SHA256 (or Links/<Platform> SHA256), Dependencies, Tags, Authors.
private final class ModLinksParser: NSObject, XMLParserDelegate {
    private var mods: [HollowKnightMod] = []
    private var current: [String: String] = [:]
    private var lists: [String: [String]] = [:]
    private var text = ""
    private var sha = ""
    private var inManifest = false
    private var platformLink: String?
    private let platform: String?

    private init(platform: String?) { self.platform = platform }

    static func parse(_ data: Data, platform: String?) -> [HollowKnightMod] {
        let delegate = ModLinksParser(platform: platform)
        let parser = XMLParser(data: data); parser.delegate = delegate
        parser.parse()
        return delegate.mods
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        text = ""
        if name == "Manifest" { inManifest = true; current = [:]; lists = [:]; platformLink = nil }
        if name == "Link" || name == platform { sha = attributes["SHA256"] ?? "" ; current["sha:" + name] = sha }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) { text += String(decoding: CDATABlock, as: UTF8.self) }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard inManifest else { return }
        switch name {
        case "Name", "DisplayName", "Description", "Version", "Link": current[name] = value
        case "Dependency": lists["deps", default: []].append(value)
        case "Tag": lists["tags", default: []].append(value)
        case "Author": lists["authors", default: []].append(value)
        case "Manifest":
            inManifest = false
            let linkText = platform.flatMap { current[$0] } ?? current["Link"]
            let hash = (platform.flatMap { current["sha:" + $0] } ?? current["sha:Link"] ?? "").lowercased()
            if let linkText, let link = URL(string: linkText), link.scheme == "https", hash.count == 64 {
                let name = current["Name"] ?? "Modding API"
                mods.append(HollowKnightMod(name: name, displayName: current["DisplayName"] ?? name,
                                            description: current["Description"] ?? "", version: current["Version"] ?? "",
                                            link: link, sha256: hash, dependencies: lists["deps"] ?? [],
                                            tags: lists["tags"] ?? [], authors: lists["authors"] ?? []))
            }
        default:
            if let platform, name == platform { current[platform] = value }
        }
        text = ""
    }
}

// MARK: - Profile codes

/// A mod profile shared as a code from r2modman or the Thunderstore Mod Manager
/// ("Export profile as code"): its mods at exact versions, and its settings files.
/// Importing one gives you the same setup as the friend who made it, to play together.
struct ThunderstoreProfile {
    struct Mod: Hashable { var name: String; var version: String; var enabled: Bool }
    var name: String
    var mods: [Mod]
    /// The code's files, unpacked (export.r2x, config/…, BepInEx/…).
    var folder: URL
}

extension Thunderstore {
    /// The code in what was pasted (a code is a UUID; a message around it is fine).
    static func profileCode(in text: String) -> String? {
        let pattern = #"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#
        guard let range = text.range(of: pattern, options: .regularExpression) else { return nil }
        return text[range].lowercased()
    }

    /// One version of a package, as a profile names it.
    static func version(_ fullName: String, _ number: String) async throws -> Version {
        let parts = fullName.split(separator: "-", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { throw ModSourceError("\(fullName) isn't a Thunderstore package name.") }
        let url = URL(string: "https://thunderstore.io/api/experimental/package/\(parts[0])/\(parts[1])/\(number)/")!
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let link = (root["download_url"] as? String).flatMap(URL.init(string:)), link.host?.hasSuffix("thunderstore.io") == true
        else { throw ModSourceError("\(fullName) \(number) isn't on Thunderstore anymore.") }
        return Version(fullName: fullName, version: number, download: link, dependencies: (root["dependencies"] as? [String]) ?? [])
    }

    /// Downloads a profile code and unpacks it into `scratch`.
    static func profile(_ code: String, into scratch: URL) async throws -> ThunderstoreProfile {
        let url = URL(string: "https://thunderstore.io/api/experimental/legacyprofile/get/\(code)/")!
        let (data, response) = try await URLSession.shared.data(from: url)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { throw ModSourceError("That code wasn't found. Codes expire after a while: ask your friend for a new one.") }
        if status == 429 { throw ModSourceError("Thunderstore says too many tries. Wait a minute and try again.") }
        guard status == 200, response.url?.host?.hasSuffix("thunderstore.io") == true else {
            throw ModSourceError("Thunderstore didn't answer (\(status)). Try again in a moment.")
        }
        let text = String(decoding: data, as: UTF8.self)
        guard text.hasPrefix("#r2modman"),
              let zipData = Data(base64Encoded: String(text.dropFirst("#r2modman".count)), options: .ignoreUnknownCharacters)
        else { throw ModSourceError("That code isn't a mod profile.") }
        guard zipData.count < 200_000_000 else { throw ModSourceError("That profile is too large.") }
        let fm = FileManager.default
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        let zip = scratch.appendingPathComponent("profile.zip")
        try zipData.write(to: zip)
        let folder = scratch.appendingPathComponent("profile", isDirectory: true)
        try await Task.detached { _ = try ItchArchive.unpack(zip, to: folder) }.value
        guard let r2x = try? String(contentsOf: folder.appendingPathComponent("export.r2x"), encoding: .utf8) else {
            throw ModSourceError("The profile has no mod list (export.r2x).")
        }
        let (name, mods) = parseR2X(r2x)
        guard !mods.isEmpty else { throw ModSourceError("The profile \(name) has no mods in it.") }
        return ThunderstoreProfile(name: name, mods: mods, folder: folder)
    }

    /// export.r2x, the YAML r2modman writes: profileName, then mods with name,
    /// version (major, minor, patch) and enabled.
    static func parseR2X(_ text: String) -> (name: String, mods: [ThunderstoreProfile.Mod]) {
        func value(_ line: Substring) -> String {
            let v = line.split(separator: ":", maxSplits: 1).dropFirst().first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            return v.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        }
        var name = "Profile"
        var mods: [ThunderstoreProfile.Mod] = []
        var current: (name: String, major: String, minor: String, patch: String, enabled: Bool)?
        func flush() {
            if let c = current, !c.name.isEmpty {
                mods.append(.init(name: c.name, version: "\(c.major).\(c.minor).\(c.patch)", enabled: c.enabled))
            }
            current = nil
        }
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("profileName:") { name = value(Substring(line)) }
            else if line.hasPrefix("- name:") { flush(); current = (value(Substring(line.dropFirst(2))), "0", "0", "0", true) }
            else if line.hasPrefix("major:") { current?.major = value(Substring(line)) }
            else if line.hasPrefix("minor:") { current?.minor = value(Substring(line)) }
            else if line.hasPrefix("patch:") { current?.patch = value(Substring(line)) }
            else if line.hasPrefix("enabled:") { current?.enabled = value(Substring(line)).lowercased() != "false" }
        }
        flush()
        return (name.isEmpty ? "Profile" : name, mods)
    }

    /// The profile's settings files, laid out under the game folder in `staged`:
    /// config/… goes to BepInEx/config/…, BepInEx/… stays. Program files are left
    /// out (r2modman's own block list), and so is anything outside those folders.
    static func profileSettings(_ folder: URL, into staged: URL) throws -> Int {
        let fm = FileManager.default
        let blocked: Set<String> = ["dll", "exe", "scr", "com", "pif", "bat", "cmd", "ps1", "vbs", "vbe", "js", "jse", "wsf",
                                    "wsh", "hta", "msi", "msix", "sys", "drv", "cpl", "ocx", "lnk", "reg", "inf"]
        var count = 0
        guard let walker = fm.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else { return 0 }
        let base = folder.standardizedFileURL.path + "/"
        for case let file as URL in walker {
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            let relative = String(file.standardizedFileURL.path.dropFirst(base.count))
            let parts = relative.split(separator: "/").map(String.init)
            guard !parts.contains(".."), !blocked.contains(file.pathExtension.lowercased()) else { continue }
            let target: String
            if parts.first?.lowercased() == "config", parts.count > 1 { target = "BepInEx/config/" + parts.dropFirst().joined(separator: "/") }
            else if parts.first?.lowercased() == "bepinex", parts.count > 1 { target = "BepInEx/" + parts.dropFirst().joined(separator: "/") }
            else { continue }
            let destination = staged.appendingPathComponent(target)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: file, to: destination)
            count += 1
        }
        return count
    }
}

// MARK: - Installing

@MainActor final class ModInstaller: ObservableObject {
    static let shared = ModInstaller()
    /// What's being fetched, by source id ("ts:..." or "hk:..."), as a short status.
    @Published private(set) var working: [String: String] = [:]
    /// Bumped whenever a game's mods change, so open pages reload.
    @Published private(set) var revision = 0
    @Published var error: String?
    /// What an import did, to show once.
    @Published var notice: String?

    func changed() { revision += 1 }

    func installed(_ entry: LibraryEntry) -> [String: GameMod] {
        Dictionary(GameMods.list(entry).compactMap { mod in mod.source.map { ($0, mod) } }, uniquingKeysWith: { a, _ in a })
    }

    nonisolated private static func download(_ url: URL, to file: URL) async throws {
        let (temp, response) = try await URLSession.shared.download(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ModSourceError("The download failed. Try again in a moment.") }
        let size = (try? temp.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size > 0, size < 2_000_000_000 else { throw ModSourceError("The download was empty or too large.") }
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: temp, to: file)
    }

    nonisolated private static func sha256(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// A staged folder (laid out under `target`) added through GameMods.
    nonisolated private static func addStaged(_ content: URL, scratch: URL, entry: LibraryEntry, name: String, kind: GameMod.Kind,
                                  target: String, source: String, version: String) throws {
        let (files, bytes) = GameMods.files(in: content)
        guard !files.isEmpty else { throw ModSourceError("\(name) has no files to add.") }
        // A newer version replaces the one installed.
        if let old = GameMods.list(entry).first(where: { $0.source == source }) { try GameMods.remove(old, entry) }
        let pending = PendingMod(name: name, kind: kind, target: target, choices: [target], files: files, bytes: bytes,
                                 content: content, scratch: scratch)
        _ = try GameMods.add(pending, to: entry, source: source, version: version)
    }

    // Thunderstore

    func install(_ package: ThunderstorePackage, for entry: LibraryEntry) async {
        let key = "ts:" + package.id
        guard working[key] == nil else { return }
        working[key] = "Getting ready…"
        defer { working[key] = nil; changed() }
        do {
            // Dependencies first, depth-first, each once; ones already added are skipped.
            var order: [Thunderstore.Version] = []
            var seen = Set<String>()
            let have = Set(installed(entry).keys)
            let game = GameMods.gameFolder(entry)
            let bepinexThere = game.map { FileManager.default.fileExists(atPath: GameMods.resolve("BepInEx/core", in: $0).path) } ?? false
            func visit(_ name: String) async throws {
                guard seen.insert(name.lowercased()).inserted else { return }
                if name != package.id, have.contains("ts:" + name) { return }
                if Thunderstore.isLoader(name), bepinexThere, !have.contains("ts:" + name) { return }   // BepInEx set up some other way
                let version = try await Thunderstore.latest(name)
                for dependency in version.dependencies { try await visit(Thunderstore.packageName(dependency)) }
                order.append(version)
            }
            try await visit(package.id)
            guard order.count <= 60 else { throw ModSourceError("\(package.title) needs \(order.count) mods. EmuPC adds at most 60 at once.") }
            for (i, version) in order.enumerated() {
                working[key] = order.count > 1 ? "\(i + 1) of \(order.count)…" : "Downloading…"
                let scratch = GameMods.root(entry).appendingPathComponent(".fetch-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: scratch) }
                let zip = scratch.appendingPathComponent("package.zip")
                try await Self.download(version.download, to: zip)
                let unpacked = scratch.appendingPathComponent("unpacked", isDirectory: true)
                let staged = scratch.appendingPathComponent("staged", isDirectory: true)
                try await Task.detached { _ = try ItchArchive.unpack(zip, to: unpacked) }.value
                let loader = try Thunderstore.layout(unpacked, fullName: version.fullName, into: staged)
                let name = version.fullName.split(separator: "-", maxSplits: 1).last.map { String($0).replacingOccurrences(of: "_", with: " ") } ?? version.fullName
                try await Task.detached {
                    try Self.addStaged(staged, scratch: scratch, entry: entry, name: name, kind: loader ? .bepinex : .plugin,
                                       target: "", source: "ts:" + version.fullName, version: version.version)
                }.value
                LogStore.shared.log("[mod-catalog] thunderstore \(version.fullName) \(version.version) added to \(entry.title)")
            }
        } catch {
            LogStore.shared.log("[mod-catalog] thunderstore \(package.id) failed: \(error.localizedDescription)", level: .error)
            self.error = error.localizedDescription
        }
    }

    // Profile codes

    static let profileKey = "profile"

    /// Gives the game the same mods (exact versions), on/off states and settings as a
    /// friend's profile code. Thunderstore mods that aren't in the profile are turned off.
    func importProfile(_ text: String, for entry: LibraryEntry) async {
        let key = Self.profileKey
        guard working[key] == nil else { return }
        guard let code = Thunderstore.profileCode(in: text) else {
            error = "That isn't a profile code. It looks like 018e1b2c-…, the code r2modman or the Thunderstore Mod Manager gives under Export profile as code."
            return
        }
        working[key] = "Reading the code…"
        defer { working[key] = nil; changed() }
        let scratch = GameMods.root(entry).appendingPathComponent(".profile-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        do {
            let profile = try await Thunderstore.profile(code, into: scratch)
            guard profile.mods.count <= 200 else { throw ModSourceError("\(profile.name) has \(profile.mods.count) mods. EmuPC imports at most 200.") }
            LogStore.shared.log("[mod-catalog] profile \(code) \(profile.name) mods=\(profile.mods.count) for \(entry.title)")
            var addedCount = 0, kept = 0
            var failed: [String] = []
            for (i, mod) in profile.mods.enumerated() {
                let source = "ts:" + mod.name
                if installed(entry)[source]?.version == mod.version { kept += 1; continue }
                working[key] = "\(i + 1) of \(profile.mods.count)…"
                do {
                    let version = try await Thunderstore.version(mod.name, mod.version)
                    let fetch = scratch.appendingPathComponent("mod-\(i)", isDirectory: true)
                    let zip = fetch.appendingPathComponent("package.zip")
                    try await Self.download(version.download, to: zip)
                    let unpacked = fetch.appendingPathComponent("unpacked", isDirectory: true)
                    let staged = fetch.appendingPathComponent("staged", isDirectory: true)
                    try await Task.detached { _ = try ItchArchive.unpack(zip, to: unpacked) }.value
                    let loader = try Thunderstore.layout(unpacked, fullName: version.fullName, into: staged)
                    let name = mod.name.split(separator: "-", maxSplits: 1).last.map { String($0).replacingOccurrences(of: "_", with: " ") } ?? mod.name
                    try await Task.detached {
                        try Self.addStaged(staged, scratch: fetch, entry: entry, name: name, kind: loader ? .bepinex : .plugin,
                                           target: "", source: source, version: mod.version)
                    }.value
                    addedCount += 1
                } catch {
                    failed.append(mod.name.replacingOccurrences(of: "_", with: " "))
                    LogStore.shared.log("[mod-catalog] profile mod \(mod.name) \(mod.version) failed: \(error.localizedDescription)", level: .error)
                }
            }
            // On and off as in the profile; other Thunderstore mods off.
            working[key] = "Switching mods…"
            let wanted = Dictionary(profile.mods.map { ("ts:" + $0.name, $0.enabled) }, uniquingKeysWith: { a, _ in a })
            var turnedOff = 0
            for mod in GameMods.list(entry) {
                guard let source = mod.source, source.hasPrefix("ts:") else { continue }
                let on = wanted[source] ?? false
                if mod.enabled != on {
                    try GameMods.setEnabled(on, mod, entry)
                    if wanted[source] == nil { turnedOff += 1 }
                }
            }
            // Settings, as one mod that can be turned off or removed like any other.
            working[key] = "Adding settings…"
            let settings = scratch.appendingPathComponent("settings", isDirectory: true)
            let files = try Thunderstore.profileSettings(profile.folder, into: settings)
            if files > 0 {
                let source = "profile:settings"
                try await Task.detached {
                    try Self.addStaged(settings, scratch: scratch, entry: entry, name: "Settings from \(profile.name)", kind: .files,
                                       target: "", source: source, version: String(code.prefix(8)))
                }.value
            }
            var lines = ["\(profile.mods.count - failed.count) of \(profile.mods.count) mods match \(profile.name)."]
            if addedCount > 0 { lines.append("\(addedCount) added or changed to the profile's version.") }
            if kept > 0 { lines.append("\(kept) were already there.") }
            if turnedOff > 0 { lines.append("\(turnedOff) not in the profile turned off.") }
            if files > 0 { lines.append("\(files) settings file\(files == 1 ? "" : "s") added.") }
            if !failed.isEmpty { lines.append("Not on Thunderstore anymore: " + failed.prefix(6).joined(separator: ", ") + (failed.count > 6 ? " and \(failed.count - 6) more" : "") + ".") }
            notice = lines.joined(separator: " ")
        } catch {
            LogStore.shared.log("[mod-catalog] profile \(code) failed: \(error.localizedDescription)", level: .error)
            self.error = error.localizedDescription
        }
    }

    // Hollow Knight

    func install(_ mod: HollowKnightMod, all: [HollowKnightMod], api: HollowKnightMod?, for entry: LibraryEntry) async {
        let key = "hk:" + mod.name
        guard working[key] == nil else { return }
        working[key] = "Getting ready…"
        defer { working[key] = nil; changed() }
        do {
            guard let game = GameMods.gameFolder(entry), let managed = GameMods.managedFolder(game) else {
                throw ModSourceError("Hollow Knight's hollow_knight_Data/Managed folder isn't there. Install the game first.")
            }
            let have = installed(entry)
            var order: [HollowKnightMod] = []
            var seen = Set<String>()
            func visit(_ m: HollowKnightMod) throws {
                guard seen.insert(m.name).inserted else { return }
                for name in m.dependencies {
                    guard let dependency = all.first(where: { $0.name == name }) else { throw ModSourceError("\(m.displayName) needs \(name), which isn't on the list.") }
                    if have["hk:" + name] == nil { try visit(dependency) }
                }
                order.append(m)
            }
            if have["hk:api"] == nil {
                guard let api else { throw ModSourceError("The Modding API isn't on the list right now.") }
                order.append(api)
            }
            try visit(mod)
            for (i, m) in order.enumerated() {
                working[key] = order.count > 1 ? "\(i + 1) of \(order.count)…" : "Downloading…"
                let scratch = GameMods.root(entry).appendingPathComponent(".fetch-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: scratch) }
                let file = scratch.appendingPathComponent(m.link.lastPathComponent.isEmpty ? "mod.zip" : m.link.lastPathComponent)
                try await Self.download(m.link, to: file)
                let hash = try await Task.detached { try Self.sha256(file) }.value
                guard hash == m.sha256 else {
                    throw ModSourceError("\(m.displayName) didn't match the checksum on the mod list, so it wasn't added.")
                }
                let staged = scratch.appendingPathComponent("staged", isDirectory: true)
                let isAPI = m.name == "Modding API"
                if file.pathExtension.lowercased() == "dll" {
                    try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
                    try FileManager.default.moveItem(at: file, to: staged.appendingPathComponent(file.lastPathComponent))
                } else {
                    try await Task.detached { _ = try ItchArchive.unpack(file, to: staged) }.value
                }
                let target = isAPI ? managed : managed + "/Mods/" + m.name
                try await Task.detached {
                    try Self.addStaged(staged, scratch: scratch, entry: entry, name: m.displayName, kind: .files,
                                       target: target, source: isAPI ? "hk:api" : "hk:" + m.name, version: m.version)
                }.value
                LogStore.shared.log("[mod-catalog] hollow knight \(m.name) \(m.version) added (sha256 ok)")
            }
        } catch {
            LogStore.shared.log("[mod-catalog] hollow knight \(mod.name) failed: \(error.localizedDescription)", level: .error)
            self.error = error.localizedDescription
        }
    }
}
