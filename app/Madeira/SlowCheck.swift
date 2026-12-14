// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
import SwiftUI
import os

// EmuPC "Why is it slow?": the in-game guide's check of what is holding the
// running game back, in plain words, each with a fix where EmuPC has one.
//
// It counts shown frames for 2 s (madeira_shown_frame_count, as the FPS
// overlay does) and reads what iOS reports right now: the thermal state, Low
// Power Mode, headroom before the memory limit (os_proc_available_memory),
// whether JIT is on, plus the game's FPS limit, resolution and how long it has
// been running. Log tag: [slow-check].

struct SlowFinding: Identifiable {
    let id = UUID()
    let symbol: String
    let title: String
    let detail: String
    var fixTitle: String? = nil
    var fix: (() -> Void)? = nil
}

final class SlowCheck: ObservableObject {
    static let shared = SlowCheck()

    @Published var shown = false
    @Published var checking = false
    @Published var fps: Double = 0
    @Published var findings: [SlowFinding] = []
    @Published var focus = 0
    /// Fix titles already applied this check, shown as "Done".
    @Published var applied: Set<UUID> = []

    func open() {
        LibraryModel.shared.menu = false
        shown = true
        run()
    }

    func run() {
        checking = true; findings = []; applied = []; focus = 0
        let start = (CFAbsoluteTimeGetCurrent(), madeira_shown_frame_count())
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            let dt = CFAbsoluteTimeGetCurrent() - start.0
            let frames = madeira_shown_frame_count() &- start.1
            self.fps = dt > 0 ? Double(frames) / dt : 0
            self.findings = Self.findings(fps: self.fps)
            self.checking = false
            LogStore.shared.log("[slow-check] fps=\(String(format: "%.1f", self.fps)) findings=\(self.findings.map(\.title).joined(separator: " | "))")
        }
    }

    func apply(_ finding: SlowFinding) {
        guard let fix = finding.fix, !applied.contains(finding.id) else { return }
        fix()
        applied.insert(finding.id)
        LogStore.shared.log("[slow-check] fix: \(finding.fixTitle ?? finding.title)")
    }

    /// Controller input while the check is up.
    func handle(_ command: String) {
        let fixable = findings.filter { $0.fix != nil }
        switch command {
        case "up": focus = max(focus - 1, 0)
        case "down": focus = min(focus + 1, max(fixable.count - 1, 0))
        case "accept": if fixable.indices.contains(focus) { apply(fixable[focus]) }
        case "x": if !checking { run() }
        case "back", "menu": shown = false
        default: break
        }
    }

    // MARK: Checks

    static func findings(fps: Double) -> [SlowFinding] {
        let model = LibraryModel.shared
        let entry = model.entries.first { $0.id == model.current }
        let info = ProcessInfo.processInfo
        var out: [SlowFinding] = []

        if !LibraryJITState.shared.enabled {
            out.append(SlowFinding(symbol: "bolt.slash.fill", title: "JIT is off",
                detail: "Without JIT, games run many times slower. Enable JIT from EmuPC's Settings, then start the game again."))
        }
        if info.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            if SessionDoctor.shared.cooling {
                out.append(SlowFinding(symbol: "thermometer.high", title: "The phone is hot",
                    detail: "iOS slows a hot phone, so the heat guard has the game at 30 FPS until it cools. Take off a case or play away from a charger to cool it faster."))
            } else {
                out.append(SlowFinding(symbol: "thermometer.high", title: "The phone is hot",
                    detail: "iOS lowers the chip's speed when the phone is hot, and frame rates drop and jump. A steady 30 FPS makes less heat.",
                    fixTitle: "Play at 30 FPS", fix: { model.setFPS(3) }))
            }
        }
        if info.isLowPowerModeEnabled {
            out.append(SlowFinding(symbol: "battery.25percent", title: "Low Power Mode is on",
                detail: "Low Power Mode slows the chip and caps the screen. Turn it off in Control Center or Settings › Battery."))
        }
        let available = Int(os_proc_available_memory() / 1_048_576)
        if available > 0, available < SessionDoctor.memoryCauseMB, let entry {
            if AutoFit.nextStep(entry) != nil {
                out.append(SlowFinding(symbol: "memorychip", title: "Memory is almost full",
                    detail: "Only \(available) MB is left before iOS closes the game. Swapping memory slows it down. Auto-fit can make this game lighter from its next start.",
                    fixTitle: "Make it lighter", fix: { AutoFit.applyNext(to: entry.id) }))
            } else {
                out.append(SlowFinding(symbol: "memorychip", title: "Memory is almost full",
                    detail: "Only \(available) MB is left before iOS closes the game, and its settings are already as light as EmuPC can make them."))
            }
        }
        if entry != nil, model.fpsMode == 3, fps >= 27 {
            out.append(SlowFinding(symbol: "speedometer", title: "The FPS limit is 30",
                detail: "The game is running at its limit. If the phone stays cool, a 60 FPS limit lets it go higher.",
                fixTitle: "Set 60 FPS", fix: { model.setFPS(1) }))
        }
        let size = entry?.launchResolution.split(separator: "x").compactMap { Int($0) } ?? []
        if let entry, fps > 0, fps < 30, size.count == 2, size[0] * size[1] > 1280 * 720,
           let own = ResolutionChoices.groups().first?.choices,
           let smaller = own.filter({ $0.w * $0.h < size[0] * size[1] }).max(by: { $0.w * $0.h < $1.w * $1.h }) {
            out.append(SlowFinding(symbol: "rectangle.compress.vertical", title: "The resolution is high",
                detail: "The game renders at \(entry.launchResolution). \(smaller.value) has \(100 - smaller.w * smaller.h * 100 / (size[0] * size[1]))% fewer pixels for the GPU to draw. It applies from the next start.",
                fixTitle: "Use \(smaller.value)", fix: {
                    guard var e = model.entries.first(where: { $0.id == entry.id }) else { return }
                    e.resolution = smaller.value; model.save(e)
                }))
        }
        if let started = SessionDoctor.shared.sessionStarted, Date().timeIntervalSince(started) < 240, fps < 30 {
            out.append(SlowFinding(symbol: "hourglass", title: "The game just started",
                detail: "In the first minutes a game builds its shaders and loads its files, and it stutters while it does. It usually smooths out once you've played each area once."))
        }
        if out.isEmpty {
            out.append(SlowFinding(symbol: "checkmark.seal.fill", title: "Nothing is holding it back",
                detail: fps >= 50 ? "The game is running well."
                    : "EmuPC, JIT, memory and heat all look fine. This game may be heavy for this device; lower its graphics settings in the game's own options."))
        }
        return out
    }
}

