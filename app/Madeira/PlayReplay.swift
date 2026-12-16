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
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        var found: [PlaySession] = []
        for file in files {
            done.insert(file.lastPathComponent)
            let name = file.deletingPathExtension().lastPathComponent
            guard name.count > 20, let named = stamp.date(from: String(name.suffix(19))),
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
            case .nightOwl: return [.indigo, .purple, .black]
            case .earlyBird: return [.orange, .pink, .yellow]
            case .marathoner: return [.red, .orange, .purple]
            case .sampler: return [.teal, .blue, .mint]
            case .loyalist: return [.pink, .red, .purple]
            case .weekendWarrior: return [.green, .teal, .blue]
            case .tinkerer: return [.cyan, .green, .black]
            case .regular: return [.blue, .indigo, .teal]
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
    private var opening = false
    /// Reads any game logs not imported yet (PlayJournal.importLogs) off the main
    /// thread, then shows the story.
    func open() {
        guard !opening else { return }
        opening = true
        var titles: [String: UUID] = [:]
        for entry in LibraryModel.shared.entries { titles[entry.title] = entry.id }
        DispatchQueue.global(qos: .userInitiated).async {
            PlayJournal.shared.importLogs(titles: titles)
            DispatchQueue.main.async {
                self.opening = false
                LogStore.shared.log("[replay] opened sessions=\(PlayJournal.shared.sessions.count)")
                self.shown = true
            }
        }
    }
}

struct PlayReplayPresenter: ViewModifier {
    @ObservedObject private var replay = PlayReplay.shared
    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: $replay.shown) {
            ReplayView(stats: .current()) { replay.shown = false }
        }
    }
}

// MARK: - The story

struct ReplayView: View {
    let stats: ReplayStats
    var close: () -> Void

    @State private var page = 0
    @State private var progress: Double = 0
    @State private var paused = false
    @State private var shareImage: UIImage?
    private let pageSeconds: Double = 7
    private let tick = Timer.publish(every: 1.0 / 30, on: .main, in: .common).autoconnect()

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
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.25).onChanged { _ in paused = true })
            .simultaneousGesture(DragGesture(minimumDistance: 0).onEnded { value in
                paused = false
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
        .onReceive(tick) { _ in
            guard !paused, pages.count > 1, pages[page] != 8 else { return }
            progress += 1.0 / 30 / pageSeconds
            if progress >= 1 { go(1) }
        }
        .sensoryFeedback(.selection, trigger: page)
    }

    private var header: some View {
        VStack(spacing: 10) {
            if pages.count > 1 {
                HStack(spacing: 4) {
                    ForEach(pages.indices, id: \.self) { index in
                        GeometryReader { geo in
                            Capsule().fill(.white.opacity(0.25))
                                .overlay(alignment: .leading) {
                                    Capsule().fill(.white)
                                        .frame(width: geo.size.width * (index < page ? 1 : index == page ? progress : 0))
                                }
                        }
                        .frame(height: 3)
                    }
                }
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
        guard next >= 0 else { progress = 0; return }
        guard next < pages.count else { close(); return }
        withAnimation(.spring(response: 0.55, dampingFraction: 0.85)) { page = next }
        progress = 0
    }

    private func palette(_ id: Int) -> [Color] {
        switch id {
        case 0: return [.black, Color(red: 0.05, green: 0.2, blue: 0.1), .green]
        case 1: return [.purple, .pink, .orange]
        case 2: return [.blue, .indigo, .cyan]
        case 3: return [.orange, .red, .pink]
        case 4: return [Color(red: 0.02, green: 0.15, blue: 0.1), .green, .teal]
        case 5: return [.indigo, .blue, .purple]
        case 6: return stats.style.colors
        case 7: return [.black, .cyan, .blue]
        default: return [.purple, .indigo, .pink]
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
        case 8: ReplayShare(stats: stats, again: { withAnimation { page = 0 }; progress = 0 })
        default: ReplayWarmUp(stats: stats, close: close)
        }
    }
}

// MARK: - Backdrop

/// Three soft lights drifting over black, recoloured for each page.
private struct ReplayBackdrop: View {
    var colors: [Color]
    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            GeometryReader { geo in
                let w = geo.size.width, h = geo.size.height
                ZStack {
                    Color.black
                    ForEach(0..<3, id: \.self) { i in
                        let phase = t * (0.18 + Double(i) * 0.07) + Double(i) * 2.1
                        Circle()
                            .fill(colors[i % colors.count])
                            .frame(width: w * 1.1, height: w * 1.1)
                            .position(x: w * (0.5 + 0.38 * cos(phase)), y: h * (0.5 + 0.32 * sin(phase * 1.3)))
                            .blur(radius: 90)
                            .opacity(0.75)
                    }
                    // A faint scanline grain: it is an emulator, after all.
                    Canvas { context, size in
                        var y: CGFloat = 0
                        while y < size.height {
                            context.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 1)), with: .color(.black.opacity(0.18)))
                            y += 4
                        }
                    }
                    .blendMode(.multiply)
                }
            }
        }
        .ignoresSafeArea()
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
        content.opacity(on ? 1 : 0).offset(y: on ? 0 : 24).blur(radius: on ? 0 : 6)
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

