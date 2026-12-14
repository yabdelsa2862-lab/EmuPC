// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import GameController
import SwiftUI

// EmuPC Settings › Test a controller: every connected controller iOS sees,
// with each button, stick and trigger lighting up as it is pressed. Answers
// "does my controller work?" (issues #1 and #3) in a few seconds: a controller
// listed here with the full layout works in games, because EmuPC takes its
// input from the same GameController profile. It polls the profile at 30 Hz
// and never sets a valueChangedHandler, so GamepadInput's own handlers stay.

struct ControllerTestSection: View {
    var body: some View {
        Section {
            NavigationLink { ControllerTestView() } label: {
                Label("Test a controller", systemImage: "gamecontroller.fill")
            }
        } footer: {
            Text("Shows each button as you press it. A controller that shows up here works in EmuPC's games.")
        }
    }
}

struct ControllerTestView: View {
    @State private var pads: [Pad] = []
    @State private var bHeld: Date?
    @Environment(\.dismiss) private var dismiss
    private let timer = Timer.publish(every: 1.0 / 30, on: .main, in: .common).autoconnect()

    struct Pad: Identifiable, Equatable {
        let id: String
        var name: String
        var kind: String
        var full: Bool
        var battery: String?
        var pressed: Set<String> = []
        var left = CGPoint.zero, right = CGPoint.zero
        var l2: Float = 0, r2: Float = 0
    }