/// The check, over the running game.
struct SlowCheckView: View {
    @ObservedObject private var check = SlowCheck.shared

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if check.checking {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Measuring the frame rate…").foregroundStyle(.secondary)
                        }
                    } else {
                        LabeledContent("Frame rate", value: "\(Int(check.fps.rounded())) FPS")
                    }
                }
                if !check.checking {
                    let fixable = check.findings.filter { $0.fix != nil }
                    Section {
                        ForEach(check.findings) { finding in
                            VStack(alignment: .leading, spacing: 8) {
                                Label(finding.title, systemImage: finding.symbol).font(.headline)
                                Text(finding.detail).font(.subheadline).foregroundStyle(.secondary)
                                if let title = finding.fixTitle {
                                    let done = check.applied.contains(finding.id)
                                    let focused = fixable.firstIndex(where: { $0.id == finding.id }) == check.focus && LibraryController.shared.connected
                                    Button { check.apply(finding) } label: {
                                        Label(done ? "Done" : title, systemImage: done ? "checkmark" : "wand.and.stars")
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(done)
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.white, lineWidth: focused ? 2 : 0))
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
            .navigationTitle("Why is it slow?").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { check.run() } label: { Image(systemName: "arrow.clockwise") }
                        .disabled(check.checking).accessibilityLabel("Check again")
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { check.shown = false } }
            }
        }
    }
}
