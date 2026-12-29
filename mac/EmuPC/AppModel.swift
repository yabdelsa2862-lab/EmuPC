// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import Observation

/// One game's own choices, saved between runs.
struct GameChoices: Codable, Equatable {
    var favorite = false
    var launch: LaunchChoice?
    var arguments = ""
    var hud = false
    /// Play in EmuPC, which Steam on this Mac does not know about.
    var lastPlayed: Date?
    var minutes: Int?
    /// Steam Cloud saves are on unless turned off for the game.
    var cloudOff: Bool?

    struct LaunchChoice: Codable, Equatable { var executable: String; var arguments: String }
}

@MainActor @Observable
final class AppModel {
    enum Setup: Equatable { case needed, working(String, Double), signIn, locked, ready }
    struct Session { var game: Game; var process: Process; var started: Date }

    private(set) var games: [Game] = []
    /// Games that were played, the latest first; any games when none were.
    var recent: [Game] {
        let played = games.filter { $0.lastPlayed != nil }.sorted { $0.lastPlayed! > $1.lastPlayed! }
        return played.isEmpty ? games : played
    }
    private(set) var libraryError: String?
    private(set) var macStates: [Int: InstallState] = [:]
    private(set) var windowsStates: [Int: InstallState] = [:]
    private(set) var antiCheat: [Int: [String]] = [:]
    private(set) var setup: Setup = .needed
    var showsSignIn = false
    private(set) var session: Session?
    /// A game that was asked to start or to be removed.
    private(set) var busy: (game: Game, text: String)?
    /// Downloads in order; the first one runs.
    private(set) var queue: [Game] = []
    private(set) var progress = SteamDownloadProgress()
    private(set) var paused: Set<Int> = []
    var error: String?
    /// A question about saves that Play waits for.
    var saveQuestion: SaveQuestion?
    private(set) var cloudNotes: [Int: String] = [:]

    struct SaveQuestion {
        enum Kind { case differ([SteamCloudEntry]), unreachable(String) }
        enum Answer { case cloud, mac, play, cancel }
        var game: Game
        var kind: Kind
        var answer: CheckedContinuation<Answer, Never>
    }
    var choices: [Int: GameChoices] = [:] { didSet { save() } }

    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var download: Task<Void, Never>?
    @ObservationIgnored private let steam: SteamSession
    @ObservationIgnored private let fetcher: SteamLibraryFetcher
    @ObservationIgnored private let downloader: DepotDownloader
    @ObservationIgnored private let cloud: CloudSaves
    @ObservationIgnored private var saving: Task<Void, Never>?
    private static let choicesKey = "gameChoices"

    init() {
        steam = SteamSession()
        fetcher = SteamLibraryFetcher(session: steam)
        downloader = DepotDownloader(session: steam)
        cloud = CloudSaves(steam: steam, fetcher: fetcher)
        if let data = UserDefaults.standard.data(forKey: Self.choicesKey),
           let saved = try? JSONDecoder().decode([Int: GameChoices].self, from: data) { choices = saved }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(choices) { UserDefaults.standard.set(data, forKey: Self.choicesKey) }
    }

    func start() {
        guard tasks.isEmpty else { return }
        reload()
        Engine.discardTransfer()
        // The Keychain may stop to ask the person; the window does not wait for that.
        setup = Engine.isReady ? .ready : .needed
        tasks = [
            Task { await checkSignIn() },
            Task { while !Task.isCancelled { await refreshStates(); try? await Task.sleep(for: .seconds(2)) } },
            Task { await loadAntiCheat() },
            Task {
                guard ProcessInfo.processInfo.arguments.contains("-cloud-check") else { return }
                try? await Task.sleep(for: .seconds(4))
                await checkCloudOnly()
            },
        ]
    }

    // MARK: Library

    private func withOwnPlay(_ game: Game) -> Game {
        var game = game
        game.minutesPlayed += choices[game.id]?.minutes ?? 0
        game.lastPlayed = [game.lastPlayed, choices[game.id]?.lastPlayed].compactMap { $0 }.max()
        return game
    }

    func reload() {
        Task {
            do {
                games = try await Task.detached { try SteamLibrary.load() }.value.map(withOwnPlay)
                libraryError = nil
            } catch { libraryError = error.localizedDescription }
        }
    }

