// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import SwiftUI
import UIKit

// EmuPC laptop mode for a foldable iPhone (the iPhone Duo): held sideways and
// half open like a small laptop, the game moves to the top half and the bottom
// half becomes a trackpad and a row of keys. Flat or closed, the game fills the
// screen again.
//
// The hinge comes from UIKit's UIHingeInteraction (iOS 27.1), added to the key
// window when a game starts. Laptop mode is on while the hinge is partly open
// (status .partiallyOpen, between 50° and 160°) and the screen is wider than it
// is tall. ContentView.gameRect lays the game out in `gameBounds`, and the
// session view draws LaptopPanel in the rest. Settings › Laptop mode turns it
// off. Log tag: [laptop].

@MainActor final class LaptopMode: ObservableObject {
    static let shared = LaptopMode()
    static let key = "emupcLaptopMode"
    static var enabled: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }

    @Published private(set) var active = false
    /// The hinge was seen at all: this device folds.
    @Published private(set) var foldable = false
    private var angle: CGFloat = .pi
    private var partlyOpen = false
    private var installed: UIView?
    private var interaction: AnyObject?
    private var rotation: NSObjectProtocol?

    func install() {
        guard #available(iOS 27.1, *) else { return }
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows).first(where: { $0.isKeyWindow }), installed !== window else { return }
        let hinge = UIHingeInteraction { [weak self] _, update in
            guard let self else { return }
            guard let h = update.hinge else { self.partlyOpen = false; self.evaluate(); return }
            self.foldable = true
            self.angle = h.angle
            let degrees = h.angle * 180 / .pi
            self.partlyOpen = h.status == .partiallyOpen && degrees >= 50 && degrees <= 160
            self.evaluate()
        }
        window.addInteraction(hinge)
        installed = window
        interaction = hinge
        if rotation == nil {
            rotation = NotificationCenter.default.addObserver(forName: UIDevice.orientationDidChangeNotification, object: nil, queue: nil) { _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { LaptopMode.shared.evaluate() }
            }
        }
    }

    /// Re-checked on hinge updates and when the screen turns.
    func evaluate() {
        let window = installed
        let wide = (window?.bounds.width ?? 0) > (window?.bounds.height ?? 1)
        let now = Self.enabled && partlyOpen && wide && LibraryModel.shared.current != nil
        guard now != active else { return }
        active = now
        LogStore.shared.log("[laptop] \(now ? "on" : "off") angle=\(Int(angle * 180 / .pi))°")
        MetalBackedView.refreshDisplayMode(reason: "laptop")
    }

    /// The part of `bounds` the game gets: the top half in laptop mode.
    static func gameBounds(_ bounds: CGRect) -> CGRect {
        guard MainActor.assumeIsolated({ shared.active }) else { return bounds }
        return CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height / 2)
    }
}

/// Settings › Laptop mode.
struct LaptopModeSettingsSection: View {
    @AppStorage(LaptopMode.key) private var on = true

    var body: some View {
        Section {
            Toggle("Laptop mode", isOn: $on)
        } header: { Text("Foldable iPhone") } footer: {
            Text("Held sideways and half open, the game moves to the top half and the bottom half becomes a trackpad and keys.")
        }
    }
}

/// The bottom half in laptop mode: a trackpad and keys.
struct LaptopPanel: View {
    @State private var last: CGPoint?
    @State private var travel: CGFloat = 0
    @State private var began = Date()
    @State private var carry = CGSize.zero
    private let speed: CGFloat = 2.2
    private static let keys: [(String, Int32)] = [("Esc", 0x1B), ("Tab", 0x09), ("Space", 0x20), ("Enter", 0x0D),
                                                 ("E", 0x45), ("R", 0x52), ("F", 0x46), ("Shift", 0xA0),
                                                 ("1", 0x31), ("2", 0x32), ("3", 0x33), ("Ctrl", 0xA2)]

    var body: some View {
        HStack(spacing: 10) {
            VStack(spacing: 8) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                    ForEach(Self.keys, id: \.1) { key in KeyCap(label: key.0, vk: key.1) }
                }
                HStack(spacing: 6) {
                    KeyCap(label: "W", vk: 0x57); KeyCap(label: "A", vk: 0x41); KeyCap(label: "S", vk: 0x53); KeyCap(label: "D", vk: 0x44)
                }
                Button { MetalBackedView.toggleKeyboard() } label: {
                    Label("Keyboard", systemImage: "keyboard").frame(maxWidth: .infinity)
                }.buttonStyle(.bordered)
            }
            .frame(maxWidth: 300)
            trackpad
        }
        .padding(10)
        .background(.black)
    }

    private var trackpad: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.white.opacity(0.08))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(.white.opacity(0.15)))
            .overlay(alignment: .bottom) {
                HStack(spacing: 8) { MouseCap(label: "Left", right: false); MouseCap(label: "Right", right: true) }.padding(8)
            }
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    if last == nil { began = Date(); travel = 0; carry = .zero }
                    let p = v.location
                    if let l = last {
                        let dx = (p.x - l.x) * speed + carry.width, dy = (p.y - l.y) * speed + carry.height
                        let ix = dx.rounded(.towardZero), iy = dy.rounded(.towardZero)
                        carry = CGSize(width: dx - ix, height: dy - iy)
                        travel += abs(p.x - l.x) + abs(p.y - l.y)
                        if ix != 0 || iy != 0 { HardwareInput.shared.postRelative(Int32(ix), Int32(iy)) }
                    }
                    last = p
                }
                .onEnded { _ in
                    if travel < 10 && Date().timeIntervalSince(began) < 0.3 {
                        winios_pointer(0, 0, 0x0002, 0)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { winios_pointer(0, 0, 0x0004, 0) }
                    }
                    last = nil
                })
    }
}

private struct KeyCap: View {
    let label: String
    let vk: Int32
    @State private var down = false
    var body: some View {
        Text(label).font(.caption.weight(.semibold)).foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 34)
            .background(down ? Color.white.opacity(0.35) : Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in if !down { down = true; winios_post_key(vk, 1) } }
                .onEnded { _ in if down { down = false; winios_post_key(vk, 0) } })
            .onDisappear { if down { down = false; winios_post_key(vk, 0) } }
    }
}

private struct MouseCap: View {
    let label: String
    let right: Bool
    @State private var down = false
    var body: some View {
        Text(label).font(.caption.weight(.semibold)).foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 36)
            .background(down ? Color.white.opacity(0.35) : Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in if !down { down = true; winios_pointer(0, 0, right ? 0x0008 : 0x0002, 0) } }
                .onEnded { _ in if down { down = false; winios_pointer(0, 0, right ? 0x0010 : 0x0004, 0) } })
            .onDisappear { if down { down = false; winios_pointer(0, 0, right ? 0x0010 : 0x0004, 0) } }
    }
}
