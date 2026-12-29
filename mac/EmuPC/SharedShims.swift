// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

// What the files shared with EmuPC for iPhone (app/Madeira) expect from that app.

final class LogStore: Sendable {
    static let shared = LogStore()
    enum Level { case info, success, error }
    func log(_ message: String, level: Level = .info) { Log.write(message) }
}

/// The Mac app has no madeira.cfg: every setting has its default.
enum MadeiraConfig {
    static func get(_ key: String) -> String? { nil }
    @discardableResult static func set(_ key: String, _ value: String?) -> Bool { false }
}

enum ExternalStoragePath {
    static func components(_ path: String) throws -> [String] { path.split(separator: "/").map(String.init) }
    static func native(_ relative: String, root: URL) throws -> URL { throw ExternalStorageError.unavailable }
}
/// Games on external drives are an iPhone feature; SteamCloud.swift only asks when one is set.
enum ExternalStorageError: Error { case unsafePath, unavailable }
enum ExternalStorageIdentity {
    static func verify(_ id: String, root: URL) throws { throw ExternalStorageError.unavailable }
}
enum MadeiraDock { static var prefix: URL { Paths.bottle } }

// SteamRuntimeInstaller asks these of the iPhone's in-process Wine. Engine.setUp stops
// the engine before it calls the installer, and has already made the Windows folder.
func wine_process_is_running() -> Int32 { 0 }
func wineserver_is_running() -> Int32 { 0 }
func madeira_seed_prefix_if_needed(_ path: String) {}
