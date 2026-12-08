// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// EmuPC mods: Game details › Mods. The player picks a .zip, .7z, a single .dll or a
// folder; EmuPC unpacks it, works out where in the game's folder it belongs, and
// copies it in. Every game file a mod replaces is kept (backup/) and put back when
// the mod is turned off or removed. Before each start, turned-on mods are checked:
// a file a game update or repair put back is replaced again (and the new game file
// becomes the kept one), and a missing file is copied in. Files the mod added and
// the game later changed (a mod's own settings) are left alone.
//
// Where a mod goes:
// - BepInEx (a BepInEx folder, winhttp.dll or doorstop_config.ini at the top): the
//   game's folder, and winhttp=n,b in WINEDLLOVERRIDES at launch
//   (MADEIRA_MOD_DLLOVERRIDES, WineProcessBridge.m).
// - Otherwise the game folder or subfolder (up to 4 levels) whose names match most of
//   the mod's top-level names: a Hollow Knight Modding API zip (Assembly-CSharp.dll and
//   friends) lands in hollow_knight_Data/Managed.
// - Only .dll files and no match: BepInEx/plugins/<mod> when BepInEx is there, else
//   <Game>_Data/Managed/Mods/<mod> when that folder is there, else the game folder.
// The player can change the folder before adding.
//
// Kept in Application Support/Madeira/mods/<entry id>/: mods.json, and per mod
// <id>/files (the mod as added) and <id>/backup (the game files it replaced).
// Log tag: [mods].

struct GameMod: Codable, Identifiable, Hashable {
    enum Kind: String, Codable { case bepinex, plugin, files }
    var id = UUID()
    var name: String
    var kind: Kind
    /// Where the files go, relative to the game's folder ("" is the folder itself).
    var target: String
    var enabled = true
    var added = Date()
    /// The mod's files, relative to `target`, "/" separators.
    var files: [String]
    /// The files that replaced one of the game's (kept in backup/).
    var replaced: [String] = []
    var bytes: Int64
    /// Where it came from, when EmuPC fetched it (ModCatalog.swift): "ts:<Namespace-Name>"
    /// for Thunderstore, "hk:<Name>" for the Hollow Knight mod list, "hk:api" for its
    /// Modding API. Nil for a mod added by hand.
    var source: String?
    var version: String?
}

/// A mod that was picked and unpacked, before the player adds it.
struct PendingMod: Identifiable {
    let id = UUID()
    var name: String
    var kind: GameMod.Kind
    var target: String
    var choices: [String]
    var files: [String]
    var bytes: Int64
    /// The folder holding the mod's files (inside `scratch`).
    let content: URL
    /// Removed when the mod is added or cancelled.
    let scratch: URL
}

struct GameModError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum GameMods {
    private static var fm: FileManager { .default }
    private static let ignored: Set<String> = [".ds_store", "__macosx", "thumbs.db", "desktop.ini"]
    /// Names that say nothing about where a mod goes.
    private static let generic: Set<String> = ["readme", "readme.txt", "readme.md", "license", "license.txt", "license.md",
                                               "changelog", "changelog.txt", "changelog.md", "manifest.json", "icon.png"]

    // MARK: Storage

    static func root(_ entry: LibraryEntry) -> URL {
        fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Madeira/mods/\(entry.id.uuidString)", isDirectory: true)
    }

    private static func folder(_ mod: GameMod, _ entry: LibraryEntry) -> URL {
        root(entry).appendingPathComponent(mod.id.uuidString, isDirectory: true)
    }

    static func list(_ entry: LibraryEntry) -> [GameMod] {
        guard let data = try? Data(contentsOf: root(entry).appendingPathComponent("mods.json")),
              let mods = try? JSONDecoder().decode([GameMod].self, from: data) else { return [] }
        return mods
    }

    static func save(_ mods: [GameMod], _ entry: LibraryEntry) throws {
        try fm.createDirectory(at: root(entry), withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(mods).write(to: root(entry).appendingPathComponent("mods.json"), options: .atomic)
    }

    // MARK: Paths

    /// The folder the game's program is in.
    static func gameFolder(_ entry: LibraryEntry) -> URL? {
        let url = LibraryModel.drive.appendingPathComponent(entry.relativePath).resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return nil }
        return isDirectory.boolValue ? url : url.deletingLastPathComponent()
    }

