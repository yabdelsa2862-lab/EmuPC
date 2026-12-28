// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

@main
struct EmuPCApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("EmuPC", id: "main") {
            RootView()
                .environment(delegate.model)
                .frame(minWidth: 940, minHeight: 560)
                .task { if !AppDelegate.testing { delegate.model.start() } }
        }
        .windowStyle(.hiddenTitleBar)
        .windowBackgroundDragBehavior(.enabled)
        .defaultSize(width: 1320, height: 840)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .toolbar) {
                Button("Reload Library") { delegate.model.reload() }.keyboardShortcut("r")
            }
            CommandGroup(after: .appSettings) {
                Button("Sign Out of Steam") { delegate.model.signOut() }.disabled(delegate.model.setup != .ready || delegate.model.session != nil)
            }
            CommandGroup(replacing: .appInfo) {
                Button("About EmuPC") {
                    NSApp.orderFrontStandardAboutPanel(options: [.credits: NSAttributedString(
                        string: "Windows games run with Wine, DXMT and MoltenVK. EmuPC is free software under the GNU GPL, version 3 or later.",
                        attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])])
                }
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    static let testing = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    @MainActor let model = AppModel()

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !Self.testing else { return .terminateNow }
        Task { @MainActor in
            await model.shutDown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
