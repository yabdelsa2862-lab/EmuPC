// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
import SwiftUI

// EmuPC: touch controls that set themselves up. In a game's session menu,
// "Set up for this game" reads the game's own key bindings and lays out only
// the keys it uses, where thumbs rest:
//   - a WASD stick bottom left (when the game moves with WASD, or nothing says otherwise),
//   - fire and aim (left and right mouse) in the bottom-right corner,
//   - the game's most important keys (jump, crouch, sprint, reload, use, ...)
//     in an arc around fire,
//   - Esc and Tab small in the top left.
// The bindings come from the game's config files in its folder and the usual
// save folders (My Games, AppData, Saved/Config): Source-style `bind "key" "+cmd"`,
// Unreal Action/AxisMappings, and plain `Jump=Space` lines. A game with none
// found gets a common PC layout. The result is the game's own controls, so the
// layout editor can move anything afterwards. Log tag: [auto-controls].

enum AutoControls {
    /// An action a game binds, by how much a touch player needs it.
    private static let priorities: [(name: String, words: [String])] = [
        ("Jump", ["jump"]),
        ("Crouch", ["crouch", "duck"]),
        ("Sprint", ["sprint", "run", "dash"]),
        ("Reload", ["reload"]),
        ("Use", ["use", "interact", "action", "activate", "pickup"]),
        ("Melee", ["melee"]),
        ("Grenade", ["grenade", "throw"]),
        ("Inventory", ["inventory", "bag"]),
        ("Map", ["map"]),
        ("Flashlight", ["flashlight", "torch", "light"]),
        ("Walk", ["walk"]),
        ("Weapon", ["weapon", "switch", "next"]),
    ]

    /// Setting names that contain an action word but are not bindings
    /// ("mouse" holds "use", "pause" too; sensitivities and volumes are numbers).
    static let notBindings = ["mouse", "pause", "sensitiv", "invert", "volume", "quality", "speed", "scale",
                              "smooth", "fov", "distance", "resolution", "delay", "count", "enable", "toggle"]
    static func isBindingName(_ name: String) -> Bool { !notBindings.contains { name.contains($0) } }

    struct Result {
        var controls: [TouchControl]
        /// What was found, for the log and the message: "Jump: Space, Crouch: Ctrl".
        var found: [(String, String)]
        var fromGame: Bool
    }

    // MARK: Key names → Windows virtual-key codes

