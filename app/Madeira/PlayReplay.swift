// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import SwiftUI
import UIKit

// EmuPC Replay: your year of play, told as a story you tap through.
//
// PlayJournal keeps one small record per library session (game, start, end,
// peak memory, frames drawn) in Application Support/emupc-play-journal.json.
// SessionDoctor feeds it: begin() at the start, end() when a session ends
// inside EmuPC, checkPreviousSession() for a session that ended with the app
// (counted up to its last sample). Sessions under a minute are not kept.
// ReplayStats turns one year of it into the numbers, and ReplayView into a
// full-screen story: a boot screen, hours, top game, top five, the year as a
// grid of days, the hours of the day as a clock, a play style, what the
// emulator did, and a card to share. Log tag: [replay].

struct PlaySession: Codable, Equatable {
    var game: UUID
    var title: String
    var steamAppID: Int?
    var start: Date
    var end: Date
    var peakMB: Int
    /// Frames the game presented (madeira_frame_count), 0 when unknown.
    var frames: UInt64
    /// The session ended with the app (iOS closed EmuPC, or a crash).
    var closedWithApp: Bool

    var seconds: TimeInterval { max(0, end.timeIntervalSince(start)) }
}

final class PlayJournal {
    static let shared = PlayJournal()

    private(set) var sessions: [PlaySession] = []
    private var framesAtStart: UInt64 = 0
    private let queue = DispatchQueue(label: "emupc.play-journal", qos: .utility)

    private static var url: URL {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("emupc-play-journal.json")
    }

    private init() {
        if let data = try? Data(contentsOf: Self.url),
           let saved = try? JSONDecoder().decode([PlaySession].self, from: data) {
            sessions = saved
        }
    }

    func begin() { framesAtStart = madeira_frame_count() }

    /// A session that ended inside EmuPC (closedWithApp false), or one found at the
    /// next start (true: its frames are unknown).
    func add(_ record: SessionRecord, end: Date, closedWithApp: Bool) {
        guard end.timeIntervalSince(record.started) >= 60 else { return }
        let now = madeira_frame_count()
        let frames = closedWithApp || now < framesAtStart ? 0 : now - framesAtStart
        let entry = LibraryModel.shared.entries.first { $0.id == record.id }
        let session = PlaySession(game: record.id, title: record.title,
                                  steamAppID: entry?.steamAppID ?? entry?.steamID,
                                  start: record.started, end: end, peakMB: record.peakMB,
                                  frames: frames, closedWithApp: closedWithApp)
        sessions.append(session)
        let snapshot = sessions
        queue.async { try? JSONEncoder().encode(snapshot).write(to: Self.url, options: .atomic) }
        LogStore.shared.log("[replay] kept \(record.title) \(Int(session.seconds / 60)) min frames=\(frames)\(closedWithApp ? " closed-with-app" : "")")
    }

    // MARK: Sessions from before the journal

    private static let importedKey = "emupcReplayImportedLogs"

