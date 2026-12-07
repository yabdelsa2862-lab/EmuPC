// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 EmuPC contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import CryptoKit
import Foundation

// Amazon Games downloads (docs/AMAZON.md): a build is whole files, each fetched from
// <downloadUrl>/files/<hash> and checked against the manifest's SHA-256 before it
// replaces anything. Files that are already right stay: on an update, a file whose
// path and hash match the installed build and whose size matches on disk; on a
// repair, a file whose content hashes right. Finished files are journaled per build,
// so a paused or interrupted download continues where it stopped. Progress counts
// file bytes, finished plus in flight.

struct AmazonDownloadResult: Sendable {
    var installBytes: Int64
    var filesWritten: Int
    var filesKept: Int
    var bytesFetched: Int64
}

final class AmazonDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var running: [Int: (task: URLSessionDownloadTask, continuation: CheckedContinuation<URL, Error>, destination: URL)] = [:]
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpAdditionalHeaders = ["User-Agent": "AGSLauncher/1.0.0"]
        config.timeoutIntervalForRequest = 120
        config.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    static let parallel = 6

    /// A path from the manifest as components under the game folder, or nil when it
    /// would leave the folder (empty, "." or ".." parts, a drive letter).
    static func components(_ path: String) -> [String]? {
        let parts = path.split(whereSeparator: { $0 == "\\" || $0 == "/" }).map(String.init)
        guard !parts.isEmpty, !parts.contains(where: { $0 == "." || $0 == ".." || $0.contains(":") }) else { return nil }
        return parts
    }

    static func location(of file: AmazonManifestFile, in folder: URL) -> URL? {
        components(file.path).map { $0.reduce(folder) { $0.appendingPathComponent($1) } }
    }

    /// Installs `manifest` into `folder`. `previous` is the installed build's list
    /// (nil on a first install or a repair); `verifyAll` hashes every existing file.
    func install(manifest: AmazonManifest, build: String, base: URL, cookie: String?, folder: URL, previous: AmazonManifest?, verifyAll: Bool, journal: URL,
                 progress report: @escaping @Sendable (EpicDownloadProgress) -> Void) async throws -> AmazonDownloadResult {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let journalKey = SHA256.hash(data: Data((build.isEmpty ? base.path : build).utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        var done = Self.readJournal(journal, key: journalKey)
        let before = Dictionary(previous?.files.map { ($0.path.lowercased(), $0) } ?? [], uniquingKeysWith: { a, _ in a })

        // What to keep and what to fetch.
        var progress = EpicDownloadProgress()
        progress.phase = verifyAll ? .verifying : .preparing
        progress.totalBytes = verifyAll ? UInt64(manifest.files.reduce(0) { $0 + max(0, $1.size) }) : 0
        report(progress)
        var fetch: [AmazonManifestFile] = []
        var kept = 0
        for file in manifest.files {
            try Task.checkCancellation()
            guard let target = Self.location(of: file, in: folder) else { throw AmazonAPIError.manifest("path") }
            let onDisk = (try? fm.attributesOfItem(atPath: target.path)[.size] as? NSNumber)?.int64Value
            var good = false
            if onDisk == file.size {
                if verifyAll {
                    good = (try? Self.hash(target, algorithm: file.algorithm)) == file.hash
                    progress.doneBytes += UInt64(max(0, file.size)); report(progress)
                } else if done.contains(file.hashHex + " " + file.path) {
                    good = true
                } else if let old = before[file.path.lowercased()], old.hash == file.hash {
                    good = true
                }
            }
            if good { kept += 1 } else { fetch.append(file) }
        }

        let needed = fetch.reduce(Int64(0)) { $0 + max(0, $1.size) }
        if let free = EpicDownloader.freeSpace(at: folder), needed > free - (512 << 20) {
            throw EpicDownloadError.diskSpace(needed: needed - free + (512 << 20))
        }

        progress = EpicDownloadProgress()
        progress.phase = .downloading
        progress.totalBytes = UInt64(needed)
        report(progress)
        let finished = Counter()
        let started = Date()
        // Progress: finished files plus what the running transfers have received.
        let ticker = Task.detached { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self else { return }
                var p = EpicDownloadProgress()
                p.phase = .downloading
                p.totalBytes = UInt64(needed)
                p.doneBytes = UInt64(max(0, finished.value + self.inFlightBytes()))
                let elapsed = Date().timeIntervalSince(started)
                p.bytesPerSecond = elapsed > 1 ? Double(p.doneBytes) / elapsed : 0
                report(p)
            }
        }
        defer { ticker.cancel() }

        var written = 0
        try await withThrowingTaskGroup(of: AmazonManifestFile.self) { group in
            var next = 0
            func add() {
                guard next < fetch.count else { return }
                let file = fetch[next]; next += 1
                group.addTask { [self] in
                    try await self.fetch(file, base: base, cookie: cookie, folder: folder)
                    return file
                }
            }
            for _ in 0..<Self.parallel { add() }
            while let file = try await group.next() {
                written += 1
                finished.add(max(0, file.size))
                done.insert(file.hashHex + " " + file.path)
                Self.appendJournal(journal, key: journalKey, line: file.hashHex + " " + file.path)
                add()
            }
        }

        // Files of the old build that the new one no longer has.
        if let previous {
            let now = Set(manifest.files.map { $0.path.lowercased() })
            for old in previous.files where !now.contains(old.path.lowercased()) {
                if let url = Self.location(of: old, in: folder) { try? fm.removeItem(at: url) }
            }
        }
        var final = EpicDownloadProgress()
        final.phase = .finishing
        final.totalBytes = UInt64(needed); final.doneBytes = UInt64(needed)
        report(final)
        try? fm.removeItem(at: journal)
        return AmazonDownloadResult(installBytes: manifest.files.reduce(0) { $0 + max(0, $1.size) }, filesWritten: written,
                                    filesKept: kept, bytesFetched: finished.value)
    }

    /// Fetches one file to a temporary name beside it, checks its hash, then moves it in.
    private func fetch(_ file: AmazonManifestFile, base: URL, cookie: String?, folder: URL) async throws {
        guard let target = Self.location(of: file, in: folder) else { throw AmazonAPIError.manifest("path") }
        let fm = FileManager.default
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let partial = target.appendingPathExtension("emupc-part")
        let url = AmazonAPI.url(base, appending: "files/" + file.hashHex)
        var lastError: Error = AmazonAPIError.invalid("file")
        for attempt in 0..<4 {
            try Task.checkCancellation()
            if attempt > 0 { try await Task.sleep(nanoseconds: UInt64(attempt) * 2_000_000_000) }
            do {
                try? fm.removeItem(at: partial)
                _ = try await download(url, cookie: cookie, to: partial)
                let size = (try fm.attributesOfItem(atPath: partial.path)[.size] as? NSNumber)?.int64Value ?? -1
                guard size == file.size else { throw EpicDownloadError.chunk("size") }
                if file.algorithm == .sha256 {
                    guard try Self.hash(partial, algorithm: .sha256) == file.hash else { throw EpicDownloadError.chunk("hash") }
                }
                if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
                try fm.moveItem(at: partial, to: target)
                return
            } catch let error as CancellationError {
                try? fm.removeItem(at: partial); throw error
            } catch let error as URLError where error.code == .cancelled {
                try? fm.removeItem(at: partial); throw CancellationError()
            } catch let error as EpicDownloadError {
                if case .diskSpace = error { throw error }
                lastError = error
            } catch {
                lastError = error
            }
        }
        try? fm.removeItem(at: partial)
        AmazonLog.event("[amazon-download] file failed reason=\((lastError as? URLError).map { "url-\($0.code.rawValue)" } ?? String(describing: lastError))")
        throw (lastError as? EpicDownloadError) ?? EpicDownloadError.chunk((lastError as? AmazonAPIError)?.reason ?? "network")
    }

    /// SHA-256 of a file, read 1 MB at a time. SHAKE128 (not in CryptoKit) is not
    /// checked; Amazon's builds use SHA-256.
    static func hash(_ url: URL, algorithm: AmazonManifestFile.Algorithm) throws -> Data {
        guard algorithm == .sha256 else { return Data() }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return Data(hasher.finalize())
    }

    // MARK: Transfers

    private func download(_ url: URL, cookie: String?, to destination: URL) async throws -> URL {
        var request = URLRequest(url: url)
        if let cookie { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        request.timeoutInterval = 120
        let task = session.downloadTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                running[task.taskIdentifier] = (task, continuation, destination)
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func inFlightBytes() -> Int64 {
        lock.lock(); defer { lock.unlock() }
        return running.values.reduce(0) { $0 + max(0, $1.task.countOfBytesReceived) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        lock.lock()
        let entry = running[downloadTask.taskIdentifier]
        lock.unlock()
        guard let entry else { return }
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            finish(downloadTask.taskIdentifier, .failure(AmazonAPIError.http(http.statusCode)))
            return
        }
        // The file at `location` is deleted when this returns: move it now.
        do {
            try FileManager.default.moveItem(at: location, to: entry.destination)
            finish(downloadTask.taskIdentifier, .success(entry.destination))
        } catch {
            finish(downloadTask.taskIdentifier, .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(task.taskIdentifier, .failure(error)) }
    }

    private func finish(_ id: Int, _ result: Result<URL, Error>) {
        lock.lock()
        let entry = running.removeValue(forKey: id)
        lock.unlock()
        entry?.continuation.resume(with: result)
    }

    // MARK: Journal

    private static func readJournal(_ url: URL, key: String) -> Set<String> {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var lines = text.split(separator: "\n").map(String.init)
        guard lines.first == "build " + key else { return [] }
        lines.removeFirst()
        return Set(lines)
    }

    private static func appendJournal(_ url: URL, key: String, line: String) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) || readJournalHeader(url) != "build " + key {
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(("build " + key + "\n").utf8).write(to: url)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data((line + "\n").utf8))
    }

    private static func readJournalHeader(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 64) else { return nil }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").first.map(String.init)
    }
}

/// A byte total shared by the download tasks and the progress ticker.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var total: Int64 = 0
    var value: Int64 { lock.lock(); defer { lock.unlock() }; return total }
    func add(_ n: Int64) { lock.lock(); total += n; lock.unlock() }
}
