// SPDX-License-Identifier: GPL-3.0-or-later

import CryptoKit
import Foundation

/// Steam Cloud saves on the Mac: what `docs/STEAM_CLOUD.md` describes for the iPhone, with
/// its comparison and transfers (`app/Madeira/SteamCloud.swift`). Only files that changed on
/// one side are copied. Anything else is a question for the person. Whatever is replaced is
/// first copied to `Paths.saveBackups`, and nothing is ever deleted in the cloud.
@MainActor final class CloudSaves {
    struct Result { var downloaded = 0, uploaded = 0, files = 0; var conflicts: [SteamCloudEntry] = [] }

    private let steam: SteamSession
    private let fetcher: SteamLibraryFetcher

    init(steam: SteamSession, fetcher: SteamLibraryFetcher) { self.steam = steam; self.fetcher = fetcher }

    /// Copies what changed on one side only. When some saves need a choice nothing is copied
    /// yet: half of one side and half of the other would not be a save.
    func sync(_ game: Game) async throws -> Result {
        let context = try await context(game)
        var (audit, plan) = try await compare(context)
        var result = Result()
        guard plan.conflicts.isEmpty else {
            Log.write("[cloud] app=\(game.id) needs a choice files=\(plan.conflicts.count)")
            result.conflicts = plan.conflicts
            return result
        }
        if !plan.download.isEmpty { result.downloaded = try await download(plan.download, context) }
        if !plan.upload.isEmpty { result.uploaded = try await upload(plan.upload, context) }
        if result.downloaded + result.uploaded > 0 { (audit, plan) = try await compare(context) }
        result.conflicts = plan.conflicts
        result.files = audit.count(.same)
        Log.write("[cloud] app=\(game.id) down=\(result.downloaded) up=\(result.uploaded) ask=\(plan.conflicts.count) same=\(result.files) unmapped=\(audit.unmapped.count)")
        return result
    }

    /// The person's answer for saves that differ, then the rest of the sync.
    func resolve(_ game: Game, _ conflicts: [SteamCloudEntry], useCloud: Bool) async throws -> Result {
        let context = try await context(game)
        Log.write("[cloud] app=\(game.id) choice=\(useCloud ? "cloud" : "mac") files=\(conflicts.count)")
        if useCloud {
            _ = try await download(conflicts, context)
        } else {
            // A save that is missing here stays missing; the cloud keeps its copy.
            let gone = conflicts.filter { $0.kind == .cloudOnly }
            record(context, Dictionary(gone.map { ($0.key, SteamCloudPlan.deletedMark + SteamCloudPlan.hex($0.cloudSHA)) }) { a, _ in a })
            let present = conflicts.filter { $0.kind != .cloudOnly }
            if !present.isEmpty { _ = try await upload(present, context) }
        }
        return try await sync(game)
    }

    /// Compares only: copies nothing in either direction and writes nothing.
    func look(_ game: Game) async throws -> (audit: SteamCloudAudit, plan: SteamCloudPlan) {
        let context = try await context(game)
        return try await compare(context, remember: false)
    }

    // MARK: Comparison

    private struct Context { var game: Game; var info: SteamAppInfo; var paths: SteamCloudPaths; var id: UInt32 }

    private func context(_ game: Game) async throws -> Context {
        steam.resume()
        try await steam.ensureConnected()
        let id = UInt32(game.id)
        guard let info = try await fetcher.fetchAppInfo(appID: id) else { throw SteamError.appInfoNotFound(id) }
        guard let user = SteamCloudPaths.userFolder(drive: Paths.driveC) else { throw EmuError("The game's save folders could not be found.") }
        let account = steam.steamID & 0xFFFF_FFFF
        let paths = SteamCloudPaths(drive: Paths.driveC, userFolder: user.url, installFolder: try Engine.gameFolder(game),
                                    remoteFolder: Paths.windowsSteam.appending(path: "userdata/\(account)/\(game.id)/remote", directoryHint: .isDirectory),
                                    steamID: steam.steamID, overrides: info.rootOverrides)
        return Context(game: game, info: info, paths: paths, id: id)
    }