    /// `relative` under `base`, each part matched without case to what is there, as
    /// Windows sees drive_c.
    static func resolve(_ relative: String, in base: URL) -> URL {
        var url = base
        for part in relative.split(separator: "/").map(String.init) {
            let names = (try? fm.contentsOfDirectory(atPath: url.path)) ?? []
            url.appendPathComponent(names.first { $0.caseInsensitiveCompare(part) == .orderedSame } ?? part)
        }
        return url
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private static func children(_ url: URL) -> [String] {
        ((try? fm.contentsOfDirectory(atPath: url.path)) ?? [])
            .filter { !ignored.contains($0.lowercased()) && !$0.hasPrefix("._") }
            .sorted()
    }

    /// Every file under `folder`, relative, "/" separators.
    static func files(in folder: URL) -> (files: [String], bytes: Int64) {
        let base = folder.resolvingSymlinksInPath().standardizedFileURL.path
        var out: [String] = []; var bytes: Int64 = 0
        guard let walker = fm.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else { return ([], 0) }
        for case let url as URL in walker {
            let name = url.lastPathComponent
            if ignored.contains(name.lowercased()) || name.hasPrefix("._") { walker.skipDescendants(); continue }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true else { continue }
            let path = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard path.hasPrefix(base + "/") else { continue }
            out.append(String(path.dropFirst(base.count + 1)))
            bytes += Int64(values?.fileSize ?? 0)
        }
        return (out.sorted(), bytes)
    }

    /// `<Game>_Data/Managed` (Unity's .NET folder) in the game folder, as a relative path.
    static func managedFolder(_ game: URL) -> String? {
        for name in children(game) where name.lowercased().hasSuffix("_data") {
            if let managed = children(game.appendingPathComponent(name)).first(where: { $0.lowercased() == "managed" }),
               isDirectory(game.appendingPathComponent(name).appendingPathComponent(managed)) {
                return name + "/" + managed
            }
        }
        return nil
    }

    private static func existing(_ relative: String, in game: URL) -> String? {
        let url = resolve(relative, in: game)
        guard isDirectory(url) else { return nil }
        return String(url.standardizedFileURL.path.dropFirst(game.standardizedFileURL.path.count + 1))
    }

    /// The folder (relative to the game folder) whose names match most of `names`:
    /// the game folder and its subfolders, 4 levels down.
    private static func bestMatch(_ names: [String], in game: URL) -> String? {
        let wanted = Set(names.map { $0.lowercased() }).subtracting(generic)
        guard !wanted.isEmpty else { return nil }
        var best: (score: Int, depth: Int, path: String)?
        var queue: [(URL, String, Int)] = [(game, "", 0)]
        var seen = 0
        while !queue.isEmpty, seen < 4000 {
            let (url, path, depth) = queue.removeFirst(); seen += 1
            let here = children(url)
            let score = here.reduce(0) { $0 + (wanted.contains($1.lowercased()) ? 1 : 0) }
            if score > 0, best == nil || score > best!.score || (score == best!.score && depth < best!.depth) {
                best = (score, depth, path)
            }
            guard depth < 4 else { continue }
            for name in here where isDirectory(url.appendingPathComponent(name)) {
                queue.append((url.appendingPathComponent(name), path.isEmpty ? name : path + "/" + name, depth + 1))
            }
        }
        return best?.path
    }

    // MARK: Adding

    /// Unpacks or copies what the player picked and works out where it goes.
    static func prepare(_ picked: URL, for entry: LibraryEntry) throws -> PendingMod {
        guard let game = gameFolder(entry) else { throw GameModError("The game's folder isn't there. Install the game first.") }
        let access = picked.startAccessingSecurityScopedResource()
        defer { if access { picked.stopAccessingSecurityScopedResource() } }
        let scratch = root(entry).appendingPathComponent(".incoming-\(UUID().uuidString)", isDirectory: true)
        var content = scratch.appendingPathComponent("content", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        do {
            let ext = picked.pathExtension.lowercased()
            if isDirectory(picked) {
                try fm.copyItem(at: picked, to: content)
            } else if ext == "dll" {
                try fm.createDirectory(at: content, withIntermediateDirectories: true)
                try fm.copyItem(at: picked, to: content.appendingPathComponent(picked.lastPathComponent))
            } else if try ItchArchive.unpackAny(picked, to: content) == nil {
                throw GameModError("EmuPC can add a .zip or .7z, a single .dll, or a folder.")
            }
            // A mod zipped inside its own folder ("MyMod/...") goes in without it,
            // unless the game has a folder of that name (then it's part of the layout).
            var wrapper: String?
            while true {
                let top = children(content)
                guard top.count == 1, isDirectory(content.appendingPathComponent(top[0])),
                      top[0].lowercased() != "bepinex", existing(top[0], in: game) == nil else { break }
                content.appendPathComponent(top[0], isDirectory: true)
                wrapper = top[0]
            }
            let (list, bytes) = files(in: content)
            guard !list.isEmpty else { throw GameModError("There are no files in this mod.") }
            let top = children(content)
            let lower = Set(top.map { $0.lowercased() })
            // The mod's own folder name ("HollowPoint") reads better than the download's.
            var name = wrapper ?? (isDirectory(picked) ? picked.lastPathComponent : picked.deletingPathExtension().lastPathComponent)
            if name.isEmpty { name = "Mod" }
            let safe = name.replacingOccurrences(of: "/", with: "-")
            let plugins = existing("BepInEx/plugins", in: game)
            let managed = managedFolder(game)
            let managedMods = managed.flatMap { existing($0 + "/Mods", in: game) }
            let onlyDLLs = top.allSatisfy { $0.lowercased().hasSuffix(".dll") || generic.contains($0.lowercased()) }
            var kind = GameMod.Kind.files
            var target = ""
            if lower.contains("bepinex") || lower.contains("winhttp.dll") || lower.contains("doorstop_config.ini") {
                kind = .bepinex
            } else if let match = bestMatch(top, in: game) {
                target = match
            } else if onlyDLLs, let plugins {
                kind = .plugin; target = plugins + "/" + safe
            } else if onlyDLLs, let managedMods {
                target = managedMods + "/" + safe
            }
            var choices = [target, ""]
            if let plugins { choices.append(plugins + "/" + safe) }
            if let managed { choices.append(managed) }
            if let managedMods { choices.append(managedMods + "/" + safe) }
            var unique: [String] = []
            for choice in choices where !unique.contains(where: { $0.caseInsensitiveCompare(choice) == .orderedSame }) { unique.append(choice) }
            LogStore.shared.log("[mods] picked \(picked.lastPathComponent): files=\(list.count) bytes=\(bytes) kind=\(kind.rawValue) target=\(target.isEmpty ? "." : target)")
            return PendingMod(name: name, kind: kind, target: target, choices: unique, files: list, bytes: bytes,
                              content: content, scratch: scratch)
        } catch {
            try? fm.removeItem(at: scratch)
            throw error
        }
    }

    static func discard(_ pending: PendingMod) { try? fm.removeItem(at: pending.scratch) }

    /// Adds the mod and copies it into the game.
    static func add(_ pending: PendingMod, to entry: LibraryEntry, source: String? = nil, version: String? = nil) throws -> GameMod {
        defer { discard(pending) }
        var kind = pending.kind
        if kind != .bepinex, source == nil { kind = pending.target.lowercased().hasPrefix("bepinex/plugins") ? .plugin : .files }
        var mod = GameMod(name: pending.name.trimmingCharacters(in: .whitespaces).isEmpty ? "Mod" : pending.name,
                          kind: kind, target: pending.target, files: pending.files, bytes: pending.bytes,
                          source: source, version: version)
        let dir = folder(mod, entry)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            try fm.moveItem(at: pending.content, to: dir.appendingPathComponent("files", isDirectory: true))
            try apply(&mod, entry, launch: false)
            var mods = list(entry); mods.append(mod)
            try save(mods, entry)
        } catch {
            try? unapply(mod, entry)
            try? fm.removeItem(at: dir)
            throw error
        }
        LogStore.shared.log("[mods] added \(mod.name) to \(entry.title): files=\(mod.files.count) replaced=\(mod.replaced.count) target=\(mod.target.isEmpty ? "." : mod.target)")
        return mod
    }

    // MARK: Turning on and off

    private static func same(_ a: URL, _ b: URL) -> Bool {
        let sa = (try? a.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        let sb = (try? b.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        guard let sa, sa == sb else { return false }
        return sa > 256 << 20 || fm.contentsEqual(atPath: a.path, andPath: b.path)
    }

    /// Copies the mod's files in. `launch`: only what is missing, or a replaced game
    /// file that changed since (an update or repair). Returns the files copied.
    @discardableResult
    static func apply(_ mod: inout GameMod, _ entry: LibraryEntry, launch: Bool) throws -> Int {
        guard let game = gameFolder(entry) else { throw GameModError("The game's folder isn't there.") }
        let dir = folder(mod, entry)
        let base = resolve(mod.target, in: game)
        var replaced = Set(mod.replaced)
        var copied = 0
        for rel in mod.files {
            let source = dir.appendingPathComponent("files").appendingPathComponent(rel)
            let destination = resolve(rel, in: base)
            let exists = fm.fileExists(atPath: destination.path)
            if launch, exists, !replaced.contains(rel) || same(source, destination) { continue }
            if exists {
                if !launch, same(source, destination), replaced.contains(rel) { continue }
                // The game's file (a newer one after an update) is kept to put back.
                let backup = dir.appendingPathComponent("backup").appendingPathComponent(rel)
                try fm.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: backup.path) { try fm.removeItem(at: backup) }
                try fm.copyItem(at: destination, to: backup)
                try fm.removeItem(at: destination)
                replaced.insert(rel)
            } else {
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            try fm.copyItem(at: source, to: destination)
            copied += 1
        }
        mod.replaced = mod.files.filter { replaced.contains($0) }
        return copied
    }

    /// Takes the mod's files out and puts the game's own back.
    static func unapply(_ mod: GameMod, _ entry: LibraryEntry) throws {
        guard let game = gameFolder(entry) else { return }
        let dir = folder(mod, entry)
        let base = resolve(mod.target, in: game)
        let replaced = Set(mod.replaced)
        for rel in mod.files {
            let destination = resolve(rel, in: base)
            let backup = dir.appendingPathComponent("backup").appendingPathComponent(rel)
            if fm.fileExists(atPath: backup.path) {
                if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
                try fm.moveItem(at: backup, to: destination)
            } else if !replaced.contains(rel), fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
        }
        // Folders the mod made, now empty, go too (never the game folder itself).
        let stop = game.standardizedFileURL.path
        for rel in mod.files {
            var url = resolve(rel, in: base).deletingLastPathComponent().standardizedFileURL
            while url.path.hasPrefix(stop + "/"), (try? fm.contentsOfDirectory(atPath: url.path))?.isEmpty == true {
                try? fm.removeItem(at: url)
                url = url.deletingLastPathComponent().standardizedFileURL
            }
        }
        try? fm.removeItem(at: dir.appendingPathComponent("backup"))
    }

    static func setEnabled(_ on: Bool, _ mod: GameMod, _ entry: LibraryEntry) throws {
        var mods = list(entry)
        guard let i = mods.firstIndex(where: { $0.id == mod.id }), mods[i].enabled != on else { return }
        if on { try apply(&mods[i], entry, launch: false) } else { try unapply(mods[i], entry); mods[i].replaced = [] }
        mods[i].enabled = on
        try save(mods, entry)
        LogStore.shared.log("[mods] \(mod.name) \(on ? "on" : "off") for \(entry.title)")
    }

    static func remove(_ mod: GameMod, _ entry: LibraryEntry) throws {
        var mods = list(entry)
        guard let i = mods.firstIndex(where: { $0.id == mod.id }) else { return }
        if mods[i].enabled { try unapply(mods[i], entry) }
        try? fm.removeItem(at: folder(mods[i], entry))
        mods.remove(at: i)
        try save(mods, entry)
        LogStore.shared.log("[mods] removed \(mod.name) from \(entry.title)")
    }

    // MARK: Launch

    /// Before a start: turned-on mods are put back where an update or repair removed
    /// them, and the DLL overrides they need are set (or cleared for other games).
    @MainActor static func prepareLaunch(_ entry: LibraryEntry) {
        var mods = list(entry)
        var overrides: [String] = []
        var changed = false
        for i in mods.indices where mods[i].enabled {
            do {
                let before = mods[i].replaced
                let copied = try apply(&mods[i], entry, launch: true)
                if copied > 0 { LogStore.shared.log("[mods] \(mods[i].name): \(copied) files copied in again before the start") }
                changed = changed || copied > 0 || before != mods[i].replaced
            } catch {
                LogStore.shared.log("[mods] \(mods[i].name) not checked: \(error.localizedDescription)", level: .error)
            }
            if mods[i].kind == .bepinex, !overrides.contains("winhttp=n,b") { overrides.append("winhttp=n,b") }
        }
        if changed { try? save(mods, entry) }
        if overrides.isEmpty {
            unsetenv("MADEIRA_MOD_DLLOVERRIDES")
        } else {
            setenv("MADEIRA_MOD_DLLOVERRIDES", overrides.joined(separator: ";"), 1)
            LogStore.shared.log("[mods] \(entry.title): \(mods.filter(\.enabled).count) on, overrides \(overrides.joined(separator: ";"))")
        }
    }

    static func place(_ target: String) -> String {
        target.isEmpty ? "Game folder" : "Game folder › " + target.split(separator: "/").joined(separator: " › ")
    }
}

// MARK: - Game details › Mods

struct GameModsSection: View {
    let entry: LibraryEntry
    /// EmuPC: the Mods tab's look (a card of rows) instead of a Form section.
    var card = false
    @State private var mods: [GameMod] = []
    @State private var pending: PendingMod?
    @State private var working = false
    @State private var failure: String?
    @State private var removing: GameMod?
    @State private var running = wine_process_is_running() != 0
    @ObservedObject private var installer = ModInstaller.shared

    private var note: String {
        running
            ? "Close the game that's running to change mods."
            : "Choose a .zip, .7z, .dll or folder. EmuPC puts it in the right folder and keeps any game file it replaces, to put back when you turn the mod off. Turned-on mods are added again after the game updates. BepInEx mods work too."
    }

    @ViewBuilder private var content: some View {
        if card {
            VStack(alignment: .leading, spacing: 8) {
                VStack(spacing: 0) {
                    ForEach(Array(mods.enumerated()), id: \.element.id) { i, mod in
                        HStack(spacing: 14) {
                            ModGlyph(title: mod.name, icon: ModGlyph.icon(mod), size: 46)
                                .saturation(mod.enabled ? 1 : 0).opacity(mod.enabled ? 1 : 0.6)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(mod.name).font(.body.weight(.semibold)).lineLimit(1)
                                Text(detail(mod)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Toggle(mod.name, isOn: Binding(get: { mod.enabled }, set: { toggle(mod, $0) }))
                                .labelsHidden()
                                .disabled(working || running)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .contentShape(Rectangle())
                        .contextMenu { Button("Remove", systemImage: "trash", role: .destructive) { removing = mod } }
                        Divider().padding(.leading, mods.isEmpty ? 0 : 74)
                    }
                    Button { pick() } label: {
                        HStack(spacing: 14) {
                            Image(systemName: working ? "hourglass" : "plus").font(.body.weight(.bold)).foregroundStyle(.tint)
                                .frame(width: 46, height: 46)
                                .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(working ? "Adding…" : "Add from Files").font(.body.weight(.semibold)).foregroundStyle(.primary)
                                Text(".zip, .7z, .dll or a folder").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(working || running)
                }
                .modCard()
                Text(mods.isEmpty || running ? note : "Touch and hold a mod to remove it.")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 4)
            }
        } else {
            Section {
                ForEach(mods) { mod in
                    Toggle(isOn: Binding(get: { mod.enabled }, set: { toggle(mod, $0) })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mod.name)
                            Text(detail(mod)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(working || running)
                    .swipeActions { Button("Remove", role: .destructive) { removing = mod } }
                    .contextMenu { Button("Remove", systemImage: "trash", role: .destructive) { removing = mod } }
                }
                Button { pick() } label: {
                    if working { Label("Adding…", systemImage: "hourglass") } else { Label("Add a Mod", systemImage: "plus.circle") }
                }
                .disabled(working || running)
            } footer: {
                Text(note)
            }
        }
    }

    var body: some View {
        content
        .sheet(item: $pending) { mod in
            GameModAddSheet(pending: mod, gameTitle: entry.title) { chosen in
                pending = nil
                guard let chosen else { GameMods.discard(mod); return }
                working = true
                Task.detached {
                    do {
                        _ = try GameMods.add(chosen, to: entry)
                        await MainActor.run { working = false; ModInstaller.shared.changed() }
                    } catch {
                        await MainActor.run { working = false; failure = error.localizedDescription; reload() }
                    }
                }
            }
            .interactiveDismissDisabled()
        }
        .confirmationDialog(removing.map { "Remove \($0.name)?" } ?? "", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible) {
            Button("Remove Mod", role: .destructive) {
                guard let mod = removing else { return }
                removing = nil
                do { try GameMods.remove(mod, entry) } catch { failure = error.localizedDescription }
                ModInstaller.shared.changed()
            }
            Button("Cancel", role: .cancel) { removing = nil }
        } message: {
            Text("The mod's files come out of the game and the game's own files go back.")
        }
        .alert("Mods", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(failure ?? "") }
        .onAppear { reload() }
        .onChange(of: installer.revision) { reload() }
    }

    private func reload() {
        mods = GameMods.list(entry)
        running = wine_process_is_running() != 0
    }

    private func detail(_ mod: GameMod) -> String {
        let size = ByteCountFormatter.string(fromByteCount: mod.bytes, countStyle: .file)
        let version = mod.version.map { $0.isEmpty ? "" : " " + $0 } ?? ""
        if let source = mod.source {
            if source.hasPrefix("profile:") { return "\(mod.files.count) settings files · " + ByteCountFormatter.string(fromByteCount: mod.bytes, countStyle: .file) }
            let from = source.hasPrefix("ts:") ? "Thunderstore" : "Hollow Knight list"
            return (mod.kind == .bepinex ? "BepInEx · " : "") + from + version + " · " + size
        }
        let kind = mod.kind == .bepinex ? "BepInEx" : mod.kind == .plugin ? "BepInEx plugin" : "\(mod.files.count) file\(mod.files.count == 1 ? "" : "s")"
        return kind + " · " + GameMods.place(mod.target) + " · " + size
    }

    private func toggle(_ mod: GameMod, _ on: Bool) {
        do { try GameMods.setEnabled(on, mod, entry) } catch { failure = error.localizedDescription }
        ModInstaller.shared.changed()
    }

    private func pick() {
        var types: [UTType] = [.zip, .folder]
        if let sevenZip = UTType(filenameExtension: "7z") { types.append(sevenZip) }
        if let dll = UTType(filenameExtension: "dll") { types.append(dll) }
        DocumentPicker.present(types: types) { url in
            guard let url else { return }
            working = true
            Task.detached {
                do {
                    let prepared = try GameMods.prepare(url, for: entry)
                    await MainActor.run { working = false; pending = prepared }
                } catch {
                    await MainActor.run { working = false; failure = error.localizedDescription }
                }
            }
        }
    }
}

/// What a picked mod is and where it goes, before it's added.
struct GameModAddSheet: View {
    @State var pending: PendingMod
    let gameTitle: String
    let done: (PendingMod?) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section { TextField("Name", text: $pending.name) } header: { Text("Name") }
                Section {
                    LabeledContent("Type", value: pending.kind == .bepinex ? "BepInEx (mod loader)" : pending.target.lowercased().hasPrefix("bepinex/plugins") ? "BepInEx plugin" : "Game files")
                    LabeledContent("Files", value: "\(pending.files.count) · " + ByteCountFormatter.string(fromByteCount: pending.bytes, countStyle: .file))
                }
                Section {
                    Picker("Goes into", selection: $pending.target) {
                        ForEach(pending.choices, id: \.self) { Text(GameMods.place($0)).tag($0) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } header: { Text("Goes into") } footer: {
                    Text(pending.kind == .bepinex
                         ? "BepInEx goes next to the game's program. EmuPC also tells Wine to load its winhttp.dll when this game starts."
                         : "EmuPC picked the folder whose files match the mod's. If the mod's instructions name another folder, pick it here.")
                }
                Section {
                    ForEach(pending.files.prefix(8), id: \.self) { Text($0).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle) }
                    if pending.files.count > 8 { Text("and \(pending.files.count - 8) more").font(.caption).foregroundStyle(.secondary) }
                } header: { Text("Files") }
            }
            .navigationTitle("Add to \(gameTitle)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { done(nil) } }
                ToolbarItem(placement: .confirmationAction) { Button("Add") { done(pending) } }
            }
        }
    }
}
