// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Photos
import ReplayKit
import SwiftUI

// EmuPC instant replay: with Settings › Instant replay on, ReplayKit keeps the
// last 30 seconds of the game (picture and game sound, never the microphone)
// while a library game runs, and "Save last 30 seconds" in the in-game guide
// and the session menu writes them to Photos. ReplayKit asks once to record
// the screen; Photos asks once to add the clip. Buffering stops with the game.
// Log tag: [replay].

@MainActor final class InstantReplay: ObservableObject {
    static let shared = InstantReplay()
    static let key = "emupcInstantReplay"
    static var on: Bool { UserDefaults.standard.bool(forKey: key) }
    static let seconds: TimeInterval = 30

    @Published private(set) var buffering = false
    @Published var message: String?

    private var recorder: RPScreenRecorder { .shared() }

    /// A library game started.
    func gameStarted() {
        guard Self.on, !buffering, recorder.isAvailable else { return }
        recorder.isMicrophoneEnabled = false
        recorder.startClipBuffering { [weak self] error in
            Task { @MainActor in
                if let error {
                    LogStore.shared.log("[replay] not buffering: \(error.localizedDescription)")
                } else {
                    self?.buffering = true
                    LogStore.shared.log("[replay] buffering the last \(Int(Self.seconds)) s")
                }
            }
        }
    }

    /// The game ended.
    func gameEnded() {
        guard buffering else { return }
        buffering = false
        recorder.stopClipBuffering { _ in }
    }

    func save() {
        guard buffering else {
            show(Self.on ? "Instant replay is starting. Try again in a moment." : "Turn on Instant replay in Settings first.")
            return
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("EmuPC-replay-\(Int(Date().timeIntervalSince1970)).mp4")
        recorder.exportClip(to: url, duration: Self.seconds) { [weak self] error in
            Task { @MainActor in
                if let error {
                    LogStore.shared.log("[replay] export failed: \(error.localizedDescription)")
                    self?.show("The clip couldn't be saved.")
                    return
                }
                self?.addToPhotos(url)
            }
        }
    }

    private func addToPhotos(_ url: URL) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                Task { @MainActor in self.show("Allow EmuPC to add to Photos in Settings to save clips.") }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }) { ok, error in
                try? FileManager.default.removeItem(at: url)
                Task { @MainActor in
                    LogStore.shared.log("[replay] saved=\(ok ? 1 : 0) \(error?.localizedDescription ?? "")")
                    self.show(ok ? "Saved the last 30 seconds to Photos." : "The clip couldn't be saved.")
                }
            }
        }
    }

    private func show(_ text: String) {
        message = text
        LibraryModel.shared.sessionMessage = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            if LibraryModel.shared.sessionMessage == text { LibraryModel.shared.sessionMessage = "" }
        }
    }
}

/// Settings › Instant replay.
struct InstantReplaySettingsSection: View {
    @AppStorage(InstantReplay.key) private var on = false

    var body: some View {
        Section {
            Toggle("Instant replay", isOn: $on)
        } header: { Text("Clips") } footer: {
            Text("Keeps the last 30 seconds of the game while you play, picture and game sound only. Save them to Photos from the in-game menu. Takes effect from the next game.")
        }
    }
}