    private func compare(_ context: Context, remember: Bool = true) async throws -> (SteamCloudAudit, SteamCloudPlan) {
        var request = ProtobufEncoder()
        request.writeUInt32(fieldNumber: 1, value: context.id)
        request.writeUInt64(fieldNumber: 2, value: 0) // the whole list
        let listing = try SteamCloudListing.parse(try await steam.callServiceMethod(method: .cloudGetAppFileChangelist, body: request.data, timeout: 20))
        let patterns = context.info.saveFiles, paths = context.paths
        let audit = try await Task.detached { try SteamCloudAudit.run(listing: listing, saveFiles: patterns, paths: paths) }.value
        let plan = SteamCloudPlan.make(audit: audit, baseline: baseline(context))
        if remember {
            // Valve's client shows a game only the files this list names.
            _ = SteamRemoteCache.write(appID: context.game.id, audit: audit, paths: paths)
            record(context, plan.settled)
        }
        return (audit, plan)
    }

    // MARK: Transfers

    private func download(_ entries: [SteamCloudEntry], _ context: Context) async throws -> Int {
        let backup = backupFolder(context.game).appending(path: "Mac", directoryHint: .isDirectory)
        var done = 0, settled: [String: String] = [:]
        defer { record(context, settled) }
        for entry in entries {
            try Task.checkCancellation()
            guard let place = context.paths.location(cloudPath: entry.path) else { continue }
            let file = try await cloudFile(entry, context)
            let url = try context.paths.resolve(base: place.base, parts: place.parts)
            // The question may have been open for a while: only replace the file that was compared.
            guard entry.kind == .cloudOnly ? !FileManager.default.fileExists(atPath: url.path) : SteamCloudAudit.sha1(of: url) == entry.localSHA else {
                throw EmuError("A save changed while it was being synced. Try again.")
            }
            try SteamCloudTransfer.place(file, at: url, backupTo: backup, relative: [label(entry)] + place.parts, time: entry.cloudTime)
            settled[entry.key] = SteamCloudPlan.hex(entry.cloudSHA)
            done += 1
        }
        return done
    }

    /// One cloud file, checked against the checksum of the comparison.
    private func cloudFile(_ entry: SteamCloudEntry, _ context: Context) async throws -> Data {
        var request = ProtobufEncoder()
        request.writeUInt32(fieldNumber: 1, value: context.id)
        request.writeString(fieldNumber: 2, value: entry.path)
        let info = try SteamCloudDownloadInfo.parse(try await steam.callServiceMethod(method: .cloudClientFileDownload, body: request.data, timeout: 20))
        return try await SteamCloudTransfer.fetch(info, expectedSHA: entry.cloudSHA)
    }

    private func upload(_ entries: [SteamCloudEntry], _ context: Context) async throws -> Int {
        // Steam keeps no copy of what an upload replaces, so this Mac does; without it nothing goes up.
        let backup = backupFolder(context.game).appending(path: "Steam Cloud", directoryHint: .isDirectory)
        for entry in entries where !entry.cloudSHA.isEmpty {
            guard let place = context.paths.location(cloudPath: entry.path) else { continue }
            let file = try await cloudFile(entry, context)
            let target = ([label(entry)] + place.parts).reduce(backup) { $0.appending(path: $1) }
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try file.write(to: target, options: .atomic)
        }
        var begin = ProtobufEncoder()
        begin.writeUInt32(fieldNumber: 1, value: context.id)
        begin.writeString(fieldNumber: 2, value: "EmuPC")
        for entry in entries { begin.writeString(fieldNumber: 3, value: entry.path) }
        begin.writeUInt64(fieldNumber: 5, value: Self.clientID)
        begin.writeUInt64(fieldNumber: 6, value: UInt64(context.info.buildID))
        let batch = try Self.first(try await steam.callServiceMethod(method: .cloudBeginAppUploadBatch, body: begin.data, timeout: 30))
        guard batch != 0 else { throw EmuError("Steam did not open an upload for this game.") }
        do {
            for entry in entries { try await send(entry, batch: batch, context) }
        } catch {
            await finish(batch, ok: false, context)
            throw error
        }
        await finish(batch, ok: true, context)
        return entries.count
    }