    /// The journal starts empty, but EmuPC keeps the newest 40 game logs
    /// (Documents/logs/<exe>-<yyyy-MM-dd_HH-mm-ss>.txt, LogStore.startSessionLog).
    /// Each has "[HH:mm:ss.SSS] [INFO] [doctor] watching <title>" at the start and,
    /// when the game ended inside EmuPC, "[doctor] ended <title> peak=<n>MB". Those
    /// become sessions, once per file; a log without "ended" ends at its last write
    /// and counts as closed with the app. `titles` maps library titles to their ids.
    func importLogs(titles: [String: UUID]) {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("logs")
        var done = Set(UserDefaults.standard.stringArray(forKey: Self.importedKey) ?? [])
        let files = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "txt" && !done.contains($0.lastPathComponent) }
        guard !files.isEmpty else { return }
        var found: [PlaySession] = []
        for file in files {
            done.insert(file.lastPathComponent)
            let name = file.deletingPathExtension().lastPathComponent
            guard name.count > 20, let named = Self.stamp(String(name.suffix(19))),
                  let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { continue }
            guard let (watchTime, title) = Self.line(in: data, after: "[doctor] watching ") else { continue }
            let start = Self.date(watchTime, near: named)
            var end = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? start
            var peak = 0
            var closed = true
            if let (endTime, rest) = Self.line(in: data, after: "[doctor] ended ") {
                end = Self.date(endTime, near: start)
                closed = false
                if let range = rest.range(of: " peak=") {
                    peak = Int(rest[range.upperBound...].prefix { $0.isNumber }) ?? 0
                }
            }
            guard end.timeIntervalSince(start) >= 60, end.timeIntervalSince(start) < 24 * 3600 else { continue }
            let id = titles[title] ?? Self.stableID(title)
            found.append(PlaySession(game: id, title: title, steamAppID: nil, start: start, end: end,
                                     peakMB: peak, frames: 0, closedWithApp: closed))
        }
        // A session the journal already has (same game, started within 2 minutes) is not added twice.
        // One run can have two names (a launcher and its game: PlayGTAV.exe and
        // Rockstar-Games-Launcher.exe link the same log), so the import dedupes itself too.
        var fresh: [PlaySession] = []
        for new in found.sorted(by: { $0.start < $1.start })
        where !(sessions + fresh).contains(where: { $0.title == new.title && abs($0.start.timeIntervalSince(new.start)) < 120 }) {
            fresh.append(new)
        }
        UserDefaults.standard.set(Array(done), forKey: Self.importedKey)
        guard !fresh.isEmpty else { return }
        sessions = (sessions + fresh).sorted { $0.start < $1.start }
        let snapshot = sessions
        queue.async { try? JSONEncoder().encode(snapshot).write(to: Self.url, options: .atomic) }
        LogStore.shared.log("[replay] imported \(fresh.count) session(s) from \(files.count) game log(s)")
    }

    /// The first line with `marker`: its "[HH:mm:ss" time and the rest of the line.
    private static func line(in data: Data, after marker: String) -> (time: DateComponents, rest: String)? {
        guard let range = data.range(of: Data(marker.utf8)) else { return nil }
        let lineEnd = data[range.upperBound...].firstIndex(of: 0x0A) ?? data.endIndex
        let rest = String(decoding: data[range.upperBound..<lineEnd], as: UTF8.self)
        var lineStart = range.lowerBound
        while lineStart > data.startIndex, data[lineStart - 1] != 0x0A { lineStart -= 1 }
        let head = String(decoding: data[lineStart..<min(lineStart + 13, range.lowerBound)], as: UTF8.self)
        let parts = head.dropFirst().prefix(8).split(separator: ":").compactMap { Int($0) }
        guard head.hasPrefix("["), parts.count == 3 else { return nil }
        let title = rest.range(of: " peak=").map { String(rest[..<$0.lowerBound]) } ?? rest
        return (DateComponents(hour: parts[0], minute: parts[1], second: parts[2]), marker.hasSuffix("watching ") ? title.trimmingCharacters(in: .whitespaces) : rest)
    }

    /// A clock time on the day of `near`, or the next day when that would be before it.
    /// "yyyy-MM-dd_HH-mm-ss" in local time. Not DateFormatter: making one here, just after a
    /// game ended, crashed inside ICU (a freed pointer in its locale data).
    private static func stamp(_ text: String) -> Date? {
        let parts = text.split(whereSeparator: { $0 == "-" || $0 == "_" }).compactMap { Int32($0) }
        guard text.utf8.count == 19, parts.count == 6 else { return nil }
        var tm = tm()
        tm.tm_year = parts[0] - 1900; tm.tm_mon = parts[1] - 1; tm.tm_mday = parts[2]
        tm.tm_hour = parts[3]; tm.tm_min = parts[4]; tm.tm_sec = parts[5]; tm.tm_isdst = -1
        let seconds = mktime(&tm)
        return seconds == -1 ? nil : Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    private static func date(_ time: DateComponents, near: Date) -> Date {
        let calendar = Calendar.current
        guard let same = calendar.date(bySettingHour: time.hour ?? 0, minute: time.minute ?? 0, second: time.second ?? 0, of: near) else { return near }
        return same < near.addingTimeInterval(-3600) ? calendar.date(byAdding: .day, value: 1, to: same) ?? same : same
    }

    /// The same id for the same title every time (a game no longer in the library).
    private static func stableID(_ title: String) -> UUID {
        var a: UInt64 = 0xcbf29ce484222325, b: UInt64 = 0x84222325cbf29ce4
        for byte in title.utf8 { a = (a ^ UInt64(byte)) &* 0x100000001b3; b = (b ^ UInt64(byte)) &* 0x1000193 &+ a }
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 { bytes[i] = UInt8(truncatingIfNeeded: a >> (i * 8)); bytes[i + 8] = UInt8(truncatingIfNeeded: b >> (i * 8)) }
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    func sessions(in year: Int) -> [PlaySession] {
        let calendar = Calendar.current
        return sessions.filter { calendar.component(.year, from: $0.start) == year }
    }
}

// MARK: - Numbers

struct ReplayStats {
    struct Game: Identifiable {
        var id: UUID
        var title: String
        var seconds: TimeInterval
        var sessions: Int
        var days: Int
    }

    enum Style: String {
        case nightOwl, earlyBird, marathoner, sampler, loyalist, weekendWarrior, tinkerer, regular

        var name: String {
            switch self {
            case .nightOwl: return "The Night Shift"
            case .earlyBird: return "The Sunrise Run"
            case .marathoner: return "The Marathoner"
            case .sampler: return "The Collector"
            case .loyalist: return "The Loyalist"
            case .weekendWarrior: return "The Weekend Boss"
            case .tinkerer: return "The Tinkerer"
            case .regular: return "The Daily Player"
            }
        }
        var line: String {
            switch self {
            case .nightOwl: return "Most of your play happened after 10 PM. Your phone knows the dark well."
            case .earlyBird: return "You played before most people had coffee. A PC game on the way to class counts."
            case .marathoner: return "When you sit down, you stay. Your sessions run longer than a feature film."
            case .sampler: return "Why play one game when you can try all of them? Your library is a buffet."
            case .loyalist: return "One game had your heart. Everything else was a short visit."
            case .weekendWarrior: return "Weekdays are for everything else. Saturday and Sunday are for this."
            case .tinkerer: return "Short sessions, lots of restarts. You tune configs like other people tune guitars."
            case .regular: return "A little here, a little there. You made play part of your days."
            }
        }
        var symbol: String {
            switch self {
            case .nightOwl: return "moon.stars.fill"
            case .earlyBird: return "sunrise.fill"
            case .marathoner: return "figure.run"
            case .sampler: return "square.stack.3d.up.fill"
            case .loyalist: return "heart.fill"
            case .weekendWarrior: return "calendar.badge.clock"
            case .tinkerer: return "wrench.and.screwdriver.fill"
            case .regular: return "gamecontroller.fill"
            }
        }
        var colors: [Color] {
            switch self {
            case .nightOwl: return [ReplayPalette.navy, Color(red: 0.1, green: 0.25, blue: 0.6), ReplayPalette.teal]
            case .earlyBird: return [ReplayPalette.amber, ReplayPalette.coral, Color(red: 1, green: 0.85, blue: 0.4)]
            case .marathoner: return [ReplayPalette.crimson, ReplayPalette.coral, ReplayPalette.wine]
            case .sampler: return [ReplayPalette.teal, ReplayPalette.amber, ReplayPalette.navy]
            case .loyalist: return [ReplayPalette.crimson, ReplayPalette.coral, ReplayPalette.wine]
            case .weekendWarrior: return [ReplayPalette.teal, Color(red: 0.2, green: 0.75, blue: 0.4), ReplayPalette.navy]
            case .tinkerer: return [ReplayPalette.deepTeal, ReplayPalette.teal, ReplayPalette.amber]
            case .regular: return [ReplayPalette.navy, ReplayPalette.teal, ReplayPalette.coral]
            }
        }
    }

    let year: Int
    let sessions: [PlaySession]
    let totalSeconds: TimeInterval
    let games: [Game]
    let hourSeconds: [TimeInterval]          // 24
    let daySeconds: [Int: TimeInterval]      // day of year (1...366)
    let longestStreak: Int
    let busiestDay: (date: Date, seconds: TimeInterval)?
    let longest: PlaySession?
    let frames: UInt64
    let peakMB: Int
    let comebacks: Int
    let style: Style

    var hours: Double { totalSeconds / 3600 }
    var primeHour: Int { hourSeconds.indices.max { hourSeconds[$0] < hourSeconds[$1] } ?? 21 }
    var activeDays: Int { daySeconds.count }
    /// Enough to tell a story (else Replay shows its warm-up page).
    var enough: Bool { totalSeconds >= 600 }

    init(year: Int, sessions: [PlaySession]) {
        let calendar = Calendar.current
        self.year = year
        self.sessions = sessions
        totalSeconds = sessions.reduce(0) { $0 + $1.seconds }

        var byGame: [UUID: Game] = [:]
        var gameDays: [UUID: Set<Int>] = [:]
        var hours = [TimeInterval](repeating: 0, count: 24)
        var days: [Int: TimeInterval] = [:]
        var weekend: TimeInterval = 0
        for session in sessions {
            byGame[session.game, default: Game(id: session.game, title: session.title, seconds: 0, sessions: 0, days: 0)].seconds += session.seconds
            byGame[session.game]?.sessions += 1
            byGame[session.game]?.title = session.title
            // Spread the session over the hours (and days) it covered.
            var cursor = session.start
            while cursor < session.end {
                let next = min(session.end, calendar.dateInterval(of: .hour, for: cursor)?.end ?? session.end)
                let part = next.timeIntervalSince(cursor)
                hours[calendar.component(.hour, from: cursor)] += part
                if calendar.component(.year, from: cursor) == year {
                    let day = calendar.ordinality(of: .day, in: .year, for: cursor) ?? 1
                    days[day, default: 0] += part
                    gameDays[session.game, default: []].insert(day)
                }
                let weekday = calendar.component(.weekday, from: cursor)
                if weekday == 1 || weekday == 7 { weekend += part }
                if next <= cursor { break }
                cursor = next
            }
        }
        for (id, set) in gameDays { byGame[id]?.days = set.count }
        games = byGame.values.sorted { $0.seconds > $1.seconds }
        hourSeconds = hours
        daySeconds = days

        var best = 0, run = 0, previous = -10
        for day in days.keys.sorted() {
            run = day == previous + 1 ? run + 1 : 1
            best = max(best, run); previous = day
        }
        longestStreak = best
        if let top = days.max(by: { $0.value < $1.value }),
           let start = calendar.date(from: DateComponents(year: year, month: 1, day: 1)),
           let date = calendar.date(byAdding: .day, value: top.key - 1, to: start) {
            busiestDay = (date, top.value)
        } else {
            busiestDay = nil
        }
        longest = sessions.max { $0.seconds < $1.seconds }
        frames = sessions.reduce(0) { $0 + $1.frames }
        peakMB = sessions.map(\.peakMB).max() ?? 0
        comebacks = sessions.filter(\.closedWithApp).count

        // The play style: the first that fits, in this order.
        let total = max(totalSeconds, 1)
        let night = (0..<24).filter { $0 >= 22 || $0 < 4 }.reduce(0) { $0 + hours[$1] } / total
        let morning = (5..<10).reduce(0) { $0 + hours[$1] } / total
        let average = totalSeconds / Double(max(sessions.count, 1))
        let topShare = (games.first?.seconds ?? 0) / total
        if night > 0.4 { style = .nightOwl }
        else if morning > 0.3 { style = .earlyBird }
        else if topShare > 0.6, games.count > 1 { style = .loyalist }
        else if average > 90 * 60 { style = .marathoner }
        else if games.count >= 8, topShare < 0.3 { style = .sampler }
        else if weekend / total > 0.55 { style = .weekendWarrior }
        else if average < 12 * 60, sessions.count >= 5 { style = .tinkerer }
        else { style = .regular }
    }

    static func current() -> ReplayStats {
        let year = Calendar.current.component(.year, from: Date())
        // In the first week of January, last year's Replay is still the one to show.
        let month = Calendar.current.component(.month, from: Date())
        let day = Calendar.current.component(.day, from: Date())
        let shown = month == 1 && day <= 7 && !PlayJournal.shared.sessions(in: year - 1).isEmpty ? year - 1 : year
        return ReplayStats(year: shown, sessions: PlayJournal.shared.sessions(in: shown))
    }
}

// MARK: - Presenting

@MainActor final class PlayReplay: ObservableObject {
    static let shared = PlayReplay()
    @Published var shown = false
    /// The year's numbers, once the game logs are read (refresh()).
    @Published private(set) var stats: ReplayStats?
    @Published private var hiddenYear = UserDefaults.standard.integer(forKey: "emupcReplayBannerHidden")
    private var busy = false

    /// Replay is the Library's banner from December 1 to January 7, when there is
    /// enough to show and the banner was not hidden for that year.
    static let enabledKey = "emupcReplayOn"
    /// Settings › Appearance › Replay. Off hides the banner and the menu entry; the
    /// journal keeps recording.
    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    /// The year whose Replay was watched to its #1 game: until then the banner keeps it secret.
    @Published private var watchedYear = UserDefaults.standard.integer(forKey: "emupcReplayWatched")
    func watched(_ year: Int) -> Bool { watchedYear == year }
    func markWatched(_ year: Int) {
        guard watchedYear != year else { return }
        UserDefaults.standard.set(year, forKey: "emupcReplayWatched")
        watchedYear = year
    }

    var heroStats: ReplayStats? {
        guard Self.enabled, let stats, stats.enough, hiddenYear != stats.year else { return nil }
        let calendar = Calendar.current, now = Date()
        let month = calendar.component(.month, from: now), day = calendar.component(.day, from: now)
        return month == 12 || (month == 1 && day <= 7) ? stats : nil
    }

    func hideBanner() {
        guard let year = stats?.year else { return }
        UserDefaults.standard.set(year, forKey: "emupcReplayBannerHidden")
        withAnimation { hiddenYear = year }
    }

    /// Reads any game logs not imported yet (PlayJournal.importLogs) off the main
    /// thread, then works out the year.
    func refresh(then done: (() -> Void)? = nil) {
        guard !busy else { return }
        busy = true
        var titles: [String: UUID] = [:]
        for entry in LibraryModel.shared.entries { titles[entry.title] = entry.id }
        DispatchQueue.global(qos: .utility).async {
            PlayJournal.shared.importLogs(titles: titles)
            let fresh = ReplayStats.current()
            DispatchQueue.main.async {
                self.busy = false
                withAnimation(.easeInOut(duration: 0.5)) { self.stats = fresh }
                done?()
            }
        }
    }

    func open() {
        refresh {
            LogStore.shared.log("[replay] opened sessions=\(PlayJournal.shared.sessions.count)")
            self.shown = true
        }
    }
}

struct PlayReplayPresenter: ViewModifier {
    @ObservedObject private var replay = PlayReplay.shared
    func body(content: Content) -> some View {
        content
            .onAppear { replay.refresh() }
            .fullScreenCover(isPresented: $replay.shown) {
            ReplayView(stats: replay.stats ?? .current()) { replay.shown = false }
        }
    }
}

// MARK: - The story

struct ReplayView: View {
    let stats: ReplayStats
    var close: () -> Void

    @State private var page = 0
    /// The page timer lives in its own object, watched only by the bars at the top:
    /// a 30 Hz @State here rebuilt every page view 30 times a second.
    @StateObject private var clock = ReplayPageClock()

    private var pages: [Int] { stats.enough ? Array(0..<9) : [100] }

    var body: some View {
        ZStack {
            ReplayBackdrop(colors: palette(pages[page]))
                .animation(.easeInOut(duration: 1.2), value: page)
            content(pages[page])
                .id(page)
                .transition(.asymmetric(insertion: .opacity.combined(with: .scale(scale: 1.08)),
                                        removal: .opacity.combined(with: .scale(scale: 0.94))))
                .padding(.horizontal, 28)
                .padding(.top, 70).padding(.bottom, 40)
            // Tap left for back, right for next; hold to pause.
            HStack(spacing: 0) {
                Color.clear.contentShape(Rectangle()).onTapGesture { go(-1) }
                Color.clear.contentShape(Rectangle()).onTapGesture { go(1) }
                    .frame(maxWidth: .infinity)
            }
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.25).onChanged { _ in clock.paused = true })
            .simultaneousGesture(DragGesture(minimumDistance: 0).onEnded { value in
                clock.paused = false
                if value.translation.height > 120 { close() }
            })
            .allowsHitTesting(pages[page] != 8 && pages[page] != 100)
            VStack {
                header
                Spacer()
            }
        }
        .foregroundStyle(.white)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onAppear {
            clock.running = pages.count > 1 && pages[page] != 8
            clock.finished = { go(1) }
            clock.start()
        }
        .onDisappear { clock.stop() }
        .onChange(of: page) { _, now in
            clock.running = pages.count > 1 && pages[now] != 8
            if pages[now] == 2 { PlayReplay.shared.markWatched(stats.year) }
        }
        .sensoryFeedback(.selection, trigger: page)
    }

    private var header: some View {
        VStack(spacing: 10) {
            if pages.count > 1 {
                ReplayProgressBars(count: pages.count, page: page, clock: clock)
            }
            HStack {
                Label("Replay \(String(stats.year))", systemImage: "sparkles")
                    .font(.footnote.weight(.semibold)).opacity(0.85)
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark").font(.headline)
                        .frame(width: 36, height: 36)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityLabel("Close")
            }
        }
        .padding(.horizontal, 16).padding(.top, 10)
    }

    private func go(_ step: Int) {
        let next = page + step
        guard next >= 0 else { clock.progress = 0; return }
        guard next < pages.count else { close(); return }
        withAnimation(.spring(response: 0.55, dampingFraction: 0.85)) { page = next }
        clock.progress = 0
    }

    private func palette(_ id: Int) -> [Color] {
        let p = ReplayPalette.self
        switch id {
        case 0: return [.black, p.deepTeal, p.wine]
        case 1: return [p.crimson, p.coral, p.amber]
        case 2: return [p.navy, p.teal, p.crimson]
        case 3: return [p.coral, p.crimson, p.wine]
        case 4: return [p.deepTeal, p.teal, p.navy]
        case 5: return [p.navy, p.amber, p.crimson]
        case 6: return stats.style.colors
        case 7: return [.black, p.teal, p.navy]
        default: return [p.wine, p.crimson, p.amber]
        }
    }

    @ViewBuilder private func content(_ id: Int) -> some View {
        switch id {
        case 0: ReplayBoot(year: stats.year)
        case 1: ReplayHours(stats: stats)
        case 2: ReplayTopGame(stats: stats)
        case 3: ReplayTopFive(stats: stats)
        case 4: ReplayYearGrid(stats: stats)
        case 5: ReplayClock(stats: stats)
        case 6: ReplayStyle(style: stats.style)
        case 7: ReplayUnderTheHood(stats: stats)
        case 8: ReplayShare(stats: stats, again: { withAnimation { page = 0 }; clock.progress = 0 })
        default: ReplayWarmUp(stats: stats, close: close)
        }
    }
}

