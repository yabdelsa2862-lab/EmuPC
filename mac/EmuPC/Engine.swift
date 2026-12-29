// SPDX-License-Identifier: GPL-3.0-or-later

import CryptoKit
import Foundation

/// EmuPC's engine: Wine with DXMT, and Valve's Steam client library.
///
/// The player never meets any of it. There is no Steam window: a small host without
/// one (madeira-dock, as in EmuPC for iPhone) loads Valve's own client library, signs
/// in with the player's Steam sign-in, and asks Valve's client to start the game.
enum Engine {
    static let wine = Paths.runtime.appending(path: "bin/wine")
    static let server = Paths.runtime.appending(path: "bin/wineserver")
    static let steamExe = Paths.windowsSteam.appending(path: "steam.exe")
    static let host = Paths.driveC.appending(path: "windows/system32/dockhost.exe")
    /// The program every game runs in. The Dock and the menu bar show its file name.
    private static let loader = Paths.runtime.appending(path: "lib/wine/x86_64-unix/Game")
    private static let steamClient = Paths.windowsSteam.appending(path: "steamclient64.dll")

    static var isReady: Bool {
        [loader, steamExe, steamClient, host].allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
    }

    // MARK: Processes

    static func environment(_ extra: [String: String] = [:]) -> [String: String] {
        // Not the app's whole environment: only what the engine needs.
        let own = ProcessInfo.processInfo.environment
        var values = ["WINEPREFIX": Paths.bottle.path, "WINEDEBUG": "-all", "MVK_CONFIG_LOG_LEVEL": "0",
                      "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        for key in ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG"] { values[key] = own[key] }
        return values.merging(extra) { $1 }
    }

    static func process(_ program: URL, _ arguments: [String], folder: URL? = nil, extra: [String: String] = [:], log: URL? = nil) throws -> Process {
        let process = Process()
        process.executableURL = program
        process.arguments = arguments
        process.environment = environment(extra)
        process.currentDirectoryURL = folder
        process.standardInput = FileHandle.nullDevice
        var output = FileHandle.nullDevice
        if let log {
            try? Data().write(to: log)
            output = try FileHandle(forWritingTo: log)
        }
        process.standardOutput = output
        process.standardError = output
        return process
    }

