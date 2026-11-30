// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
import SwiftUI

// EmuPC Auto-fit: when iOS closes a game for using too much memory, the next
// start makes that game lighter, one step at a time, and remembers it.
//
// SessionDoctor finds the memory kill (session-active.json left behind with
// little headroom). Each kill of the same game moves it one step down:
//   1. Textures: DXMT's pressure clamp starts earlier and shrinks harder, and
//      single-level BC sprites (UI and 2D art, which the clamp cannot shrink)
//      load at half size (d3d11.mipClampAutoHalfOneLevel, patch 0005), plus
//      memory swap. This is what fixed issue #2 (an A16 iPad).
//   2. Resolution: the next smaller size for this screen.
//   3. 30 FPS.
// The changes go into the game's own settings file (GameProfiles.swift), the
// one Game details › This game's config shows, so the user can see and edit
// them. Before the first step the game's settings are saved, and Undo puts
// them back. Settings › Auto-fit turns the automatic part off; the report
// then offers "Make it lighter" instead. Log tag: [autofit].

enum AutoFit {
    static let key = "emupcAutoFit"
    static var on: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }

    enum Step: Int, Codable, CaseIterable {
        case textures = 1, resolution, fps

        var summary: String {
            switch self {
            case .textures: return "smaller textures and memory swap"
            case .resolution: return "a lower resolution"
            case .fps: return "30 FPS"
            }
        }
    }

    /// What a game was before Auto-fit, and how far it has gone.
    struct State: Codable {
        var steps: [Step] = []
        var originalConfig: String
        var originalResolution: String
        var originalFPS: Int
    }

    // MARK: Storage (Application Support/AutoFit/<hash>.json, by Windows path)

    private static func url(_ windowsPath: String) -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent("AutoFit", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(String(format: "%016llx.json", LibraryPrefs.stableHash(windowsPath.lowercased())))
    }

    static func state(_ entry: LibraryEntry) -> State? {
        guard let u = url(entry.windowsPath), let data = try? Data(contentsOf: u) else { return nil }
        return try? JSONDecoder().decode(State.self, from: data)
    }

    private static func save(_ state: State?, for entry: LibraryEntry) {
        guard let u = url(entry.windowsPath) else { return }
        if let state, let data = try? JSONEncoder().encode(state) { try? data.write(to: u, options: .atomic) }
        else { try? FileManager.default.removeItem(at: u) }
    }

    // MARK: Steps

    /// The next step that would change something for this game, or nil when
    /// Auto-fit has nothing left to lower.
    static func nextStep(_ entry: LibraryEntry) -> Step? {
        let done = Set(state(entry)?.steps ?? [])
        for step in Step.allCases where !done.contains(step) {
            var copy = entry
            if change(step, &copy, dryRun: true) { return step }
        }
        return nil
    }

    /// Applies the next step to the game and saves it. Returns the step, or nil
    /// when none is left.
    @discardableResult
    static func applyNext(to id: UUID) -> Step? {
        let model = LibraryModel.shared
        guard var entry = model.entries.first(where: { $0.id == id }), let step = nextStep(entry) else { return nil }
        var state = state(entry) ?? State(originalConfig: GameProfile(windowsPath: entry.windowsPath).text,
                                          originalResolution: entry.resolution, originalFPS: entry.fpsMode)
        _ = change(step, &entry, dryRun: false)
        state.steps.append(step)
        save(state, for: entry)
        model.save(entry)
        LogStore.shared.log("[autofit] \(entry.title): step \(step.rawValue) (\(step.summary)) resolution=\(entry.resolution) fps=\(entry.fpsMode)")
        return step
    }

    /// Puts the game's settings back as they were before Auto-fit.
    static func undo(_ id: UUID) {
        let model = LibraryModel.shared
        guard var entry = model.entries.first(where: { $0.id == id }), let state = state(entry) else { return }
        GameProfile(windowsPath: entry.windowsPath).text = state.originalConfig
        entry.resolution = state.originalResolution
        entry.fpsMode = state.originalFPS
        model.save(entry)
        save(nil, for: entry)
        LogStore.shared.log("[autofit] \(entry.title): undone (\(state.steps.count) step\(state.steps.count == 1 ? "" : "s"))")
    }

    /// The session ended inside EmuPC: a game Auto-fit changed got through.
    static func sessionEnded(_ id: UUID, minutes: Int) {
        guard let entry = LibraryModel.shared.entries.first(where: { $0.id == id }), let state = state(entry) else { return }
        LogStore.shared.log("[autofit] \(entry.title) played \(minutes) min without running out of memory at step \(state.steps.last?.rawValue ?? 0)")
    }

    /// True when the step would change something; applies it unless dryRun.
    private static func change(_ step: Step, _ entry: inout LibraryEntry, dryRun: Bool) -> Bool {
        switch step {
        case .textures:
            let profile = GameProfile(windowsPath: entry.windowsPath)
            let (text, changed) = lighterTextures(profile.text)
            if changed && !dryRun { profile.text = text }
            return changed
        case .resolution:
            let current = entry.launchResolution.split(separator: "x").compactMap { Int($0) }
            guard current.count == 2, let own = ResolutionChoices.groups().first?.choices,
                  let smaller = own.filter({ $0.w * $0.h < current[0] * current[1] })
                      .max(by: { $0.w * $0.h < $1.w * $1.h }) else { return false }
            if !dryRun { entry.resolution = smaller.value }
            return true
        case .fps:
            guard entry.fpsMode != 3 else { return false }
            if !dryRun { entry.fpsMode = 3 }
            return true
        }
    }

    /// The texture options issue #2 needed, merged into the file's dxmt line
    /// (an option the line already sets is kept as the user set it, and
    /// d3d11.mipClampBC or d3d11.mipClampAuto=0 means the user chose their
    /// own clamp, so the line is left alone), plus memory swap.
    static func lighterTextures(_ text: String) -> (String, Bool) {
        var lines = text.components(separatedBy: "\n")
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
        var changed = false
        let keyOf: (String) -> String? = { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            guard !t.hasPrefix("#"), let eq = t.firstIndex(of: "=") else { return nil }
            return t[..<eq].trimmingCharacters(in: .whitespaces)
        }
        let wanted = [("d3d11.mipClampAuto", "1"), ("d3d11.mipClampAutoMB", "4000"),
                      ("d3d11.mipClampAutoBias", "3"), ("d3d11.mipClampAutoHalfOneLevel", "256")]
        // The last dxmt line wins, as in the native reader.
        if let i = lines.lastIndex(where: { keyOf($0) == "dxmt" }) {
            let value = lines[i][lines[i].index(after: lines[i].firstIndex(of: "=")!)...]
            var parts = value.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            let own = parts.contains { $0.hasPrefix("d3d11.mipClampBC") || $0 == "d3d11.mipClampAuto=0" }
            if !own {
                for (k, v) in wanted where !parts.contains(where: { $0.hasPrefix(k + "=") }) { parts.append("\(k)=\(v)"); changed = true }
                lines[i] = "dxmt = " + parts.joined(separator: ";")
            }
        } else {
            lines.append("dxmt = " + wanted.map { "\($0.0)=\($0.1)" }.joined(separator: ";"))
            changed = true
        }
        let keys = Set(lines.compactMap(keyOf))
        for (k, v) in [("swap-mb", "4096"), ("env.MADEIRA_SWAP_COVERAGE", "broad")] where !keys.contains(k) {
            lines.append("\(k) = \(v)"); changed = true
        }
        if changed, !lines.contains("# Auto-fit") { lines.insert("# Auto-fit", at: lines.firstIndex(where: { keyOf($0) == "dxmt" }) ?? lines.count) }
        return (lines.joined(separator: "\n") + "\n", changed)
    }

    /// "Smaller textures and memory swap, then a lower resolution."
    static func describe(_ steps: [Step]) -> String {
        let parts = steps.map(\.summary)
        guard let first = parts.first else { return "" }
        let rest = parts.dropFirst()
        return (first.prefix(1).uppercased() + first.dropFirst()) + (rest.isEmpty ? "" : ", then " + rest.joined(separator: ", then "))
    }
}

/// Settings › Auto-fit.
struct AutoFitSettingsSection: View {
    @AppStorage(AutoFit.key) private var on = true

    var body: some View {
        Section {
            Toggle("Auto-fit", isOn: $on)
        } header: { Text("Memory") } footer: {
            Text("When iOS closes a game for using too much memory, EmuPC makes that game lighter before you play it again: smaller textures first, then a lower resolution, then 30 FPS. Each game's changes can be undone in Game details.")
        }
    }
}

/// Game details › Auto-fit: what changed for this game, and Undo.
struct AutoFitGameSection: View {
    let entry: LibraryEntry
    var undone: () -> Void
    @State private var state: AutoFit.State?

    var body: some View {
        Group {
            if let state, !state.steps.isEmpty {
                Section {
                    LabeledContent("Changed", value: AutoFit.describe(state.steps))
                    Button("Undo Auto-fit", role: .destructive) {
                        AutoFit.undo(entry.id); self.state = nil; undone()
                    }
                } header: { Text("Auto-fit") } footer: {
                    Text("iOS closed this game for using too much memory, so EmuPC made it lighter. Undo puts back the settings it had before.")
                }
            }
        }
        .onAppear { state = AutoFit.state(entry) }
    }
}
