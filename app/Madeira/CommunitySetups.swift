// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
import SwiftUI
import UIKit

// EmuPC community setups: setups that work, shared by other players, matched to
// this game and to devices like this one.
//
// The list is setups/index.json in EmuPC's public repository, fetched at most
// once a day and kept in Caches. Each item is a shared setup (GameSetupShare's
// one-line text) with the device it was made on: the model identifier
// ("iPhone17,2") and its RAM in GB. Game details shows the ones for this game,
// the same device first, then the same RAM, then the rest; Apply goes through
// the same "what this setup changes" sheet as a pasted setup.
//
// "Share with other players" opens a prefilled issue on the public repository
// with the setup and this device's model and RAM (nothing else about the
// player); it is added to the list from there. A setup too long for a link is
// copied to the clipboard for the player to paste. Log tag: [community].

struct CommunitySetup: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var steamAppID: Int?
    var program: String?
    var device: String
    var ramGB: Int
    var appVersion: String?
    var note: String?
    var setup: String
}

enum DeviceInfo {
    static var model: String {
        var u = utsname(); uname(&u)
        return withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
    static var ramGB: Int { Int((Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824).rounded()) }
    /// "iPhone17" from "iPhone17,2": the same generation.
    static func family(_ model: String) -> String { String(model.prefix { $0 != "," }) }
}

@MainActor final class CommunitySetups: ObservableObject {
    static let shared = CommunitySetups()
    static let indexURL = URL(string: "https://raw.githubusercontent.com/yabdelsa2862-lab/EmuPC/main/setups/index.json")!
    static let issueURL = "https://github.com/yabdelsa2862-lab/EmuPC/issues/new"

    @Published private(set) var all: [CommunitySetup] = []
    @Published private(set) var loading = false
    private var fetched: Date?

    private static var cacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("community-setups.json")
    }

    private init() {
        if let data = try? Data(contentsOf: Self.cacheURL), let list = try? JSONDecoder().decode([CommunitySetup].self, from: data) {
            all = list
            fetched = (try? Self.cacheURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
    }

    func refreshIfStale() {
        guard !loading, fetched.map({ Date().timeIntervalSince($0) > 86_400 }) ?? true else { return }
        loading = true
        Task {
            defer { loading = false }
            do {
                let (data, response) = try await URLSession.shared.data(from: Self.indexURL)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { fetched = Date(); return }
                let list = try JSONDecoder().decode([CommunitySetup].self, from: data)
                all = list; fetched = Date()
                try? data.write(to: Self.cacheURL, options: .atomic)
                LogStore.shared.log("[community] \(list.count) setups")
            } catch {
                fetched = Date()
                LogStore.shared.log("[community] list not read: \(error.localizedDescription)")
            }
        }
    }

    /// This game's setups, the closest devices first.
    func matches(_ entry: LibraryEntry) -> [CommunitySetup] {
        let program = GameSetup.programName(entry)
        let model = DeviceInfo.model, family = DeviceInfo.family(model), ram = DeviceInfo.ramGB
        func rank(_ s: CommunitySetup) -> Int {
            s.device == model ? 0 : DeviceInfo.family(s.device) == family ? 1 : s.ramGB == ram ? 2 : 3
        }
        return all.filter { s in
            if let id = s.steamAppID, let mine = entry.steamID, id == mine { return true }
            if let p = s.program, p.lowercased() == program { return true }
            return s.title.lowercased() == entry.title.lowercased()
        }
        .sorted { rank($0) < rank($1) }
    }

    static func closeness(_ s: CommunitySetup) -> String {
        if s.device == DeviceInfo.model { return "Same device as yours" }
        if DeviceInfo.family(s.device) == DeviceInfo.family(DeviceInfo.model) { return "Same generation as yours" }
        if s.ramGB == DeviceInfo.ramGB { return "Same RAM as yours" }
        return "\(s.device), \(s.ramGB) GB"
    }

    /// Opens a prefilled issue with this game's setup; false when it could not be made.
    static func share(_ entry: LibraryEntry, note: String) -> Bool {
        guard let text = try? GameSetup(entry: entry).text() else { return false }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let head = """
        **Game:** \(entry.title)
        **Device:** \(DeviceInfo.model), \(DeviceInfo.ramGB) GB RAM, iOS \(UIDevice.current.systemVersion)
        **EmuPC:** \(version)
        **What works:** \(note.isEmpty ? "(describe how it runs)" : note)

        """
        var body = head + "```\n" + text + "\n```"
        var copied = false
        if body.count > 6000 {
            UIPasteboard.general.string = text
            body = head + "The setup is on the clipboard: paste it here.\n"
            copied = true
        }
        var c = URLComponents(string: issueURL)!
        c.queryItems = [URLQueryItem(name: "title", value: "Setup: \(entry.title) on \(DeviceInfo.model)"),
                        URLQueryItem(name: "labels", value: "setup"),
                        URLQueryItem(name: "body", value: body)]
        guard let url = c.url else { return false }
        UIApplication.shared.open(url)
        LogStore.shared.log("[community] share \(entry.title) copied=\(copied ? 1 : 0)")
        return true
    }
}

/// Game details › Setups from other players.
struct CommunitySetupsSection: View {
    let entry: LibraryEntry
    var apply: (CommunitySetup) -> Void
    @ObservedObject private var community = CommunitySetups.shared
    @State private var sharing = false
    @State private var note = ""

    var body: some View {
        let matches = community.matches(entry)
        Section {
            ForEach(matches.prefix(5)) { s in
                Button { apply(s) } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Label(CommunitySetups.closeness(s), systemImage: s.device == DeviceInfo.model ? "checkmark.seal.fill" : "person.2.fill")
                            .font(.subheadline.weight(.semibold))
                        if let n = s.note, !n.isEmpty { Text(n).font(.caption).foregroundStyle(.secondary).lineLimit(3) }
                    }
                }
            }
            Button("Share with other players", systemImage: "person.2.wave.2") { sharing = true }
                .alert("Share this setup", isPresented: $sharing) {
                    TextField("How does it run?", text: $note)
                    Button("Share") { _ = CommunitySetups.share(entry, note: note) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Opens a post on EmuPC's GitHub with this game's setup and your device model and RAM. You post it yourself.")
                }
        } header: { Text("Setups from other players") } footer: {
            Text(matches.isEmpty
                 ? "No one has shared a setup for this game yet. If it runs well, share yours."
                 : "Setups that worked for other players, the closest to your \(DeviceInfo.model) first.")
        }
        .onAppear { community.refreshIfStale() }
    }
}