    var body: some View {
        List {
            if pads.isEmpty {
                Section {
                    Label("No controller connected", systemImage: "gamecontroller").font(.headline)
                    Text("Pair it in Settings › Bluetooth, or plug it in. If it is paired and still doesn't show here, iOS doesn't see it as a game controller. Look in its manual for an iOS or Xbox mode and pair it again in that mode.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            ForEach(pads) { pad in
                Section {
                    LabeledContent("Type", value: pad.kind)
                    if let battery = pad.battery { LabeledContent("Battery", value: battery) }
                    if pad.full {
                        sticks(pad)
                        buttonGrid(pad)
                    }
                } header: { Text(pad.name) } footer: {
                    Text(pad.full
                         ? "iOS sees this as a full controller, so it works in EmuPC's games."
                         : "iOS sees only a few buttons on this controller (a remote-style profile), so most PC games can't use it.")
                }
            }
        }
        .navigationTitle("Test a controller").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        .onReceive(timer) { _ in poll() }
        .onAppear { poll() }
    }

    private func sticks(_ pad: Pad) -> some View {
        HStack(spacing: 24) {
            stick(pad.left, label: "L", pressed: pad.pressed.contains("L3"))
            VStack(spacing: 8) {
                trigger("L2", pad.l2)
                trigger("R2", pad.r2)
            }
            stick(pad.right, label: "R", pressed: pad.pressed.contains("R3"))
        }
        .frame(maxWidth: .infinity).padding(.vertical, 8)
    }

    private func stick(_ p: CGPoint, label: String, pressed: Bool) -> some View {
        ZStack {
            Circle().fill(.quaternary)
            Circle().stroke(pressed ? Color.accentColor : .secondary.opacity(0.4), lineWidth: pressed ? 3 : 1)
            Circle().fill(Color.accentColor).frame(width: 18, height: 18)
                .offset(x: p.x * 30, y: -p.y * 30)
            Text(label).font(.caption2.bold()).foregroundStyle(.secondary).offset(y: 32)
        }
        .frame(width: 80, height: 80)
    }

    private func trigger(_ name: String, _ value: Float) -> some View {
        HStack(spacing: 6) {
            Text(name).font(.caption.monospaced())
            ProgressView(value: Double(value)).frame(width: 70)
        }
    }

    private static let names = ["A", "B", "X", "Y", "L1", "R1", "L3", "R3", "Up", "Down", "Left", "Right", "Menu", "Options", "Home"]

    private func buttonGrid(_ pad: Pad) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 5), spacing: 8) {
            ForEach(Self.names, id: \.self) { name in
                let on = pad.pressed.contains(name)
                Text(name).font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 32)
                    .background(on ? Color.accentColor : Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .foregroundStyle(on ? .white : .primary)
                    .animation(.easeOut(duration: 0.08), value: on)
            }
        }
        .padding(.vertical, 4)
    }

    private func poll() {
        var next: [Pad] = GCController.controllers().map { c in
            var pad = Pad(id: "gc-\(UInt(bitPattern: ObjectIdentifier(c)))", name: c.vendorName ?? "Controller", kind: c.productCategory,
                          full: c.extendedGamepad != nil, battery: nil)
            if let b = c.battery, b.batteryState != .unknown || b.batteryLevel > 0 {
                pad.battery = "\(Int((b.batteryLevel * 100).rounded()))%" + (b.batteryState == .charging ? ", charging" : "")
            }
            if let g = c.extendedGamepad {
                let buttons: [(String, GCControllerButtonInput?)] = [
                    ("A", g.buttonA), ("B", g.buttonB), ("X", g.buttonX), ("Y", g.buttonY),
                    ("L1", g.leftShoulder), ("R1", g.rightShoulder),
                    ("L3", g.leftThumbstickButton), ("R3", g.rightThumbstickButton),
                    ("Up", g.dpad.up), ("Down", g.dpad.down), ("Left", g.dpad.left), ("Right", g.dpad.right),
                    ("Menu", g.buttonMenu), ("Options", g.buttonOptions), ("Home", g.buttonHome),
                ]
                pad.pressed = Set(buttons.compactMap { $0.1?.isPressed == true ? $0.0 : nil })
                pad.left = CGPoint(x: CGFloat(g.leftThumbstick.xAxis.value), y: CGFloat(g.leftThumbstick.yAxis.value))
                pad.right = CGPoint(x: CGFloat(g.rightThumbstick.xAxis.value), y: CGFloat(g.rightThumbstick.yAxis.value))
                pad.l2 = g.leftTrigger.value; pad.r2 = g.rightTrigger.value
            } else if let m = c.microGamepad {
                pad.pressed = Set([("A", m.buttonA), ("X", m.buttonX), ("Menu", m.buttonMenu)].compactMap { $0.1.isPressed ? $0.0 : nil })
            }
            return pad
        }
        // Include connected BLE Steam Controllers (2026 Triton / 2015 BLE).
        for sc in SteamControllerManager.shared.testSnapshots() {
            let s = sc.snapshot
            let b = s.buttons
            let bits: [(String, UInt16)] = [
                ("A", 0x1000), ("B", 0x2000), ("X", 0x4000), ("Y", 0x8000),
                ("L1", 0x0100), ("R1", 0x0200), ("L3", 0x0040), ("R3", 0x0080),
                ("Up", 0x0001), ("Down", 0x0002), ("Left", 0x0004), ("Right", 0x0008),
                ("Menu", 0x0010), ("Options", 0x0020), ("Home", 0x0400),
            ]
            let bat = sc.battery.map { "\($0.level)%" + ($0.chargeState == 2 ? ", charging" : "") }
            next.append(Pad(
                id: "sc-\(sc.id.uuidString)",
                name: sc.name,
                kind: s.model.rawValue,
                full: true,
                battery: bat,
                pressed: Set(bits.compactMap { (b & $0.1) != 0 ? $0.0 : nil }),
                left: CGPoint(x: CGFloat(s.lx) / 32768.0, y: CGFloat(s.ly) / 32768.0),
                right: CGPoint(x: CGFloat(s.rx) / 32768.0, y: CGFloat(s.ry) / 32768.0),
                l2: Float(s.leftTrigger) / 255.0,
                r2: Float(s.rightTrigger) / 255.0
            ))
        }
        // Only publish when controller state actually changed (avoids 30 Hz List rebuilds when idle).
        if next != pads { pads = next }
        // Holding B for a second closes the page, so a controller alone can leave it.
        if next.contains(where: { $0.pressed.contains("B") }) {
            if let start = bHeld { if Date().timeIntervalSince(start) > 1 { bHeld = nil; dismiss() } } else { bHeld = Date() }
        } else { bHeld = nil }
    }
}
