// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Where EmuPC keeps everything. EMUPC_HOME moves it (the setup test uses that).
enum Paths {
    static let home: URL = {
        if let path = ProcessInfo.processInfo.environment["EMUPC_HOME"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return URL.applicationSupportDirectory.appending(path: "EmuPC", directoryHint: .isDirectory)
    }()
    static let downloads = home.appending(path: "Downloads", directoryHint: .isDirectory)
    static let engine = home.appending(path: "Engine", directoryHint: .isDirectory)
    static let runtime = engine.appending(path: "runtime", directoryHint: .isDirectory)
    static let bottle = home.appending(path: "Bottle", directoryHint: .isDirectory)
    static let driveC = bottle.appending(path: "drive_c", directoryHint: .isDirectory)
    static let windowsSteam = driveC.appending(path: "Program Files (x86)/Steam", directoryHint: .isDirectory)
    /// Saves that a sync replaced, by game and time.
    static let saveBackups = home.appending(path: "Save Backups", directoryHint: .isDirectory)
    static let log = home.appending(path: "EmuPC.log")
    static let macSteam = URL.applicationSupportDirectory.appending(path: "Steam", directoryHint: .isDirectory)
}

struct EmuError: LocalizedError {
    var errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

/// EmuPC's own log. No account names, ids or tokens go in it.
enum Log {
    private static let queue = DispatchQueue(label: "emupc.log")

    static func write(_ text: String) {
        queue.async {
            let line = Date().formatted(.iso8601) + " " + text + "\n"
            try? FileManager.default.createDirectory(at: Paths.home, withIntermediateDirectories: true)
            if let handle = try? FileHandle(forWritingTo: Paths.log) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(line.utf8))
            } else {
                try? Data(line.utf8).write(to: Paths.log)
            }
        }
    }
}

/// The last part of a text file: Steam's logs grow, and only their end matters.
func tail(of url: URL, bytes: UInt64 = 256 << 10) -> String {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
    defer { try? handle.close() }
    let end = (try? handle.seekToEnd()) ?? 0
    try? handle.seek(toOffset: end > bytes ? end - bytes : 0)
    return String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
}