// MARK: - Page clock

@MainActor final class ReplayPageClock: ObservableObject {
    @Published var progress: Double = 0
    var paused = false
    var running = false
    var finished: () -> Void = {}
    private var timer: Timer?
    private let seconds: Double = 7

    func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.running, !self.paused else { return }
                self.progress += 1.0 / 20 / self.seconds
                if self.progress >= 1 { self.progress = 0; self.finished() }
            }
        }
    }
    func stop() { timer?.invalidate(); timer = nil }
}

private struct ReplayProgressBars: View {
    let count: Int
    let page: Int
    @ObservedObject var clock: ReplayPageClock
    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<count, id: \.self) { index in
                Capsule().fill(.white.opacity(0.25))
                    .overlay {
                        Capsule().fill(.white)
                            .scaleEffect(x: index < page ? 1 : index == page ? clock.progress : 0, y: 1, anchor: .leading)
                    }
                    .frame(height: 3)
            }
        }
    }
}

// MARK: - Backdrop

/// Three soft lights drifting over black, recoloured for each page. Radial
/// gradients (no blur) moved by Core Animation: nothing is redrawn per frame.
private struct ReplayBackdrop: View {
    var colors: [Color]
    @State private var drift = false
    private let from: [(CGFloat, CGFloat)] = [(0.8, 0.7), (0.2, 0.2), (0.6, 0.35)]
    private let to: [(CGFloat, CGFloat)] = [(0.15, 0.25), (0.85, 0.55), (0.4, 0.9)]
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            ZStack {
                Color.black
                ForEach(0..<3, id: \.self) { i in
                    let color = colors[i % colors.count]
                    let at = drift ? to[i] : from[i]
                    Circle()
                        .fill(RadialGradient(colors: [color.opacity(0.85), color.opacity(0)], center: .center, startRadius: 0, endRadius: w * 0.75))
                        .frame(width: w * 1.5, height: w * 1.5)
                        .position(x: w * at.0, y: h * at.1)
                        .animation(.easeInOut(duration: 9 + Double(i) * 2).repeatForever(autoreverses: true), value: drift)
                }
                ReplayScanlines().allowsHitTesting(false)
            }
        }
        .ignoresSafeArea()
        .onAppear { drift = true }
    }
}

