// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing
@testable import EmuPC

@Suite struct SteamFileTests {
    @Test func textVDF() {
        let vdf = VDF.parse("// note\n\"AppState\"\n{\n\t\"appid\"\t\t\"10\"\n\t\"name\" \"A \\\"B\\\"\"\n\t\"Sub\" { \"x\" \"1\" }\n}\n")
        #expect(vdf["appstate", "appid"]?.int == 10)
        #expect(vdf["AppState", "name"]?.string == "A \"B\"")
        #expect(vdf["AppState", "Sub", "x"]?.string == "1")
        _ = VDF.parse("\"a\" { \"b\"")   // cut off: must not crash
        _ = VDF.parse("}}{{\"")
    }

    static func u32(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(value).littleEndian) { Data($0) } }

    static func appInfo() -> Data {
        let names = ["appinfo", "appid", "common", "name"]
        func join(_ parts: [Data]) -> Data { parts.reduce(Data(), +) }
        let start = Data([0]), text = Data([1]), number = Data([2]), end = Data([0, 8, 8, 8])
        let body = join([Data(count: 20), start, u32(0), number, u32(1), u32(4242), start, u32(2), text, u32(3), Data("Test Game".utf8), end])
        let table = Data(names.joined(separator: "\0").utf8) + Data([0])
        let index = join([u32(4242), u32(0), u32(body.count), Data(count: 68)])
        let header = join([0x0756_442A, 1, 0, 256, 1, 80, names.count, table.count, body.count].map(u32)) + Data(count: 8)
        return join([header, index, table, body])
    }

    @Test func binaryAppInfo() throws {
        let data = Self.appInfo()
        #expect(try AppInfoFile.parse(data)[4242]?["common", "name"]?.string == "Test Game")
        // Every cut and every flipped byte is refused or read, never a crash.
        for length in 0..<data.count { #expect(throws: (any Error).self) { try AppInfoFile.parse(data.prefix(length)) } }
        for i in 0..<data.count { var bad = data; bad[i] ^= 0xFF; _ = try? AppInfoFile.parse(bad) }
    }
}

@Suite struct GameTests {
    func info(_ common: [String: VDF], config: [String: VDF] = [:]) -> VDF {
        .section(["common": .section(["type": .text("Game"), "name": .text("G")].merging(common) { $1 }), "config": .section(config)])
    }

    @Test func kinds() {
        #expect(SteamLibrary.game(id: 1, info: info(["oslist": .text("windows")]))?.kind == .windows)
        #expect(SteamLibrary.game(id: 1, info: info(["oslist": .text("windows, macos"), "osextended": .text("macos64")]))?.kind == .mac)
        let old = SteamLibrary.game(id: 1, info: info(["oslist": .text("windows,macos"), "steam_release_date": .text("1192000000")]))
        #expect(old?.kind == .windows && old?.oldMacBuild == true)
        #expect(SteamLibrary.game(id: 1, info: info(["type": .text("DLC")])) == nil)
        #expect(SteamLibrary.game(id: 1, info: info(["name": .text("X: Test Server")])) == nil)
    }

    @Test func launchOptions() {
        func entry(_ exe: String, _ args: String = "", os: String = "windows") -> VDF {
            .section(["executable": .text(exe), "arguments": .text(args), "config": .section(["oslist": .text(os)])])
        }
        let list = LaunchOption.parse(.section(["launch": .section(["5": entry("P.exe"), "10": entry("bin\\Q.exe"), "6": entry("P.exe", "-force-d3d11"), "1": entry("P.sh", os: "linux")])]))
        #expect(list.map(\.executable) == ["P.exe", "P.exe", "bin/Q.exe"])
        #expect(list.first?.arguments == "-force-d3d11" && list.first?.key == 6)
    }

    @Test func installStates() {
        func state(_ text: String) -> InstallState { InstallState(manifest: VDF.parse("\"AppState\" { \(text) }")) }
        #expect(state("\"StateFlags\" \"4\"").installed)
        #expect(state("\"StateFlags\" \"6\"").installed)   // installed, update waiting
        let half = state("\"StateFlags\" \"1026\" \"BytesToDownload\" \"200\" \"BytesDownloaded\" \"50\"")
        #expect(half.downloading && !half.installed && half.fraction == 0.25)
    }
}