    private func send(_ entry: SteamCloudEntry, batch: UInt64, _ context: Context) async throws {
        try Task.checkCancellation()
        guard let place = context.paths.location(cloudPath: entry.path) else { throw EmuError("A save's folder could not be found.") }
        let url = try context.paths.resolve(base: place.base, parts: place.parts)
        let file = try Data(contentsOf: url)
        guard file.count <= SteamCloudTransfer.maxFileBytes else { throw EmuError("A save is too large for Steam Cloud.") }
        let sha = Data(Insecure.SHA1.hash(data: file))
        guard sha == entry.localSHA else { throw EmuError("A save changed while it was being synced. Try again.") }
        var request = ProtobufEncoder()
        request.writeUInt32(fieldNumber: 1, value: context.id)
        request.writeUInt32(fieldNumber: 2, value: UInt32(file.count))
        request.writeUInt32(fieldNumber: 3, value: UInt32(file.count))
        request.writeBytes(fieldNumber: 4, value: sha)
        request.writeUInt64(fieldNumber: 5, value: entry.localTime)
        request.writeString(fieldNumber: 6, value: entry.path)
        request.writeUInt32(fieldNumber: 7, value: 0xFFFF_FFFF) // every platform
        request.writeUInt32(fieldNumber: 9, value: steam.cellID)
        request.writeUInt64(fieldNumber: 13, value: batch)
        let answer = try SteamCloudUploadBlock.parse(try await steam.callServiceMethod(method: .cloudClientBeginFileUpload, body: request.data, timeout: 30))
        guard !answer.encrypt else { throw EmuError("Steam asked for an encrypted upload, which EmuPC cannot do.") }
        var problem: Error?
        do { try await SteamCloudTransfer.send(file, blocks: answer.blocks) } catch { problem = error }
        var commit = ProtobufEncoder()
        commit.writeBool(fieldNumber: 1, value: problem == nil)
        commit.writeUInt32(fieldNumber: 2, value: context.id)
        commit.writeBytes(fieldNumber: 3, value: sha)
        commit.writeString(fieldNumber: 4, value: entry.path)
        let committed = try Self.first(try await steam.callServiceMethod(method: .cloudClientCommitFileUpload, body: commit.data, timeout: 30)) != 0
        if let problem { throw problem }
        guard committed else { throw EmuError("Steam did not accept a save.") }
    }

    private func finish(_ batch: UInt64, ok: Bool, _ context: Context) async {
        var request = ProtobufEncoder()
        request.writeUInt32(fieldNumber: 1, value: context.id)
        request.writeUInt64(fieldNumber: 2, value: batch)
        request.writeUInt32(fieldNumber: 3, value: ok ? 1 : 2)
        _ = try? await steam.callServiceMethod(method: .cloudCompleteAppUploadBatch, body: request.data, timeout: 30)
    }

    /// Field 1 of a short answer: a batch's number, or whether a file was committed.
    private static func first(_ data: Data) throws -> UInt64 {
        var decoder = ProtobufDecoder(data), value: UInt64 = 0
        while let tag = try decoder.readTag() {
            if tag.fieldNumber == 1, tag.wireType == .varint { value = try decoder.readVarint() } else { try decoder.skip(wireType: tag.wireType) }
        }
        return value
    }

    private func label(_ entry: SteamCloudEntry) -> String { SteamCloudPaths.split(entry.path).root ?? "remote" }

    private func backupFolder(_ game: Game) -> URL {
        let name = String(game.title.map { "/\\:*?\"<>|".contains($0) ? "-" : $0 }.prefix(80)).trimmingCharacters(in: .whitespaces)
        let time = Date().formatted(.iso8601).replacingOccurrences(of: ":", with: "-")
        return Paths.saveBackups.appending(path: "\(name) (\(game.id))/\(time)", directoryHint: .isDirectory)
    }

    /// Tells this Mac's uploads from other machines'.
    private static var clientID: UInt64 {
        if let text = UserDefaults.standard.string(forKey: "cloudClient"), let id = UInt64(text) { return id }
        let id = UInt64.random(in: 1...UInt64(Int64.max))
        UserDefaults.standard.set(String(id), forKey: "cloudClient")
        return id
    }

    // MARK: What was last the same on both sides

    /// account (hashed) → game → file → SHA-1 or a mark of SteamCloudPlan.
    private typealias Record = [String: [String: [String: String]]]
    private static let recordFile = Paths.home.appending(path: "cloud-saves.json")
    private lazy var record: Record = (try? Data(contentsOf: Self.recordFile)).flatMap { try? JSONDecoder().decode(Record.self, from: $0) } ?? [:]

    private func account(_ context: Context) -> String {
        SHA256.hash(data: Data("emupc-\(context.paths.steamID)".utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
    private func baseline(_ context: Context) -> [String: String] { record[account(context)]?[String(context.id)] ?? [:] }

    private func record(_ context: Context, _ settled: [String: String]) {
        guard !settled.isEmpty else { return }
        record[account(context), default: [:]][String(context.id), default: [:]].merge(settled) { $1 }
        try? JSONEncoder().encode(record).write(to: Self.recordFile, options: .atomic)
    }
}