/// A game's cover, else a bold tile with its initials.
private struct ReplayCover: View {
    let id: UUID
    let title: String
    var width: CGFloat
    @State private var image: UIImage?
    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                LinearGradient(colors: [.purple, .blue], startPoint: .topLeading, endPoint: .bottomTrailing)
                Text(title.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined())
                    .font(.system(size: width * 0.3, weight: .black))
            }
        }
        .frame(width: width, height: width * 1.5)
        .clipShape(RoundedRectangle(cornerRadius: width * 0.08, style: .continuous))
        .task { load() }
    }
    private func load() {
        guard let entry = LibraryModel.shared.entries.first(where: { $0.id == id }),
              let source = LibraryCoverCache.Source.entry(entry) else { return }
        let pixels = Int(width * UIScreen.main.scale)
        if let hit = LibraryCoverCache.shared.image(for: source, pixelWidth: pixels) { image = hit.image; if hit.exact { return } }
        // The cache loads it in the background; look again shortly.
        Task {
            for _ in 0..<10 {
                try? await Task.sleep(nanoseconds: 300_000_000)
                if let hit = LibraryCoverCache.shared.image(for: source, pixelWidth: pixels) { image = hit.image; if hit.exact { return } }
            }
        }
    }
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
    @State private var lit = 0
    var body: some View {
        let most = max(stats.daySeconds.values.max() ?? 1, 1)
        let calendar = Calendar.current
        let first = calendar.date(from: DateComponents(year: stats.year, month: 1, day: 1)) ?? Date()
        let offset = calendar.component(.weekday, from: first) - 1
        let daysInYear = calendar.range(of: .day, in: .year, for: first)?.count ?? 365
        let weeks = (daysInYear + offset + 6) / 7
        VStack(alignment: .leading, spacing: 16) {
            Spacer()
            Text("Your year, day by day").font(.system(size: 34, weight: .black)).rise(0)
            GeometryReader { geo in
                let cell = min((geo.size.width - CGFloat(weeks - 1) * 2) / CGFloat(weeks), 14)
                HStack(alignment: .top, spacing: 2) {
                    ForEach(0..<weeks, id: \.self) { week in
                        VStack(spacing: 2) {
                            ForEach(0..<7, id: \.self) { weekday in
                                let day = week * 7 + weekday - offset + 1
                                let seconds = stats.daySeconds[day] ?? 0
                                RoundedRectangle(cornerRadius: cell * 0.25, style: .continuous)
                                    .fill(day < 1 || day > daysInYear ? .clear
                                          : seconds > 0 ? Color.green.opacity(0.35 + 0.65 * seconds / most) : .white.opacity(0.08))
                                    .frame(width: cell, height: cell)
                                    .scaleEffect(week <= lit ? 1 : 0.1)
                                    .opacity(week <= lit ? 1 : 0)
                            }
                        }
                    }
                }
            }
            .frame(height: 7 * 16)
            HStack(spacing: 10) {
                fact("\(stats.activeDays)", "days played")
                fact("\(stats.longestStreak)", "days in a row, best streak")
            }
            .rise(1.6)
            if let busiest = stats.busiestDay {
                Text("Your biggest day was \(busiest.date.formatted(.dateTime.month(.wide).day())): \(hours(busiest.seconds)) in one day.")
                    .font(.headline).rise(2.2)
            }
            Spacer()
        }
        .task {
            // A wave across the year, left to right.
            for week in 0...weeks {
                try? await Task.sleep(nanoseconds: 22_000_000)
                withAnimation(.spring(response: 0.35, dampingFraction: 0.6)) { lit = week }
            }
        }
    }
    private func fact(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.system(size: 34, weight: .black, design: .rounded))
            Text(label).font(.caption.weight(.semibold)).opacity(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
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