/// A faint scanline grain, drawn once.
private struct ReplayScanlines: View {
    var body: some View {
        Canvas { context, size in
            var y: CGFloat = 0
            while y < size.height {
                context.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 1)), with: .color(.black.opacity(0.07)))
                y += 4
            }
        }
        .drawingGroup()
    }
}

// MARK: - Pages

/// A number that counts up when it appears.
private struct CountingText: View, Animatable {
    var value: Double
    var decimals = 0
    var animatableData: Double { get { value } set { value = newValue } }
    var body: some View {
        Text(decimals == 0 ? value.formatted(.number.precision(.fractionLength(0))) : value.formatted(.number.precision(.fractionLength(decimals))))
            .monospacedDigit()
    }
}

private struct CountUp: View {
    var to: Double
    var decimals = 0
    var duration = 2.2
    @State private var shown: Double = 0
    var body: some View {
        CountingText(value: shown, decimals: decimals)
            .onAppear { withAnimation(.easeOut(duration: duration).delay(0.3)) { shown = to } }
    }
}

/// Lines that rise in one after another.
private struct Rise: ViewModifier {
    var delay: Double
    @State private var on = false
    func body(content: Content) -> some View {
        content.opacity(on ? 1 : 0).offset(y: on ? 0 : 24)
            .onAppear { withAnimation(.spring(response: 0.7, dampingFraction: 0.8).delay(delay)) { on = true } }
    }
}
private extension View { func rise(_ delay: Double) -> some View { modifier(Rise(delay: delay)) } }