    private func refreshStates() async {
        let (mac, windows) = await Task.detached { (InstallState.read(Paths.macSteam), InstallState.read(Paths.windowsSteam)) }.value
        if mac != macStates { macStates = mac }
        if windows != windowsStates { windowsStates = windows }
    }

    func state(_ game: Game) -> InstallState { (game.kind == .mac ? macStates : windowsStates)[game.id] ?? InstallState() }

    /// The community list of games with anti-cheat (areweanticheatyet.com), as in EmuPC
    /// for iPhone. The whole list is fetched, so nothing says which games are owned.
    private func loadAntiCheat() async {
        let cache = Paths.home.appending(path: "anticheat.json")
        let age = (try? cache.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { -$0.timeIntervalSinceNow } ?? .infinity
        if age > 7 * 86_400,
           let url = URL(string: "https://raw.githubusercontent.com/AreWeAntiCheatYet/AreWeAntiCheatYet/HEAD/games.json"),
           let (data, response) = try? await URLSession.shared.data(from: url), (response as? HTTPURLResponse)?.statusCode == 200 {
            try? FileManager.default.createDirectory(at: Paths.home, withIntermediateDirectories: true)
            try? data.write(to: cache, options: .atomic)
        }
        guard let data = try? Data(contentsOf: cache) else { return }
        antiCheat = Self.antiCheat(data)
    }

    nonisolated static func antiCheat(_ data: Data) -> [Int: [String]] {
        var result: [Int: [String]] = [:]
        for game in (try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? [] {
            guard let text = (game["storeIds"] as? [String: Any])?["steam"] as? String, let id = Int(text),
                  // Valve's own VAC only guards its servers; it does not stop a game from starting.
                  let names = (game["anticheats"] as? [String])?.filter({ $0 != "VAC" }), !names.isEmpty else { continue }
            result[id] = names
        }
        return result
    }

    // MARK: Setup and sign-in

    /// `-preview` shows the interface without reading the Keychain; nothing can be started.
    static let preview = ProcessInfo.processInfo.arguments.contains("-preview")
    private static let previewSignIn = ProcessInfo.processInfo.arguments.contains("-signin")
    private var signedIn: Bool { Self.preview ? !Self.previewSignIn : SteamSignIn.isSignedIn }

    /// Reads the saved sign-in without holding up the window. After an update macOS asks
    /// the person first; when they say no the sign-in is still there, only locked.
    func checkSignIn() async {
        guard Engine.isReady, !Self.preview else { return updateSetup() }
        let locked = await Task.detached {
            if case .unavailable = StoreKeychain.read(service: "madeira.steam.tokens", account: "steam_tokens") { return true }
            return false
        }.value
        if locked { setup = .locked } else { updateSetup() }
    }

    func updateSetup() {
        if case .working = setup { return }
        setup = !Engine.isReady ? .needed : signedIn ? .ready : .signIn
    }

    func signOut() {
        SteamSignInModel.shared.signOut()
        Task { await steam.disconnectGracefully() }
        updateSetup()
    }

    func setUpEngine() {
        guard work == nil else { return }
        setup = .working("Getting ready", 0)
        work = Task {
            defer { work = nil }
            do {
                try await Engine.setUp { text, value in Task { @MainActor in
                    if case .working = self.setup { self.setup = .working(text, value) }
                } }
                setup = signedIn ? .ready : .signIn
                showsSignIn = setup == .signIn
            } catch {
                setup = .needed
                if !(error is CancellationError) { self.error = error.localizedDescription }
            }
        }
    }

    func cancelWork() { work?.cancel() }

    // MARK: Games

    func install(_ game: Game) {
        if game.kind == .mac { return openMacSteam("install", game) }
        guard setup == .ready, !queue.contains(game), !Self.preview else { return }
        paused.remove(game.id)
        queue.append(game)
        runQueue()
    }

    /// Stops a download; what is already here is kept for next time.
    func pause(_ game: Game) {
        paused.insert(game.id)
        if queue.first == game { download?.cancel() } else { queue.removeAll { $0 == game } }
    }

    private func runQueue() {
        // One connection per account: a running game has it.
        guard download == nil, session == nil, busy == nil, let game = queue.first else { return }
        progress = SteamDownloadProgress()
        paused.remove(game.id)
        download = Task {
            do {
                try await install(files: game)
            } catch {
                paused.insert(game.id)
                if !Task.isCancelled, !(error is CancellationError) {
                    self.error = SteamSignIn.message(error)
                    updateSetup()
                }
            }
            await refreshStates()
            download = nil
            // A download that stopped for a game stays first and goes on after it.
            if !(session != nil || busy != nil) || !paused.contains(game.id) { queue.removeAll { $0 == game } }
            runQueue()
        }
    }

    private func install(files game: Game) async throws {
        steam.resume()
        guard let info = try await fetcher.fetchInstallInfo(appID: UInt32(game.id)) else { throw SteamError.appInfoNotFound(UInt32(game.id)) }
        let steamApps = SteamInstallPaths.steamApps(drive: Paths.driveC)
        try FileManager.default.createDirectory(at: steamApps, withIntermediateDirectories: true)
        Log.write("[install] app=\(game.id)")
        _ = try await downloader.install(info, steamApps: steamApps, ownedDepots: { [fetcher] in try? await fetcher.ownedDepotIDs() }) { [weak self] in
            self?.progress = $0
        }
        Log.write("[install] done app=\(game.id)")
    }

    /// Moves a Windows game's files to the Trash.
    func remove(_ game: Game) {
        guard game.kind == .windows, work == nil, session == nil, !Self.preview, !queue.contains(game) else { return }
        busy = (game, "Removing")
        work = Task {
            defer { work = nil; busy = nil; runQueue() }
            do {
                let folder = try Engine.gameFolder(game)
                if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.trashItem(at: folder, resultingItemURL: nil) }
                try FileManager.default.trashItem(at: Paths.windowsSteam.appending(path: "steamapps/appmanifest_\(game.id).acf"), resultingItemURL: nil)
                Log.write("[remove] app=\(game.id)")
            } catch { self.error = error.localizedDescription }
            await refreshStates()
        }
    }

    func play(_ game: Game) {
        if game.kind == .mac { return openMacSteam("rungameid", game) }
        guard setup == .ready, work == nil, session == nil, busy == nil, !Self.preview else { return }
        busy = (game, "Starting")
        work = Task {
            defer { work = nil; busy = nil; runQueue() }
            do {
                guard let option = launch(for: game) else { throw EmuError("Steam does not say which program starts \(game.title).") }
                // The account can only be signed in once: EmuPC's connection makes room.
                download?.cancel()
                await download?.value
                try Engine.separateFolders()
                guard await savesReady(game) else { return steam.resume() }
                busy = (game, "Starting")
                await steam.suspend()
                guard let account = SteamSignIn.credentialsForDock() else { updateSetup(); throw EmuError("Sign in to Steam first.") }
                let own = choices[game.id] ?? GameChoices()
                let process = try Engine.play(game, option: option, custom: state(game).custom, arguments: own.arguments, hud: own.hud,
                                              account: account.accountName, token: account.refreshToken)
                session = Session(game: game, process: process, started: .now)
                Log.write("[play] app=\(game.id) option=\(option.key)")
                Task {
                    while process.isRunning { try? await Task.sleep(for: .milliseconds(500)) }
                    await ended(game, status: Int(process.terminationStatus))
                }
            } catch {
                steam.resume()
                self.error = error.localizedDescription
            }
        }
    }

    func launch(for game: Game) -> LaunchOption? {
        let chosen = choices[game.id]?.launch
        return game.launches.first { $0.executable == chosen?.executable && $0.arguments == chosen?.arguments } ?? game.launches.first
    }

    private func ended(_ game: Game, status: Int) async {
        guard let session, session.game.id == game.id else { return }
        let seconds = Int(-session.started.timeIntervalSinceNow)
        let report = Engine.readReport()
        Log.write("[play] ended app=\(game.id) result=\(status) seconds=\(seconds)")
        Engine.discardTransfer()
        await Engine.stopEverything()
        self.session = nil
        choices[game.id, default: GameChoices()].lastPlayed = .now
        choices[game.id, default: GameChoices()].minutes = (choices[game.id]?.minutes ?? 0) + seconds / 60
        reload()
        if !stopping { error = Engine.failure(result: status, report: report) }
        stopping = false
        steam.resume()
        if usesCloud(game) {
            busy = (game, "Saving to Steam Cloud")
            let task = Task { await saveToCloud(game) }
            saving = task
            await task.value
            saving = nil
            busy = nil
        }
        runQueue()
    }

    // MARK: Steam Cloud

    func usesCloud(_ game: Game) -> Bool { game.kind == .windows && choices[game.id]?.cloudOff != true }

    /// Brings the saves up to date before a game. False when the person cancels.
    private func savesReady(_ game: Game) async -> Bool {
        guard usesCloud(game) else { return true }
        busy = (game, "Checking saves")
        do {
            let result = try await cloud.sync(game)
            guard !result.conflicts.isEmpty else { note(game, result); return true }
            note(game, result)
            let answer = await ask(game, .differ(result.conflicts))
            guard answer == .cloud || answer == .mac else { return false }
            busy = (game, "Syncing saves")
            note(game, try await cloud.resolve(game, result.conflicts, useCloud: answer == .cloud))
            return true
        } catch {
            Log.write("[cloud] app=\(game.id) failed before play reason=\(SteamSignIn.reason(error))")
            cloudNotes[game.id] = "Not synced"
            return await ask(game, .unreachable(SteamSignIn.message(error))) == .play
        }
    }

    private func saveToCloud(_ game: Game) async {
        do {
            let result = try await cloud.sync(game)
            note(game, result)
        } catch {
            Log.write("[cloud] app=\(game.id) failed after play reason=\(SteamSignIn.reason(error))")
            cloudNotes[game.id] = "Not synced"
            if self.error == nil {
                self.error = "Your \(game.title) saves are on this Mac but did not reach Steam Cloud. EmuPC tries again the next time you play. \(SteamSignIn.message(error))"
            }
        }
    }

    private func note(_ game: Game, _ result: CloudSaves.Result) {
        cloudNotes[game.id] = !result.conflicts.isEmpty ? "Needs your choice" : result.files == 0 ? "No saves yet" : "In sync"
    }

    private func ask(_ game: Game, _ kind: SaveQuestion.Kind) async -> SaveQuestion.Answer {
        await withCheckedContinuation { saveQuestion = SaveQuestion(game: game, kind: kind, answer: $0) }
    }

    func answer(_ answer: SaveQuestion.Answer) {
        let question = saveQuestion
        saveQuestion = nil
        question?.answer.resume(returning: answer)
    }

    /// `-cloud-check`: writes how the installed games' saves compare to the log. Copies nothing.
    private func checkCloudOnly() async {
        for game in games where game.kind == .windows && state(game).installed {
            do {
                let (audit, plan) = try await cloud.look(game)
                Log.write("[cloud-check] app=\(game.id) \(audit.summary) | would download=\(plan.download.count) upload=\(plan.upload.count) ask=\(plan.conflicts.count)")
            } catch { Log.write("[cloud-check] app=\(game.id) failed reason=\(SteamSignIn.reason(error))") }
        }
        Log.write("[cloud-check] done")
    }

    @ObservationIgnored private var stopping = false

    func stop() {
        guard session != nil else { return }
        stopping = true
        Task { await Engine.stopEverything() }
    }

    private func openMacSteam(_ action: String, _ game: Game) {
        guard let url = URL(string: "steam://\(action)/\(game.id)") else { return }
        let options = NSWorkspace.OpenConfiguration()
        // Playing keeps Steam behind; installing needs its folder question in front.
        options.activates = action == "install"
        NSWorkspace.shared.open(url, configuration: options) { _, error in
            guard error != nil else { return }
            Task { @MainActor in self.error = "Steam could not be opened. Install Steam for Mac to use Mac games." }
        }
    }

    func shutDown() async {
        download?.cancel()
        // Saves on their way to Steam Cloud get a moment to arrive.
        if saving != nil {
            let end = Date.now.addingTimeInterval(20)
            while saving != nil, .now < end { try? await Task.sleep(for: .milliseconds(200)) }
        }
        await steam.suspend()
        if session != nil { stopping = true }
        Engine.discardTransfer()
        await Engine.stopEverything()
    }
}