@Suite struct EngineTests {
    let game = Game(id: 7, title: "A \"B\"", kind: .windows, installDir: "Fine")

    @Test func transfer() throws {
        let body = Data(#"{"sub":"76561197960265729"}"#.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
        let token = "a.\(body).c"
        let data = try Engine.transferData(account: "me", token: token, app: 7)
        #expect(data.count == 24 + 2 + token.utf8.count)
        #expect(data.prefix(8) == Data("MDOCK001".utf8))
        #expect(Array(data[8..<16]) == [1, 0, 0, 0, 1, 0, 0x10, 1])
        #expect(Array(data[16..<24]) == [7, 0, 0, 0, 2, 0, UInt8(token.utf8.count), 0])
        #expect(throws: (any Error).self) { try Engine.transferData(account: "me", token: "bad", app: 7) }
    }

    @Test func reportLines() {
        let fields = Engine.parse(report: "[steam-host] ml1830 probe-result=45\nnoise\n[steam-host] ml1830 launch-client-error=35")
        #expect(fields == ["probe-result": "45", "launch-client-error": "35"])
    }

    @Test func engineIsRenamedOnce() throws {
        let code = Data([0x43, 0xC7, 0x04, 0x1E])
        #expect(try Engine.renamed(code + Data("wine%s/wine".utf8)) == code + Data("Game%s/wine".utf8))
        #expect(throws: (any Error).self) { try Engine.renamed(Data("wine".utf8)) }
        #expect(throws: (any Error).self) { try Engine.renamed(code + Data("wine".utf8) + code + Data("wine".utf8)) }
    }

    @Test func failures() {
        #expect(Engine.failure(result: 0, report: [:]) == nil)
        #expect(Engine.failure(result: 45, report: ["launch-client-error": "35"])?.contains("another device") == true)
        #expect(Engine.failure(result: 99, report: [:])?.contains("99") == true)
    }

    @Test func foldersStayInside() throws {
        for name in ["", "..", ".", "a/b", "a\\b"] {
            var bad = game; bad.installDir = name
            #expect(throws: (any Error).self) { try Engine.gameFolder(bad) }
        }
    }

    @Test func gamesGetTheirOwnFolders() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let real = root.appending(path: "Real"), user = root.appending(path: "drive_c/users/someone")
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        try fm.createDirectory(at: user, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: real.appending(path: "letter.txt"))
        try fm.createSymbolicLink(at: user.appending(path: "Documents"), withDestinationURL: real)
        try Engine.separateFolders(drive: root.appending(path: "drive_c"))
        #expect(fm.fileExists(atPath: real.appending(path: "letter.txt").path))
        #expect(try fm.contentsOfDirectory(atPath: user.appending(path: "Documents").path).isEmpty)
    }

    @Test func cloudPlanNeverGuesses() {
        func entry(_ kind: SteamCloudEntry.Kind, cloud: UInt8 = 1, local: UInt8 = 2) -> SteamCloudEntry {
            SteamCloudEntry(path: "%WinAppDataLocalLow%a/save", kind: kind, cloudSHA: kind == .localOnly ? Data() : Data([cloud]),
                            localSHA: kind == .cloudOnly ? Data() : Data([local]))
        }
        func plan(_ entry: SteamCloudEntry, _ known: String?) -> SteamCloudPlan {
            var audit = SteamCloudAudit(); audit.entries = [entry]
            return .make(audit: audit, baseline: known.map { [entry.key: $0] } ?? [:])
        }
        #expect(plan(entry(.differ), nil).conflicts.count == 1)
        #expect(plan(entry(.differ), "01").upload.count == 1)
        #expect(plan(entry(.differ), "02").download.count == 1)
        #expect(plan(entry(.differ), "03").conflicts.count == 1)
        #expect(plan(entry(.cloudOnly), nil).download.count == 1)
        #expect(plan(entry(.cloudOnly), "01").conflicts.count == 1)
        #expect(plan(entry(.localOnly), nil).upload.count == 1)
    }

    @Test func antiCheatList() {
        let json = #"[{"anticheats":["VAC"],"storeIds":{"steam":"730"}},{"anticheats":["BattlEye"],"storeIds":{"steam":"5"}},{"anticheats":["X"],"storeIds":[]}]"#
        #expect(AppModel.antiCheat(Data(json.utf8)) == [5: ["BattlEye"]])
    }
}