private struct ReplayBoot: View {
    let year: Int
    @State private var typed = ""
    @State private var big = false
    private var command: String { "C:\\> replay.exe /year:\(year)" }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Spacer()
            Text(typed + (big ? "" : "▌"))
                .font(.system(.title3, design: .monospaced).weight(.semibold))
                .foregroundStyle(.green)
            if big {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Your \(String(year)),").font(.system(size: 54, weight: .black))
                    Text("emulated.").font(.system(size: 54, weight: .black)).foregroundStyle(.green)
                }
                .transition(.scale(scale: 1.4).combined(with: .opacity))
                Text("Every game here thought it was running on a PC. It was running on you.")
                    .font(.title3.weight(.medium)).opacity(0.85).rise(0.5)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task {
            for character in command {
                try? await Task.sleep(nanoseconds: 45_000_000)
                typed.append(character)
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
            withAnimation(.spring(response: 0.5, dampingFraction: 0.65)) { big = true }
        }
    }
}

private struct ReplayHours: View {
    let stats: ReplayStats
    /// One trip around the Earth for the space station: about 92 minutes.
    private var orbits: Int { Int(stats.totalSeconds / (92 * 60)) }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Spacer()
            Text("This year you played").font(.title2.weight(.semibold)).rise(0)
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                CountUp(to: stats.hours, decimals: stats.hours < 10 ? 1 : 0)
                    .font(.system(size: 110, weight: .black, design: .rounded))
                    .minimumScaleFactor(0.4).lineLimit(1)
                Text(stats.hours == 1 ? "hour" : "hours").font(.largeTitle.weight(.bold))
            }
            Text("over \(stats.sessions.count) sessions on \(stats.activeDays) days.").font(.title3).rise(1.2)
            if orbits > 0 {
                Label("The space station went around the Earth \(orbits) times while you played.", systemImage: "globe.americas.fill")
                    .font(.headline).padding(14)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .rise(2.2)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A game's cover: its Library art, else Steam's art for a game of the same name on
/// the account (a game since removed from the Library), else a tile with its initials.
private struct ReplayCover: View {
    let id: UUID
    let title: String
    var width: CGFloat
    var body: some View {
        let entry = LibraryModel.shared.entries.first { $0.id == id }
        let hasArt = entry.map { $0.coverFile != nil || $0.steamID != nil || $0.steamAppID != nil } ?? false
        ZStack {
            if let entry, hasArt {
                LibraryArtwork(entry: entry)
            } else if let appID = ReplayArt.steamAppID(for: title) {
                AsyncImage(url: SteamCatalog.cover(appID)) { image in
                    image.resizable().scaledToFill()
                } placeholder: { initials }
            } else {
                initials
            }
        }
        .frame(width: width, height: width * 1.5)
        .clipShape(RoundedRectangle(cornerRadius: width * 0.08, style: .continuous))
    }
    private var initials: some View {
        ZStack {
            LinearGradient(colors: [ReplayPalette.crimson, ReplayPalette.amber], startPoint: .topLeading, endPoint: .bottomTrailing)
            Text(title.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined())
                .font(.system(size: width * 0.3, weight: .black)).foregroundStyle(.white)
        }
    }
}

@MainActor enum ReplayArt {
    private static var memo: [String: Int?] = [:]
    private static func key(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
    /// The Steam game on the account whose name matches `title` (exactly, else one name
    /// inside the other).
    static func steamAppID(for title: String) -> Int? {
        let k = key(title)
        if let known = memo[k] { return known }
        let owned = SteamOwnedLibrary.shared.owned
        let found = owned.first { key($0.name) == k }?.id
            ?? owned.first { game -> Bool in
                let n = key(game.name)
                return n.count > 4 && k.count > 4 && (n.hasPrefix(k) || k.hasPrefix(n))
            }?.id
        memo[k] = found
        return found
    }
}

/// Replay's colours: warm reds and amber over deep navy and teal (no purple).
enum ReplayPalette {
    static let crimson = Color(red: 0.86, green: 0.12, blue: 0.27)
    static let coral = Color(red: 1, green: 0.42, blue: 0.33)
    static let amber = Color(red: 1, green: 0.68, blue: 0.22)
    static let wine = Color(red: 0.34, green: 0.03, blue: 0.11)
    static let navy = Color(red: 0.04, green: 0.1, blue: 0.3)
    static let teal = Color(red: 0.06, green: 0.6, blue: 0.58)
    static let deepTeal = Color(red: 0.02, green: 0.2, blue: 0.2)
}

private struct ReplayTopGame: View {
    let stats: ReplayStats
    @State private var tilt = false
    var body: some View {
        if let top = stats.games.first {
            VStack(spacing: 18) {
                Spacer()
                Text("Your number one").font(.title2.weight(.semibold)).rise(0)
                ReplayCover(id: top.id, title: top.title, width: 200)
                    .shadow(color: .cyan.opacity(0.6), radius: 40)
                    .rotation3DEffect(.degrees(tilt ? 8 : -8), axis: (x: 0.3, y: 1, z: 0))
                    .scaleEffect(tilt ? 1 : 0.6)
                    .onAppear { withAnimation(.spring(response: 0.9, dampingFraction: 0.6)) { tilt = true } }
                    .animation(.easeInOut(duration: 3).repeatForever(autoreverses: true).delay(1), value: tilt)
                Text(top.title).font(.system(size: 36, weight: .black)).multilineTextAlignment(.center)
                    .lineLimit(2).minimumScaleFactor(0.5).rise(0.6)
                HStack(spacing: 10) {
                    chip(hours(top.seconds), "played")
                    chip("\(top.sessions)", top.sessions == 1 ? "session" : "sessions")
                    chip("\(top.days)", top.days == 1 ? "day" : "days")
                }
                .rise(1.1)
                Text("\(Int((top.seconds / max(stats.totalSeconds, 1) * 100).rounded()))% of all your play time.")
                    .font(.headline).opacity(0.85).rise(1.6)
                Spacer()
            }
        }
    }
    private func chip(_ value: String, _ label: String) -> some View {
        VStack(spacing: 2) {
            Text(value).font(.title3.weight(.heavy)).monospacedDigit()
            Text(label).font(.caption).opacity(0.75)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

func replayHours(_ seconds: TimeInterval) -> String {
    if seconds < 3600 { return "\(Int(seconds / 60)) min" }
    let h = seconds / 3600
    return h < 10 ? String(format: "%.1f h", h) : "\(Int(h.rounded())) h"
}
private func hours(_ seconds: TimeInterval) -> String { replayHours(seconds) }

private struct ReplayTopFive: View {
    let stats: ReplayStats
    @State private var grown = false
    var body: some View {
        let top = Array(stats.games.prefix(5))
        let most = max(top.first?.seconds ?? 1, 1)
        VStack(alignment: .leading, spacing: 14) {
            Spacer()
            Text("Your top \(top.count == 1 ? "game" : "\(top.count)")").font(.system(size: 40, weight: .black)).rise(0)
            ForEach(Array(top.enumerated()), id: \.element.id) { index, game in
                HStack(spacing: 12) {
                    Text("\(index + 1)").font(.system(size: 30, weight: .black, design: .rounded)).frame(width: 30)
                    ReplayCover(id: game.id, title: game.title, width: 40)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(game.title).font(.headline).lineLimit(1)
                        GeometryReader { geo in
                            Capsule().fill(.white)
                                .frame(width: grown ? geo.size.width * game.seconds / most : 0)
                                .animation(.spring(response: 1, dampingFraction: 0.75).delay(0.4 + Double(index) * 0.2), value: grown)
                        }
                        .frame(height: 6)
                        Text(hours(game.seconds)).font(.caption.weight(.semibold)).opacity(0.75)
                    }
                }
                .rise(0.2 + Double(index) * 0.2)
            }
            if stats.games.count > 5 {
                Text("…and \(stats.games.count - 5) more.").font(.subheadline).opacity(0.75).rise(1.4)
            }
            Spacer()
        }
        .onAppear { grown = true }
    }
}

private struct ReplayYearGrid: View {
    let stats: ReplayStats
    @State private var reveal: Double = 0
    var body: some View {
        let layout = ReplayMonthLayout(width: UIScreen.main.bounds.width - 56)
        VStack(alignment: .leading, spacing: 16) {
            Spacer(minLength: 0)
            Text("Your year, day by day").font(.system(size: 32, weight: .black)).rise(0)
            ReplayMonthGrid(year: stats.year, days: stats.daySeconds, most: max(stats.daySeconds.values.max() ?? 1, 1),
                            layout: layout, reveal: reveal)
                .frame(width: layout.width, height: layout.height)
                .frame(maxWidth: .infinity)
            HStack(spacing: 10) {
                fact("\(stats.activeDays)", "days played")
                fact("\(stats.longestStreak)", "days in a row, best streak")
            }
            .rise(1.4)
            if let busiest = stats.busiestDay {
                Text("Your biggest day was \(busiest.date.formatted(.dateTime.month(.wide).day())): \(hours(busiest.seconds)).")
                    .font(.headline).rise(1.9)
            }
            Spacer(minLength: 0)
        }
        // Month after month lights up: one animated number drawing one Canvas.
        .onAppear { withAnimation(.easeOut(duration: 1.6).delay(0.3)) { reveal = 12 } }
    }
    private func fact(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.system(size: 30, weight: .black, design: .rounded))
            Text(label).font(.caption.weight(.semibold)).opacity(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// Twelve small month calendars, three across: each day is a square big enough to see.
private struct ReplayMonthLayout {
    let cell: CGFloat
    let gap: CGFloat = 2
    let monthGap: CGFloat = 16
    let label: CGFloat = 18
    init(width: CGFloat) {
        let month = (width - 2 * 16) / 3
        cell = min((month - 6 * 2) / 7, 20)
    }
    var monthWidth: CGFloat { 7 * cell + 6 * gap }
    var monthHeight: CGFloat { label + 6 * cell + 5 * gap }
    var width: CGFloat { 3 * monthWidth + 2 * monthGap }
    var height: CGFloat { 4 * monthHeight + 3 * monthGap }
}

private struct ReplayMonthGrid: View, Animatable {
    let year: Int
    let days: [Int: TimeInterval]
    let most: TimeInterval
    let layout: ReplayMonthLayout
    var reveal: Double
    var animatableData: Double { get { reveal } set { reveal = newValue } }
    private static let names = Calendar.current.shortMonthSymbols
    var body: some View {
        Canvas { context, _ in
            let calendar = Calendar.current
            var dayOfYear = 0
            for month in 0..<12 {
                guard let first = calendar.date(from: DateComponents(year: year, month: month + 1, day: 1)) else { continue }
                let count = calendar.range(of: .day, in: .month, for: first)?.count ?? 30
                let offset = calendar.component(.weekday, from: first) - 1
                let grow = min(max(reveal - Double(month), 0), 1)
                let ox = CGFloat(month % 3) * (layout.monthWidth + layout.monthGap)
                let oy = CGFloat(month / 3) * (layout.monthHeight + layout.monthGap)
                context.draw(Text(Self.names[month].uppercased()).font(.caption2.weight(.heavy)).foregroundStyle(.white.opacity(0.8)),
                             at: CGPoint(x: ox, y: oy), anchor: .topLeading)
                for day in 0..<count {
                    let slot = day + offset
                    let seconds = days[dayOfYear + day + 1] ?? 0
                    let side = layout.cell * grow
                    guard side > 0.5 else { continue }
                    let x = ox + CGFloat(slot % 7) * (layout.cell + layout.gap) + (layout.cell - side) / 2
                    let y = oy + layout.label + CGFloat(slot / 7) * (layout.cell + layout.gap) + (layout.cell - side) / 2
                    let color: Color = seconds > 0
                        ? Color(red: 1, green: 0.78, blue: 0.3).opacity(0.45 + 0.55 * seconds / most)
                        : .white.opacity(0.1)
                    context.fill(Path(roundedRect: CGRect(x: x, y: y, width: side, height: side), cornerRadius: side * 0.28), with: .color(color))
                }
                dayOfYear += count
            }
        }
    }
}

private struct ReplayClock: View {
    let stats: ReplayStats
    @State private var drawn = false
    var body: some View {
        let most = max(stats.hourSeconds.max() ?? 1, 1)
        let prime = stats.primeHour
        VStack(spacing: 18) {
            Spacer()
            Text("When you played").font(.system(size: 34, weight: .black)).rise(0)
            GeometryReader { geo in
                let size = min(geo.size.width, geo.size.height)
                let inner = size * 0.2
                ZStack {
                    ForEach(0..<24, id: \.self) { hour in
                        let length = (size / 2 - inner - 10) * stats.hourSeconds[hour] / most
                        Capsule()
                            .fill(hour == prime ? Color.yellow : .white.opacity(0.8))
                            .frame(width: size * 0.035, height: drawn ? max(4, length) : 0)
                            .offset(y: -(inner + (drawn ? max(4, length) : 0) / 2))
                            .rotationEffect(.degrees(Double(hour) / 24 * 360))
                            .animation(.spring(response: 0.8, dampingFraction: 0.7).delay(Double(hour) * 0.04), value: drawn)
                    }
                    VStack(spacing: 0) {
                        Image(systemName: prime >= 6 && prime < 18 ? "sun.max.fill" : "moon.fill").font(.title)
                        Text(hourText(prime)).font(.headline.weight(.heavy))
                    }
                    ForEach([0, 6, 12, 18], id: \.self) { hour in
                        Text(hourText(hour)).font(.caption2.weight(.bold)).opacity(0.6)
                            .offset(y: -(size / 2 - 4))
                            .rotationEffect(.degrees(Double(hour) / 24 * 360))
                    }
                }
                .frame(width: size, height: size)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxHeight: 320)
            Text("Prime time: \(hourText(prime)) to \(hourText((prime + 1) % 24)).")
                .font(.title3.weight(.bold)).rise(1.4)
            if let longest = stats.longest {
                Text("Longest sitting: \(hours(longest.seconds)) of \(longest.title), \(longest.start.formatted(.dateTime.month(.abbreviated).day())).")
                    .font(.headline).opacity(0.85).multilineTextAlignment(.center).rise(1.9)
            }
            Spacer()
        }
        .onAppear { drawn = true }
    }
    private func hourText(_ hour: Int) -> String {
        let date = Calendar.current.date(from: DateComponents(hour: hour)) ?? Date()
        return date.formatted(.dateTime.hour())
    }
}

private struct ReplayStyle: View {
    let style: ReplayStats.Style
    @State private var flipped = false
    var body: some View {
        VStack(spacing: 22) {
            Spacer()
            Text("Your play style").font(.title2.weight(.semibold)).rise(0)
            ZStack {
                // The back of the card, then the front as it turns over.
                RoundedRectangle(cornerRadius: 30, style: .continuous)
                    .fill(LinearGradient(colors: style.colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay(RoundedRectangle(cornerRadius: 30, style: .continuous).stroke(.white.opacity(0.6), lineWidth: 2))
                VStack(spacing: 16) {
                    Image(systemName: style.symbol).font(.system(size: 64, weight: .bold))
                        .symbolEffect(.bounce, value: flipped)
                    Text(style.name).font(.system(size: 32, weight: .black)).multilineTextAlignment(.center)
                    Text(style.line).font(.headline).multilineTextAlignment(.center).opacity(0.9)
                }
                .padding(26)
                .opacity(flipped ? 1 : 0)
                Image(systemName: "questionmark").font(.system(size: 90, weight: .black)).opacity(flipped ? 0 : 0.8)
            }
            .frame(maxWidth: 340).frame(height: 400)
            .rotation3DEffect(.degrees(flipped ? 0 : 180), axis: (x: 0, y: 1, z: 0))
            .shadow(color: (style.colors.first ?? .white).opacity(0.7), radius: 40)
            Spacer()
        }
        .onAppear { withAnimation(.spring(response: 1.1, dampingFraction: 0.7).delay(0.8)) { flipped = true } }
    }
}

private struct ReplayUnderTheHood: View {
    let stats: ReplayStats
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Spacer()
            Text("Under the hood").font(.system(size: 38, weight: .black)).rise(0)
            Text("What your iPhone did so a PC game could think it was home.").font(.headline).opacity(0.8).rise(0.2)
            if stats.frames > 0 {
                row("square.stack.3d.down.right.fill", "frames drawn") {
                    CountUp(to: Double(stats.frames), duration: 2.6)
                }
                .rise(0.5)
            }
            if stats.peakMB > 0 {
                row("memorychip.fill", "most memory one game used") {
                    Text(String(format: "%.1f GB", Double(stats.peakMB) / 1024))
                }
                .rise(1.0)
            }
            row("cpu.fill", "Windows games, translated from x86") {
                CountUp(to: Double(stats.games.count), duration: 1.2)
            }
            .rise(1.5)
            if stats.comebacks > 0 {
                row("arrow.counterclockwise.circle.fill", stats.comebacks == 1 ? "time iOS closed a game, and you came back" : "times iOS closed a game, and you came back") {
                    Text("\(stats.comebacks)")
                }
                .rise(2.0)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    private func row<Value: View>(_ symbol: String, _ label: String, @ViewBuilder value: () -> Value) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.title2).frame(width: 36)
            VStack(alignment: .leading, spacing: 2) {
                value().font(.system(size: 30, weight: .black, design: .monospaced)).lineLimit(1).minimumScaleFactor(0.5)
                Text(label).font(.subheadline.weight(.semibold)).opacity(0.75)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

/// The poster you can share, and the page that holds it.
private struct ReplayPoster: View {
    let stats: ReplayStats
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("EmuPC Replay", systemImage: "sparkles").font(.headline)
                Spacer()
                Text(String(stats.year)).font(.headline.monospacedDigit())
            }
            Text(replayHours(stats.totalSeconds)).font(.system(size: 60, weight: .black, design: .rounded))
            Text("played on \(stats.activeDays) days").font(.subheadline.weight(.semibold)).opacity(0.8)
            Divider().overlay(.white.opacity(0.4))
            Text("TOP GAMES").font(.caption.weight(.heavy)).opacity(0.7)
            ForEach(Array(stats.games.prefix(5).enumerated()), id: \.element.id) { index, game in
                HStack {
                    Text("\(index + 1)").font(.headline.weight(.black)).frame(width: 22, alignment: .leading)
                    Text(game.title).font(.headline).lineLimit(1)
                    Spacer()
                    Text(replayHours(game.seconds)).font(.subheadline.monospacedDigit()).opacity(0.8)
                }
            }
            Divider().overlay(.white.opacity(0.4))
            HStack(spacing: 10) {
                Image(systemName: stats.style.symbol)
                Text(stats.style.name).font(.headline.weight(.heavy))
                Spacer()
                Text("\(stats.longestStreak)-day streak").font(.subheadline.weight(.semibold)).opacity(0.85)
            }
        }
        .foregroundStyle(.white)
        .padding(24)
        .frame(width: 340)
        .background(
            LinearGradient(colors: stats.style.colors + [.black], startPoint: .topLeading, endPoint: .bottomTrailing),
            in: RoundedRectangle(cornerRadius: 28, style: .continuous))
    }
}

private struct ReplayShare: View {
    let stats: ReplayStats
    var again: () -> Void
    @State private var image: UIImage?
    var body: some View {
        VStack(spacing: 22) {
            Spacer()
            Text("That was your \(String(stats.year)).").font(.system(size: 32, weight: .black)).rise(0)
            ReplayPoster(stats: stats)
                .shadow(color: .black.opacity(0.5), radius: 30)
                .rise(0.3)
            HStack(spacing: 12) {
                Button(action: again) {
                    Label("Watch again", systemImage: "arrow.counterclockwise").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered).tint(.white)
                if let image {
                    ShareLink(item: Image(uiImage: image), preview: SharePreview("My EmuPC Replay \(String(stats.year))", image: Image(uiImage: image))) {
                        Label("Share", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).tint(.white).foregroundStyle(.black)
                }
            }
            .controlSize(.large)
            .frame(maxWidth: 340)
            .rise(0.8)
            Spacer()
        }
        .onAppear {
            let renderer = ImageRenderer(content: ReplayPoster(stats: stats).padding(20).background(Color.black))
            renderer.scale = 3
            image = renderer.uiImage
        }
    }
}

private struct ReplayWarmUp: View {
    let stats: ReplayStats
    var close: () -> Void
    @State private var spin = false
    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "sparkles").font(.system(size: 70, weight: .bold))
                .rotationEffect(.degrees(spin ? 360 : 0))
                .animation(.linear(duration: 8).repeatForever(autoreverses: false), value: spin)
                .onAppear { spin = true }
            Text("Replay is warming up").font(.system(size: 34, weight: .black)).multilineTextAlignment(.center)
            Text("EmuPC keeps track of your play from this version on. Play a few games and come back: your hours, your top games, your year as a grid and your play style show up here.")
                .font(.headline).multilineTextAlignment(.center).opacity(0.85)
            if stats.totalSeconds > 0 {
                Text("So far: \(replayHours(stats.totalSeconds)) of play.").font(.title3.weight(.bold))
            }
            Button("Back to the library", action: close).buttonStyle(.borderedProminent).tint(.white).foregroundStyle(.black)
                .controlSize(.large)
            Spacer()
        }
    }
}

// MARK: - Banner pieces (Library.swift's replayBanner)

/// The banner's field: deep colour, a slow drifting mosaic of the year's covers
/// (one Core Animation move, nothing redrawn per frame) and the Replay wordmark.
struct ReplayBannerField: View {
    let year: Int
    let covers: [LibraryEntry]
    let topInset: CGFloat
    @State private var drift = false
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let tile = max(w / 4.2, 90)
            ZStack {
                LinearGradient(colors: [Color(red: 0.32, green: 0.02, blue: 0.12), Color(red: 0.08, green: 0.02, blue: 0.16), .black],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                if !covers.isEmpty {
                    // Four rows of covers on a slant, drifting slowly sideways.
                    VStack(spacing: 10) {
                        ForEach(0..<4, id: \.self) { row in
                            HStack(spacing: 10) {
                                ForEach(0..<8, id: \.self) { column in
                                    LibraryArtwork(entry: covers[(row * 3 + column) % covers.count], bare: true)
                                        .background(Color.white.opacity(0.06))
                                        .frame(width: tile, height: tile * 1.5)
                                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                }
                            }
                            .offset(x: (row.isMultiple(of: 2) ? -1 : 1) * (drift ? tile * 0.8 : 0) - tile)
                        }
                    }
                    .rotationEffect(.degrees(-12))
                    .frame(width: w, height: h)
                    .opacity(0.38)
                    .animation(.linear(duration: 40).repeatForever(autoreverses: true), value: drift)
                }
                // Light from the top left, dark toward the text.
                RadialGradient(colors: [Color(red: 1, green: 0.25, blue: 0.4).opacity(0.55), .clear],
                               center: .topLeading, startRadius: 0, endRadius: w * 0.9)
                LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .top, endPoint: .bottom)
                VStack(spacing: -6) {
                    Text("Replay")
                        .font(.system(size: min(w * 0.2, 120), weight: .black, design: .rounded))
                        .foregroundStyle(LinearGradient(colors: [.white, Color(red: 1, green: 0.62, blue: 0.72)],
                                                        startPoint: .top, endPoint: .bottom))
                    Text(String(year))
                        .font(.system(size: min(w * 0.09, 54), weight: .heavy, design: .rounded))
                        .tracking(6)
                        .foregroundStyle(.white.opacity(0.75))
                }
                .shadow(color: .black.opacity(0.35), radius: 20)
                .padding(.top, topInset)
                .offset(y: -h * 0.08)
            }
            .frame(width: w, height: h)
            .clipped()
        }
        .onAppear { drift = true }
    }
}

/// The #1 game's cover, or until the Replay is watched, a secret card.
struct ReplayTopCard: View {
    let entry: LibraryEntry?
    let width: CGFloat
    let height: CGFloat
    var body: some View {
        ZStack {
            if let entry {
                LibraryArtwork(entry: entry)
                    .overlay(alignment: .topLeading) {
                        Text("#1").font(.headline.weight(.black)).foregroundStyle(.white)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.black.opacity(0.55), in: Capsule()).padding(8)
                    }
            } else {
                LinearGradient(colors: [ReplayPalette.crimson, ReplayPalette.wine],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                VStack(spacing: 6) {
                    Text("#1").font(.system(size: width * 0.32, weight: .black, design: .rounded))
                    Image(systemName: "questionmark").font(.system(size: width * 0.22, weight: .heavy))
                        .symbolEffect(.pulse, options: .repeating)
                }
                .foregroundStyle(.white)
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.4), radius: 14, y: 8)
    }
}
