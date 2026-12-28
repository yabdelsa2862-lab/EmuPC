// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

// What the files shared with EmuPC for iPhone (app/Madeira) expect from that app.

final class LogStore: Sendable {
    static let shared = LogStore()
    func log(_ message: String) { Log.write(message) }
}

/// The Mac app has no madeira.cfg: every setting has its default.
enum MadeiraConfig {
    static func get(_ key: String) -> String? { nil }
    @discardableResult static func set(_ key: String, _ value: String?) -> Bool { false }
}

enum ExternalStoragePath {
    static func components(_ path: String) throws -> [String] { path.split(separator: "/").map(String.init) }
}

// SteamRuntimeInstaller asks these of the iPhone's in-process Wine. Engine.setUp stops
// the engine before it calls the installer, and has already made the Windows folder.
func wine_process_is_running() -> Int32 { 0 }
func wineserver_is_running() -> Int32 { 0 }
func madeira_seed_prefix_if_needed(_ path: String) {}