    /// Runs a program to its end. Cancelling the task ends the program.
    @discardableResult
    static func run(_ program: URL, _ arguments: [String], folder: URL? = nil) async throws -> Int32 {
        let process = try process(program, arguments, folder: folder)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Int32, Error>) in
                process.terminationHandler = { done.resume(returning: $0.terminationStatus) }
                do { try process.run() } catch { process.terminationHandler = nil; done.resume(throwing: error) }
            }
        } onCancel: { if process.isRunning { process.terminate() } }
    }

    static func stopEverything() async {
        guard FileManager.default.fileExists(atPath: server.path) else { return }
        _ = try? await run(server, ["-k"])
        _ = try? await run(server, ["-w"])
        Log.write("[engine] stopped")
    }

    static func gameFolder(_ game: Game) throws -> URL {
        let name = game.installDir
        guard !name.isEmpty, !name.contains("/"), !name.contains("\\"), name != "..", name != "." else {
            throw EmuError("Steam does not say where \(game.title) installs.")
        }
        return Paths.windowsSteam.appending(path: "steamapps/common/\(name)", directoryHint: .isDirectory)
    }

    // MARK: Playing

    private static let report = Paths.driveC.appending(path: "madeira-dock.txt")
    private static let transfer = Paths.home.appending(path: "Private/launch.auth")

    /// The one-use sign-in for one start: the host deletes the file as it opens it.
    /// The format is madeira-dock's MDOCK001 (madeira-dock/README.md, "Credentials").
    static func transferData(account: String, token: String, app: Int) throws -> Data {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        var body = parts.count == 3 ? parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") : ""
        body += String(repeating: "=", count: (4 - body.count % 4) % 4)
        guard let json = Data(base64Encoded: body).flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any],
              let id = (json["sub"] as? String).flatMap(UInt64.init), let app = UInt32(exactly: app),
              (1...64).contains(account.utf8.count), (1...8192).contains(token.utf8.count) else {
            throw EmuError("Your Steam sign-in needs renewing. Sign in again.")
        }
        var data = Data("MDOCK001".utf8)
        withUnsafeBytes(of: id.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: app.littleEndian) { data.append(contentsOf: $0) }
        for count in [account.utf8.count, token.utf8.count] { withUnsafeBytes(of: UInt16(count).littleEndian) { data.append(contentsOf: $0) } }
        return data + Data(account.utf8) + Data(token.utf8)
    }

    static func discardTransfer() { try? FileManager.default.removeItem(at: transfer) }

    /// Wine points a Windows user's Documents, Desktop and so on at the person's own folders.
    /// Games get their own instead. Only the links go; nothing in the real folders is touched.
    static func separateFolders(drive: URL = Paths.driveC) throws {
        let fm = FileManager.default
        for user in (try? fm.contentsOfDirectory(at: drive.appending(path: "users"), includingPropertiesForKeys: nil)) ?? [] {
            for folder in (try? fm.contentsOfDirectory(at: user, includingPropertiesForKeys: [.isSymbolicLinkKey])) ?? []
            where try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
                try fm.removeItem(at: folder)
                try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            }
        }
    }

    static func play(_ game: Game, option: LaunchOption, custom: Bool, arguments: String, hud: Bool, account: String, token: String) throws -> Process {
        let fm = FileManager.default
        guard fm.fileExists(atPath: try gameFolder(game).path) else { throw EmuError("\(game.title)'s files are missing. Remove the game and install it again.") }
        discardTransfer()
        try? fm.removeItem(at: report)
        try fm.createDirectory(at: transfer.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard fm.createFile(atPath: transfer.path, contents: try transferData(account: account, token: token, app: game.id), attributes: [.posixPermissions: 0o600]) else {
            throw EmuError("EmuPC could not prepare your Steam sign-in.")
        }
        var extra = [
            "MADEIRA_STEAM_HOST_PROBE": "1", "MADEIRA_STEAM_HOST_SESSION": "1", "MADEIRA_STEAM_HOST_LOGIN": "1", "MADEIRA_STEAM_HOST_LAUNCH": "1",
            "MADEIRA_STEAM_HOST_APPID": String(game.id), "MADEIRA_STEAM_HOST_LAUNCH_OPTION": String(option.key),
            "MADEIRA_STEAM_HOST_CLIENT_DIR": SteamRuntimeFiles.windowsRoot,
            "MADEIRA_STEAM_HOST_EXPECTED_INSTALL": SteamRuntimeFiles.windowsRoot + "\\steamapps\\common\\" + game.installDir,
            "MADEIRA_STEAM_HOST_LOG": "C:\\madeira-dock.txt",
            "MADEIRA_DOCK_AUTH_FILE": "\\\\?\\unix" + transfer.path.replacingOccurrences(of: "/", with: "\\"),
        ]
        if !arguments.isEmpty { extra["MADEIRA_STEAM_HOST_ARGUMENTS"] = arguments }
        if custom { extra["MADEIRA_STEAM_HOST_CEG"] = "1" }
        if hud { extra["EMUPC_FPS"] = "1" }
        // Lets DirectX draw into the game's window (mac/Bridge/DisplayBridge.m).
        extra["DYLD_INSERT_LIBRARIES"] = Bundle.main.url(forResource: "DisplayBridge", withExtension: "dylib")?.path
        let process = try process(wine, [#"C:\windows\system32\dockhost.exe"#], folder: Paths.driveC, extra: extra, log: Paths.home.appending(path: "LastGame.log"))
        try process.run()
        return process
    }

    /// The host's report: "[steam-host] ml1830 name=number" lines, never account details.
    static func readReport() -> [String: String] { parse(report: tail(of: report)) }

    static func parse(report: String) -> [String: String] {
        var fields: [String: String] = [:]
        for line in report.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2, let name = parts[0].split(separator: " ").last { fields[String(name)] = String(parts[1]) }
        }
        return fields
    }

    /// Why a start failed, in words; nil when it went well.
    static func failure(result: Int, report: [String: String]) -> String? {
        switch (result, Int(report["launch-client-error"] ?? "")) {
        case (0, _): nil
        case (30, _): "EmuPC's Steam support does not match. Set up Windows games again."
        case (34, _): report["session-authenticated-online"] == "1" ? "Steam did not confirm in time that you own this game. Try again."
            : "Steam did not finish signing in. Check your connection, or sign in again."
        case (35, _), (_, 5): "Steam says this account does not own this game."
        case (37, _): "EmuPC could not pass on your Steam sign-in. Try again."
        case (49, _): "Steam could not prepare this game for your account. Try again."
        case (50...52, _): "Connect to the internet and start the game once. It can start offline after that."
        case (_, 6), (_, 21): "Steam could not be reached. Check your connection."
        case (_, 16): "Steam says this game is already running."
        case (_, 17), (_, 19), (_, 20): "Some of the game's files are not ready. Remove the game and install it again."
        case (_, 18): "Steam does not see this game as installed."
        case (_, 26): "Steam says this game is not available in your region."
        case (_, 28), (_, 29): "Steam could not run this game's program."
        case (_, 35): "Steam says you are playing on another device. Close the game there first."
        default: "The game could not be started (code \(result))."
        }
    }

    // MARK: Setup

    struct Part { var name: String; var url: URL; var file: String; var sha256: String }
    static let parts = [
        Part(name: "the game engine", url: URL(string: "https://github.com/Gcenx/macOS_Wine_builds/releases/download/11.23/wine-devel-11.23-macos-x64.tar.xz")!,
             file: "wine.tar.xz", sha256: "65b8b5c9a3efce2c9048e3f1210d2e16800266fd641b4ed608a74332fad23a40"),
        Part(name: "graphics support", url: URL(string: "https://github.com/3Shain/dxmt/releases/download/v0.81/dxmt-v0.81.tar.gz")!,
             file: "dxmt.tar.gz", sha256: "476e59eccd974c3dc74510ea8a9d8d923684414ff1a67c3c76d919cc05eccbe3"),
    ]

    static func setUp(step: @escaping @Sendable (String, Double) -> Void) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: Paths.downloads, withIntermediateDirectories: true)
        guard try await run(URL(fileURLWithPath: "/usr/bin/arch"), ["-x86_64", "/usr/bin/true"]) == 0 else {
            throw EmuError("Windows games need Apple's Rosetta. Open Terminal, run “softwareupdate --install-rosetta”, then try again.")
        }
        for (index, part) in parts.enumerated() {
            step("Getting \(part.name)", 0.05 + 0.35 * Double(index))
            try await fetch(part)
        }
        if !fm.fileExists(atPath: loader.path) {
            step("Unpacking", 0.5)
            try await install()
        }
        step("Preparing Windows", 0.6)
        if !fm.fileExists(atPath: Paths.bottle.appending(path: "system.reg").path) {
            // Without the .NET and web page add-ons, whose installers would show windows, and
            // without the display driver, so that preparing shows nothing at all.
            guard try await run(URL(fileURLWithPath: "/usr/bin/env"), ["WINEDLLOVERRIDES=mscoree,mshtml,winemac.drv=", wine.path, "wineboot", "-i"]) == 0 else {
                throw EmuError("Windows could not be prepared. Try again.")
            }
        }
        for (from, to) in [("x86_64-windows", "system32"), ("i386-windows", "syswow64")] {
            for name in ["d3d10core.dll", "d3d11.dll", "dxgi.dll", "winemetal.dll"] {
                try replace(Paths.driveC.appending(path: "windows/\(to)/\(name)"), with: Paths.runtime.appending(path: "lib/wine/\(from)/\(name)"))
            }
        }
        guard let source = Bundle.main.url(forResource: "dockhost", withExtension: "exe") else {
            throw EmuError("This copy of EmuPC was built without its Steam host. See mac/README.md.")
        }
        try replace(host, with: source)
        if !isReady {
            step("Adding Steam support", 0.75)
            await stopEverything()   // Windows writes its registry files as it stops
            try await SteamRuntimeInstaller.shared.prepare(prefix: Paths.bottle) { _ in }
        }
        step("Ready", 1)
        Log.write("[setup] done")
    }

    private static func fetch(_ part: Part) async throws {
        let target = Paths.downloads.appending(path: part.file)
        if FileManager.default.fileExists(atPath: target.path), try checksum(target) == part.sha256 { return }
        let (file, response) = try await URLSession.shared.download(from: part.url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw EmuError("A download failed. Try again later.") }
        guard try checksum(file) == part.sha256 else { throw EmuError("A download was damaged (\(part.name)). Try again.") }
        try replace(target, with: file)
    }

    private static func checksum(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 4 << 20), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func replace(_ target: URL, with source: URL) throws {
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.copyItem(at: source, to: target)
    }

    /// Unpacks into a temporary folder and moves the finished engine into place, so a
    /// stopped setup never leaves half an engine.
    private static func install() async throws {
        let fm = FileManager.default
        let work = Paths.engine.appending(path: "unpacking", directoryHint: .isDirectory)
        try? fm.removeItem(at: work)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        for part in parts {
            guard try await run(URL(fileURLWithPath: "/usr/bin/tar"), ["-xf", Paths.downloads.appending(path: part.file).path, "-C", work.path]) == 0 else {
                throw EmuError("The engine could not be unpacked. Check your free space and try again.")
            }
        }
        let runtime = work.appending(path: "Wine Devel.app/Contents/Resources/wine", directoryHint: .isDirectory)
        for folder in ["x86_64-unix", "x86_64-windows", "i386-windows"] {
            let from = work.appending(path: "v0.81/\(folder)")
            for name in try fm.contentsOfDirectory(atPath: from.path) {
                try replace(runtime.appending(path: "lib/wine/\(folder)/\(name)"), with: from.appending(path: name))
            }
        }
        try await rename(in: runtime.appending(path: "lib/wine/x86_64-unix", directoryHint: .isDirectory))
        try? fm.removeItem(at: Paths.runtime)
        try fm.moveItem(at: runtime, to: Paths.runtime)
    }

    /// Games run as "Game", not "wine". ntdll.so starts the loader beside it by a name
    /// it writes with one instruction (movl $"wine", (%r14,%rbx)), so that is changed too.
    private static func rename(in folder: URL) async throws {
        let library = folder.appending(path: "ntdll.so")
        try renamed(Data(contentsOf: library)).write(to: library)
        guard try await run(URL(fileURLWithPath: "/usr/bin/codesign"), ["-f", "-s", "-", library.path]) == 0 else {
            throw EmuError("The engine could not be prepared. Try again.")
        }
        try FileManager.default.moveItem(at: folder.appending(path: "wine"), to: folder.appending(path: "Game"))
    }

    static func renamed(_ library: Data) throws -> Data {
        let start = Data([0xC7, 0x04, 0x1E])
        guard let place = library.range(of: start + Data("wine".utf8)),
              library.range(of: start + Data("wine".utf8), in: place.upperBound..<library.endIndex) == nil else {
            throw EmuError("The engine is not the version EmuPC knows.")
        }
        var result = library
        result.replaceSubrange(place, with: start + Data("Game".utf8))
        return result
    }
}
