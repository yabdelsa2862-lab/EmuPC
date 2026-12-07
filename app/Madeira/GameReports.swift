// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
import SwiftUI
import UIKit

// EmuPC game reports: how a game runs for other players, and a button to add one.
//
// "Report how it runs" opens the public repository's "How a game runs" issue form
// (.github/ISSUE_TEMPLATE/game-report.yml) filled in with the game, the result the
// player picked, its store, this device's model, RAM and iOS version, and EmuPC's
// version: nothing else about the player. The repository's workflow counts the
// reports into docs/reports.json (tools/make-game-reports.py), which the Games page
// and this section read, fetched at most once a day and kept in Caches.
// Log tag: [reports].

struct GameReportSummary: Codable, Hashable {
    struct Issue: Codable, Hashable { var number: Int; var result: String; var created: String }
    struct Note: Codable, Hashable { var number: Int; var text: String }
    var game: String
    var reports: Int
    var results: [String: Int]
    var devices: [String]
    var stores: [String]?
    var latestVersion: String?
    var issues: [Issue]?
    var notes: [Note]?
}

@MainActor final class GameReports: ObservableObject {
    static let shared = GameReports()
    static let indexURL = URL(string: "https://yabdelsa2862-lab.github.io/EmuPC/reports.json")!
    static let formURL = "https://github.com/yabdelsa2862-lab/EmuPC/issues/new"
    /// The form's choices, in order.
    static let results = ["Plays well", "Plays, with problems", "Starts, but isn't playable", "Doesn't start"]

    private struct Index: Codable { var games: [GameReportSummary] }
    @Published private(set) var games: [String: GameReportSummary] = [:]
    private var fetched: Date?
    private var loading = false

    private static var cacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("game-reports.json")
    }

    private init() {
        if let data = try? Data(contentsOf: Self.cacheURL), let index = try? JSONDecoder().decode(Index.self, from: data) {
            games = Self.keyed(index.games)
            fetched = (try? Self.cacheURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
    }

    /// The same grouping as tools/make-game-reports.py: lower case, letters and digits.
    nonisolated static func key(_ name: String) -> String {
        let ascii = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789")
        return name.lowercased().components(separatedBy: ascii.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func keyed(_ list: [GameReportSummary]) -> [String: GameReportSummary] {
        Dictionary(list.map { (key($0.game), $0) }, uniquingKeysWith: { a, _ in a })
    }

    func refreshIfStale() {
        guard !loading, fetched.map({ Date().timeIntervalSince($0) > 86_400 }) ?? true else { return }
        loading = true
        Task {
            defer { loading = false }
            do {
                let (data, response) = try await URLSession.shared.data(from: Self.indexURL)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { fetched = Date(); return }
                let index = try JSONDecoder().decode(Index.self, from: data)
                games = Self.keyed(index.games); fetched = Date()
                try? data.write(to: Self.cacheURL, options: .atomic)
                LogStore.shared.log("[reports] \(index.games.count) games")
            } catch {
                fetched = Date()
                LogStore.shared.log("[reports] list not read: \(error.localizedDescription)")
            }
        }
    }

    func summary(for entry: LibraryEntry) -> GameReportSummary? { games[Self.key(entry.title)] }

    /// Where the game came from, as the form names it.
    static func store(_ entry: LibraryEntry) -> String {
        if entry.steamAppID != nil { return "Steam" }
        if entry.gogProductID != nil { return "GOG" }
        if entry.epicAppName != nil { return "Epic Games" }
        if entry.eaOfferID != nil { return "EA app" }
        if entry.itchGameID != nil { return "itch.io" }
        if entry.amazonProductID != nil { return "Amazon Games" }
        return "Added by hand"
    }

    /// Opens the filled-in report form; the player checks it and submits it on GitHub.
    static func report(_ entry: LibraryEntry, result: String) {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        var c = URLComponents(string: formURL)!
        c.queryItems = [
            URLQueryItem(name: "template", value: "game-report.yml"),
            URLQueryItem(name: "title", value: "Report: \(entry.title) (\(result))"),
            URLQueryItem(name: "game", value: entry.title),
            URLQueryItem(name: "result", value: result),
            URLQueryItem(name: "store", value: store(entry)),
            URLQueryItem(name: "device", value: "\(DeviceInfo.model), \(DeviceInfo.ramGB) GB RAM, iOS \(UIDevice.current.systemVersion)"),
            URLQueryItem(name: "version", value: version),
        ]
        guard let url = c.url else { return }
        UIApplication.shared.open(url)
        LogStore.shared.log("[reports] form opened result=\(result)")
    }
}

/// Game details › How it runs for other players, and Report how it runs.
struct GameReportsSection: View {
    let entry: LibraryEntry
    @ObservedObject private var reports = GameReports.shared
    @State private var choosing = false

    var body: some View {
        Section {
            if let summary = reports.summary(for: entry) {
                ForEach(GameReports.results.filter { (summary.results[$0] ?? 0) > 0 }, id: \.self) { result in
                    LabeledContent(result, value: "\(summary.results[result] ?? 0)")
                }
                if !summary.devices.isEmpty {
                    Text("On " + summary.devices.prefix(3).joined(separator: "; ")).font(.caption).foregroundStyle(.secondary)
                }
                if let note = summary.notes?.first {
                    Text("“\(note.text)”").font(.caption).foregroundStyle(.secondary)
                }
                if let number = summary.issues?.first?.number,
                   let url = URL(string: "https://github.com/yabdelsa2862-lab/EmuPC/issues/\(number)") {
                    Link(destination: url) { Label("Read the reports", systemImage: "text.bubble") }
                }
            }
            Button { choosing = true } label: { Label("Report how it runs", systemImage: "checkmark.message") }
                .confirmationDialog("How does \(entry.title) run?", isPresented: $choosing, titleVisibility: .visible) {
                    ForEach(GameReports.results, id: \.self) { result in
                        Button(result) { GameReports.report(entry, result: result) }
                    }
                    Button("Cancel", role: .cancel) {}
                }
        } header: {
            Text("How it runs for other players")
        } footer: {
            Text(reports.summary(for: entry) == nil
                 ? "No reports for this game yet. Reporting opens a short form on GitHub with the game, your choice, this device's model, RAM and iOS version, and EmuPC's version filled in. You check it and submit it there; it then shows on EmuPC's Games page."
                 : "Reporting opens a short form on GitHub with the game, your choice, this device's model, RAM and iOS version, and EmuPC's version filled in. You check it and submit it there.")
        }
        .onAppear { reports.refreshIfStale() }
    }
}