    static func vk(_ raw: String) -> Int32? {
        let n = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\"' ")).lowercased()
        if n.count == 1, let c = n.unicodeScalars.first {
            if ("a"..."z").contains(n) { return Int32(c.value) - 32 }
            if ("0"..."9").contains(n) { return Int32(c.value) }
        }
        if n.hasPrefix("f"), let i = Int(n.dropFirst()), (1...12).contains(i) { return Int32(0x6F + i) }
        let named: [String: Int32] = [
            "space": 0x20, "spacebar": 0x20, "enter": 0x0D, "return": 0x0D, "tab": 0x09,
            "escape": 0x1B, "esc": 0x1B, "backspace": 0x08,
            "shift": 0x10, "leftshift": 0xA0, "lshift": 0xA0, "rightshift": 0xA1, "rshift": 0xA1,
            "ctrl": 0x11, "control": 0x11, "leftcontrol": 0xA2, "lctrl": 0xA2, "leftctrl": 0xA2, "rctrl": 0xA3, "rightcontrol": 0xA3,
            "alt": 0x12, "leftalt": 0xA4, "lalt": 0xA4, "rightalt": 0xA5, "ralt": 0xA5,
            "up": 0x26, "uparrow": 0x26, "down": 0x28, "downarrow": 0x28, "left": 0x25, "leftarrow": 0x25,
            "right": 0x27, "rightarrow": 0x27, "capslock": 0x14,
            "one": 0x31, "two": 0x32, "three": 0x33, "four": 0x34, "five": 0x35,
        ]
        return named[n]
    }

    private static func isMouse(_ raw: String) -> Bool {
        let n = raw.lowercased()
        return n.contains("mouse") || n.hasPrefix("mwheel") || n == "lmb" || n == "rmb"
    }

    // MARK: Reading bindings

    /// action word (lowercased) → key name, from the game's config files.
    static func bindings(for entry: LibraryEntry) -> [String: String] {
        var out: [String: String] = [:]
        for url in configFiles(for: entry) {
            guard let data = try? Data(contentsOf: url), data.count < 1_000_000,
                  let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { continue }
            for line in text.split(whereSeparator: \.isNewline) {
                for (action, key) in parse(String(line)) where out[action] == nil { out[action] = key }
            }
        }
        return out
    }

    /// The (action, key) pairs one line binds.
    static func parse(_ line: String) -> [(String, String)] {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, !t.hasPrefix("//"), !t.hasPrefix(";"), !t.hasPrefix("#") else { return [] }
        // Source: bind "SPACE" "+jump"
        if t.lowercased().hasPrefix("bind ") {
            let q = t.split(separator: "\"").map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            if q.count >= 3 { return [(q[2].trimmingCharacters(in: CharacterSet(charactersIn: "+- ")).lowercased(), q[1])] }
            let w = t.split(separator: " ").map(String.init)
            if w.count >= 3 { return [(w[2].trimmingCharacters(in: CharacterSet(charactersIn: "+-\"")).lowercased(), w[1])] }
            return []
        }
        // Unreal: ActionMappings=(ActionName="Jump",...,Key=SpaceBar) / AxisMappings=(AxisName="MoveForward",Scale=1.0,Key=W)
        if t.contains("Mappings=(") {
            func field(_ name: String) -> String? {
                guard let r = t.range(of: name + "=") else { return nil }
                let rest = t[r.upperBound...]
                let end = rest.firstIndex(where: { $0 == "," || $0 == ")" }) ?? rest.endIndex
                return rest[..<end].trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            }
            if let key = field("Key"), let action = field("ActionName") ?? field("AxisName") {
                return [(action.lowercased(), key)]
            }
            return []
        }
        // Plain: Jump=Space, keyCrouch = LeftControl
        if let eq = t.firstIndex(where: { $0 == "=" || $0 == ":" }) {
            let name = t[..<eq].trimmingCharacters(in: CharacterSet(charactersIn: "\" ")).lowercased()
            let value = t[t.index(after: eq)...].trimmingCharacters(in: CharacterSet(charactersIn: "\", "))
            guard name.count <= 32, isBindingName(name), !value.contains(" "), vk(value) != nil || isMouse(value),
                  priorities.contains(where: { p in p.words.contains { name.contains($0) } })
                    || ["forward", "back", "left", "right", "fire", "attack", "aim", "zoom"].contains(where: { name.contains($0) })
            else { return [] }
            return [(name, value)]
        }
        return []
    }

    /// Config files a game keeps its bindings in: its own folder, and the save
    /// folders under the Wine user's profile whose names share a word with it.
    private static func configFiles(for entry: LibraryEntry) -> [URL] {
        let fm = FileManager.default
        var roots: [URL] = []
        if let exe = LibraryEntry.hostURL(ofWindowsPath: entry.windowsPath) {
            // The exe's folder and two above it (Binaries/Win64 sits deep in Unreal games).
            var dir = exe.deletingLastPathComponent()
            for _ in 0..<3 { roots.append(dir); dir = dir.deletingLastPathComponent(); if dir.path.hasSuffix("drive_c") { break } }
        }
        let words = entry.title.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { $0.count >= 4 }
        let users = LibraryEntry.hostDrive.appendingPathComponent("users")
        for user in (try? fm.contentsOfDirectory(at: users, includingPropertiesForKeys: nil)) ?? [] {
            for sub in ["Documents/My Games", "Documents", "AppData/Local", "AppData/Roaming", "AppData/LocalLow", "Saved Games"] {
                let base = user.appendingPathComponent(sub)
                for dir in (try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? []
                where words.contains(where: { dir.lastPathComponent.lowercased().contains($0) }) {
                    roots.append(dir)
                }
            }
        }
        var files: [URL] = []
        let exts: Set<String> = ["ini", "cfg", "txt", "xml", "json", "config", "conf"]
        for root in roots {
            guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
                                             options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in walker {
                if walker.level > 5 { walker.skipDescendants(); continue }
                guard exts.contains(url.pathExtension.lowercased()),
                      let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 1_000_000 else { continue }
                files.append(url)
                if files.count >= 400 { return files }
            }
        }
        return files
    }

    // MARK: Layout

    static func make(for entry: LibraryEntry) -> Result {
        let binds = bindings(for: entry)
        var found: [(String, String)] = []
        var keys: [(String, Int32)] = []
        var used = Set<Int32>()
        let movement: Set<Int32> = [0x57, 0x41, 0x53, 0x44]
        for p in priorities {
            guard let hit = binds.first(where: { action, key in
                      isBindingName(action) && p.words.contains(where: { action.contains($0) }) && !isMouse(key) }),
                  let code = vk(hit.value), !used.contains(code), !movement.contains(code), code != 0x1B, code != 0x09 else { continue }
            used.insert(code); keys.append((p.name, code)); found.append((p.name, hit.value))
        }
        let fromGame = !binds.isEmpty && !keys.isEmpty
        if !fromGame {
            keys = [("Jump", 0x20), ("Use", 0x45), ("Reload", 0x52), ("Sprint", 0xA0), ("Crouch", 0xA2), ("F", 0x46)]
        }
        // A game that moves with the arrow keys gets an arrow stick.
        let arrows = binds.contains { action, key in
            (action.contains("forward") || action.contains("moveup")) && ["up", "uparrow"].contains(key.lowercased())
        }
        return Result(controls: layout(keys: Array(keys.prefix(7)), arrows: arrows), found: found, fromGame: fromGame)
    }

    private static func layout(keys: [(String, Int32)], arrows: Bool) -> [TouchControl] {
        let s = ControlPresetsModel.currentScreen()
        let W = s.width, H = s.height
        guard W > 0, H > 0 else { return [] }
        let k = min(max(H / 400, 1.0), 1.3)
        let (L, R, T, B) = ControlPresetLayout.margins(s)
        let d = ControlPresetLayout.baseDiameter
        var out: [TouchControl] = []
        func add(_ action: ControlAction, _ scale: Double, _ x: Double, _ y: Double) {
            var c = TouchControl()
            c.action = action; c.scale = scale
            c.nx = min(max(x / W, 0.02), 0.98); c.ny = min(max(y / H, 0.02), 0.98)
            out.append(c)
        }
        // Movement stick, bottom left.
        let stickScale = 1.5 * k
        add(arrows ? .joystickArrows : .joystickWASD, stickScale, L + 80 * k, H - B - 14 * k - d * stickScale / 2)
        // Fire in the corner, aim beside it.
        let fireScale = 1.25 * k
        let fx = W - R - 20 * k - d * fireScale / 2, fy = H - B - 14 * k - d * fireScale / 2
        add(.mouseLeft, fireScale, fx, fy)
        // The game's keys on two arcs around fire, the most needed closest.
        let keyScale = 0.85 * k
        let near = d * fireScale / 2 + d * keyScale / 2 + 14 * k
        let far = near + d * keyScale + 12 * k
        var slots: [(Double, Double)] = []
        for (radius, angles) in [(near, [180.0, 225.0, 270.0]), (far, [165.0, 195.0, 225.0, 255.0, 285.0])] {
            for a in angles {
                let r = a * .pi / 180
                slots.append((fx + radius * cos(r), fy + radius * sin(r)))
            }
        }
        // Aim takes the first slot next to fire.
        add(.mouseRight, keyScale, slots[0].0, slots[0].1)
        for (i, key) in keys.enumerated() where i + 1 < slots.count {
            add(.key(key.1), keyScale, slots[i + 1].0, slots[i + 1].1)
        }
        // Esc and Tab, small, top left; the keyboard beside them.
        let small = 0.62 * k
        let ty = T + 10 * k + d * small / 2
        add(.key(0x1B), small, L + 10 * k + d * small / 2, ty)
        add(.key(0x09), small, L + 20 * k + d * small * 1.5, ty)
        add(.keyboardToggle, small, L + 30 * k + d * small * 2.5, ty)
        return out
    }

    // MARK: Games that play with a controller

    /// Whether the game plays with a controller itself, and how that is known. Steam's product info says so
    /// (`controller_support` full or partial); otherwise, or with an older cache, a program or library in the
    /// game's folder that imports XInput counts (read from the first 4 MB of each, at most 40 files).
    static func nativeController(for entry: LibraryEntry) -> (yes: Bool, why: String) {
        if let id = entry.steamAppID ?? entry.steamID,
           let support = MainActor.assumeIsolated({ SteamOwnedLibrary.shared.game(id)?.controllerSupport }) {
            return (["full", "partial"].contains(support), "Steam: \(support)")
        }
        guard let exe = LibraryEntry.hostURL(ofWindowsPath: entry.windowsPath) else { return (false, "no program") }
        let fm = FileManager.default
        var dirs = [exe.deletingLastPathComponent()]
        let up = exe.deletingLastPathComponent().deletingLastPathComponent()
        if !up.path.hasSuffix("drive_c") { dirs.append(up) }
        let needles = ["xinput1_", "xinput9_1_0", "sdl2.dll", "sdl3.dll"].map { Data($0.utf8) }
        var looked = 0
        for dir in dirs {
            for url in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
                let ext = url.pathExtension.lowercased()
                guard ext == "exe" || ext == "dll", looked < 40 else { continue }
                if ["sdl2.dll", "sdl3.dll"].contains(url.lastPathComponent.lowercased()) { return (true, url.lastPathComponent) }
                looked += 1
                guard let handle = try? FileHandle(forReadingFrom: url) else { continue }
                let data = (try? handle.read(upToCount: 4 << 20)) ?? Data()
                try? handle.close()
                let lower = Data(data.map { ($0 >= 0x41 && $0 <= 0x5A) ? $0 + 0x20 : $0 })
                if needles.contains(where: { lower.range(of: $0) != nil }) { return (true, url.lastPathComponent + " imports XInput") }
            }
        }
        return (false, "no XInput import in \(looked) file(s)")
    }

    /// Applies the layout to the running game and saves it as the game's own. A game that plays with a
    /// controller gets the on-screen Xbox controller (touch XInput) instead of keys, since its own controller
    /// support then works as with a real pad.
    @MainActor static func applyToCurrentGame() -> String {
        let model = LibraryModel.shared
        guard let entry = model.entries.first(where: { $0.id == model.current }) else { return "" }
        let pad = nativeController(for: entry)
        if pad.yes, GamepadInput.touchEnabled, ControlPresetsModel.enabled {
            let controls = TouchControlsModel.shared
            ControlPresetsModel.shared.load(ControlPresetLayout.xboxID, screen: ControlPresetsModel.currentScreen(), reason: "auto-native-pad")
            controls.visible = true
            model.saveCurrentProfile()
            LogStore.shared.log("[auto-controls] \(entry.title): on-screen Xbox controller (\(pad.why))")
            return "This game plays with a controller, so it gets the on-screen Xbox controller."
        }
        let result = make(for: entry)
        let controls = TouchControlsModel.shared
        controls.selected = nil
        controls.controls = result.controls
        controls.layoutID = nil
        controls.visible = true
        model.saveCurrentProfile()
        let summary = result.found.map { "\($0.0): \($0.1)" }.joined(separator: ", ")
        LogStore.shared.log("[auto-controls] \(entry.title): \(result.controls.count) controls, from game=\(result.fromGame ? 1 : 0) \(summary)")
        return result.fromGame
            ? "Touch controls set up from the game's keys (\(summary))."
            : "Touch controls set up with common PC keys. The game's own key settings weren't found."
    }
}
