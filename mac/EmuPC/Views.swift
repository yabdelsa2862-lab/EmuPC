// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

enum Shelf: String, CaseIterable, Identifiable {
    case all = "All Games", installed = "Installed", favorites = "Favorites", mac = "Made for Mac", windows = "Windows Games"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .all: "square.grid.2x2"
        case .installed: "internaldrive"
        case .favorites: "heart"
        case .mac: "macwindow"
        case .windows: "pc"
        }
    }
}

enum Order: String, CaseIterable { case recent = "Recently Played", title = "Title", time = "Most Played" }

struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var shelf: Shelf? = .all
    @State private var path: [Game] = []
    @State private var search = ""
    @AppStorage("order") private var order = Order.recent

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            List(selection: $shelf) {
                Section("Library") { ForEach([Shelf.all, .installed, .favorites]) { row($0) } }
                Section("Runs As") { ForEach([Shelf.mac, .windows]) { row($0) } }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 280)
        } detail: {
            NavigationStack(path: $path) {
                LibraryView(shelf: shelf ?? .all, games: visible, searching: !search.isEmpty)
                    .navigationTitle(shelf?.rawValue ?? "EmuPC")
                    .navigationDestination(for: Game.self) { GameView(game: $0) }
                    .toolbar {
                        ToolbarItem {
                            Menu("Sort", systemImage: "arrow.up.arrow.down") {
                                Picker("Sort by", selection: $order) { ForEach(Order.allCases, id: \.self) { Text($0.rawValue) } }.pickerStyle(.inline)
                            }
                        }
                        ToolbarItem { Button("Reload", systemImage: "arrow.clockwise") { model.reload() }.help("Read your games from Steam again") }
                    }
            }
        }
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .searchable(text: $search, placement: .toolbar, prompt: "Search games")
        // Over the whole window: a page opened in the stack would cover it.
        .overlay(alignment: .bottom) { ActivityBar().padding(.bottom, 16) }
        .sheet(isPresented: $model.showsSignIn) { SignInSheet() }
        .onChange(of: shelf) { path = [] }
        .onChange(of: search) { if !search.isEmpty { path = [] } }
        .alert("EmuPC", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") {}
        } message: { Text(model.error ?? "") }
    }

    private func row(_ shelf: Shelf) -> some View {
        Label(shelf.rawValue, systemImage: shelf.symbol).badge(games(in: shelf).count).tag(shelf)
    }

    private func games(in shelf: Shelf) -> [Game] {
        model.games.filter { game in
            switch shelf {
            case .all: true
            case .installed: model.state(game).installed
            case .favorites: model.choices[game.id]?.favorite == true
            case .mac: game.kind == .mac
            case .windows: game.kind == .windows
            }
        }
    }

    private var visible: [Game] {
        let games = games(in: shelf ?? .all).filter { search.isEmpty || $0.title.localizedStandardContains(search) }
        switch order {
        case .title: return games
        case .recent: return games.sorted { ($0.lastPlayed ?? .distantPast) > ($1.lastPlayed ?? .distantPast) }
        case .time: return games.sorted { $0.minutesPlayed > $1.minutesPlayed }
        }
    }
}

struct LibraryView: View {
    @Environment(AppModel.self) private var model
    let shelf: Shelf
    let games: [Game]
    let searching: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if showsBanner, let game = featured { FeaturedGame(game: game) }
                if shelf == .windows, model.setup != .ready { SetupCard().padding(.horizontal, 24) }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 148, maximum: 200), spacing: 20)], spacing: 24) {
                    ForEach(games) { game in
                        NavigationLink(value: game) { GameCard(game: game) }.buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 24)
            }
            .padding(.top, showsBanner ? 0 : 16)
            .padding(.bottom, 72)
        }
        .ignoresSafeArea(edges: showsBanner ? .top : [])
        .scrollEdgeEffectStyle(.soft, for: .top)
        .overlay { if games.isEmpty { empty } }
    }

    private var showsBanner: Bool { shelf == .all && !searching && featured != nil }
    private var featured: Game? {
        model.games.filter { $0.hero != nil && $0.lastPlayed != nil }.max { $0.lastPlayed! < $1.lastPlayed! }
    }

    @ViewBuilder private var empty: some View {
        if let problem = model.libraryError {
            ContentUnavailableView("No games found", systemImage: "gamecontroller", description: Text(problem))
        } else if searching {
            ContentUnavailableView.search
        } else if shelf == .installed {
            ContentUnavailableView("Nothing installed", systemImage: "internaldrive", description: Text("Open a game and press Install."))
        } else if shelf == .favorites {
            ContentUnavailableView("No favorites", systemImage: "heart", description: Text("Open a game and press the heart to keep it here."))
        }
    }
}

struct HeroImage: View {
    let game: Game
    let height: CGFloat

    var body: some View {
        Art(sources: [game.hero, game.header].compactMap { $0 } + game.webHeaders, pixels: 2400) { Rectangle().fill(.quaternary) }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: height, maxHeight: height)
            .clipped()
            .backgroundExtensionEffect()
            .accessibilityHidden(true)
    }
}

struct FeaturedGame: View {
    let game: Game

    var body: some View {
        HeroImage(game: game, height: 340)
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 14) {
                    GameLogo(game: game, height: 90)
                    HStack(spacing: 10) {
                        PlayButton(game: game)
                        NavigationLink(value: game) { Text("Details").padding(.horizontal, 6) }.buttonStyle(.glass).controlSize(.extraLarge)
                    }
                }
                .padding(24)
            }
    }
}

struct GameLogo: View {
    let game: Game
    let height: CGFloat

    var body: some View {
        if let logo = game.logo {
            Art(sources: [logo], pixels: 900, mode: .fit) { Text(game.title).font(.largeTitle.bold()) }
                .frame(maxWidth: 340, maxHeight: height, alignment: .bottomLeading)
                .shadow(color: .black.opacity(0.4), radius: 10)
                .accessibilityElement().accessibilityLabel(game.title)
        } else {
            Text(game.title).font(.largeTitle.bold()).foregroundStyle(.white).shadow(color: .black.opacity(0.7), radius: 8)
        }
    }
}

struct GameCard: View {
    @Environment(AppModel.self) private var model
    let game: Game
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Color.clear.aspectRatio(2 / 3, contentMode: .fit)
                .overlay { cover }
                .clipShape(.rect(cornerRadius: 14))
                .overlay(alignment: .topTrailing) {
                    if model.state(game).installed {
                        Image(systemName: "checkmark").font(.caption.bold()).padding(7).glassEffect(.regular, in: .circle).padding(8)
                            .accessibilityLabel("Installed")
                    }
                }
                .shadow(color: .black.opacity(hovering ? 0.35 : 0.15), radius: hovering ? 14 : 5, y: hovering ? 8 : 2)
                .scaleEffect(hovering ? 1.03 : 1)
            Text(game.title).font(.callout.weight(.medium)).lineLimit(1)
            Text(game.kind == .mac ? "Mac" : model.antiCheat[game.id] == nil ? "Windows" : "Windows, anti-cheat")
                .font(.caption).foregroundStyle(.secondary).padding(.top, -5)
        }
        .contentShape(.rect)
        .onHover { hovering = $0 }
        .animation(.snappy(duration: 0.2), value: hovering)
    }

    private var cover: some View {
        Art(sources: [game.cover].compactMap { $0 } + game.webCovers, pixels: 600) {
            // No tall cover anywhere: the wide picture over a blurred copy of itself.
            let wide = [game.header].compactMap { $0 } + game.webHeaders
            ZStack {
                Art(sources: wide, pixels: 200) { Rectangle().fill(.quaternary) }.blur(radius: 24).overlay(.black.opacity(0.25))
                Art(sources: wide, pixels: 600, mode: .fit) { Text(game.title).font(.headline).multilineTextAlignment(.center).padding() }
            }
        }
    }
}

/// Install, Play or Stop: whatever the game needs next.
struct PlayButton: View {
    @Environment(AppModel.self) private var model
    let game: Game

    var body: some View {
        let state = model.state(game)
        Group {
            if model.session?.game.id == game.id {
                Button { model.stop() } label: { label("Stop", "stop.fill") }.tint(.red)
            } else if game.kind == .windows, model.setup != .ready {
                SetupButton()
            } else if state.installed {
                Button { model.play(game) } label: { label("Play", "play.fill") }.disabled(occupied)
            } else if model.queue.contains(game) {
                Button { model.pause(game) } label: { label("Pause Download", "pause.fill") }
            } else if game.kind == .mac, state.downloading {
                Button {} label: { label("Downloading \(Int(state.fraction * 100))%", "arrow.down") }.disabled(true)
            } else {
                Button { model.install(game) } label: { label(model.paused.contains(game.id) ? "Resume Download" : "Install", "arrow.down") }
            }
        }
        .buttonStyle(.glassProminent)
        .controlSize(.extraLarge)
    }

    private var occupied: Bool { game.kind == .windows && (model.busy != nil || model.session != nil) }
    private func label(_ text: String, _ symbol: String) -> some View { Label(text, systemImage: symbol).monospacedDigit().padding(.horizontal, 8) }
}

struct SetupButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        switch model.setup {
        case .needed: Button { model.setUpEngine() } label: { Label("Set Up Windows Games", systemImage: "wand.and.sparkles").padding(.horizontal, 8) }
        case .working(let text, _): Button(text) {}.disabled(true)
        case .signIn:
            Button { model.showsSignIn = true } label: { Label("Sign In to Steam", systemImage: "person.crop.circle").padding(.horizontal, 8) }
        case .ready: EmptyView()
        }
    }
}

struct SetupCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title3.bold())
                Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if case .working(_, let value) = model.setup { ProgressView(value: value).padding(.top, 6) }
            }
            Spacer(minLength: 0)
            SetupButton().buttonStyle(.glassProminent).controlSize(.large)
        }
        .padding(20)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 20))
    }

    private var title: String {
        switch model.setup {
        case .needed: "Play your Windows games here"
        case .working: "Setting up"
        case .signIn, .ready: "One sign-in left"
        }
    }
    private var detail: String {
        switch model.setup {
        case .needed: "EmuPC downloads what it needs, about 320 MB, and sets it up by itself."
        case .working: "This takes a few minutes. You can keep browsing."
        case .signIn, .ready: "Scan a code with the Steam app, or use your password. EmuPC does the rest."
        }
    }
}

/// Steam sign-in, inside EmuPC: a code to scan with the Steam app, or the account name
/// and password for people without it. An account without Steam Guard needs nothing more;
/// one with it gets a code by email, or in the app.
struct SignInSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var steam = SteamSignInModel.shared
    @State private var method = SteamSignInModel.SignInMethod.qr
    @State private var account = ""
    @State private var password = ""
    @State private var code = ""
    @FocusState private var focus: Field?
    private enum Field { case account, password, code }

    var body: some View {
        VStack(spacing: 18) {
            Text("Sign in to Steam").font(.title2.bold())
            if let prompt = steam.guardPrompt {
                guardForm(prompt)
            } else {
                Picker("Sign-in method", selection: $method) {
                    Text("Scan a Code").tag(SteamSignInModel.SignInMethod.qr)
                    Text("Password").tag(SteamSignInModel.SignInMethod.password)
                }
                .pickerStyle(.segmented).labelsHidden()
                if method == .qr { scan } else { passwordForm }
            }
            if let problem = steam.signInError { Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .multilineTextAlignment(.center)
        .padding(28)
        .frame(width: 360)
        .onAppear { steam.signInError = nil; steam.beginQR() }
        .onDisappear { steam.cancelSignIn() }
        .onChange(of: method) {
            steam.cancelSignIn()
            steam.signInError = nil
            if method == .qr { steam.beginQR() } else { focus = .account }
        }
        .onChange(of: steam.guardPrompt) { code = ""; if steam.guardPrompt?.codeType != nil { focus = .code } }
        .onChange(of: steam.accountName) {
            guard steam.signedIn else { return }
            model.updateSetup()
            dismiss()
        }
    }

    @ViewBuilder private var scan: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 20).fill(.white)
            if let code = steam.qrImage {
                Image(nsImage: code).interpolation(.none).resizable().scaledToFit().padding(16).accessibilityLabel("Sign-in QR code")
            } else if steam.signInError == nil { ProgressView().colorScheme(.light) }
        }
        .frame(width: 240, height: 240)
        if steam.signInError != nil {
            Button("New Code") { steam.beginQR() }.buttonStyle(.glass)
        } else {
            Text("On your phone, open the Steam app, tap Steam Guard, then scan this code.").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var passwordForm: some View {
        VStack(spacing: 10) {
            TextField("Account name", text: $account).textContentType(.username).focused($focus, equals: .account)
                .onSubmit { focus = .password }
            SecureField("Password", text: $password).textContentType(.password).focused($focus, equals: .password).onSubmit(submit)
        }
        .textFieldStyle(.roundedBorder).controlSize(.large).multilineTextAlignment(.leading).autocorrectionDisabled()
        proceed("Sign In", ready: !account.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty, action: submit)
        Text("Use your Steam account name, not your email. EmuPC sends your password only to Steam and never saves it.")
            .font(.callout).foregroundStyle(.secondary)
    }

    @ViewBuilder private func guardForm(_ prompt: SteamGuardPrompt) -> some View {
        if let type = prompt.codeType {
            Text(type == .device ? "Enter the code from the Steam app on your phone."
                 : "Enter the code Steam sent to your email\(prompt.hint.isEmpty ? "" : " (\(prompt.hint))").")
            TextField("Code", text: $code).textContentType(.oneTimeCode).font(.title3.monospaced()).textFieldStyle(.roundedBorder)
                .controlSize(.large).focused($focus, equals: .code).onSubmit { steam.submitGuardCode(code) }
            proceed("Continue", ready: code.trimmingCharacters(in: .whitespaces).count >= 5) { steam.submitGuardCode(code) }
        }
        if prompt.canApprove {
            Label(prompt.codeType == nil ? "Approve this sign-in in the Steam app or the email from Steam."
                  : "Or approve this sign-in in the Steam app.", systemImage: "iphone").foregroundStyle(.secondary)
        }
    }

    private func proceed(_ title: String, ready: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                Text(title).opacity(steam.signInBusy ? 0 : 1)
                if steam.signInBusy { ProgressView().controlSize(.small) }
            }.frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassProminent).controlSize(.large).disabled(!ready || steam.signInBusy)
    }

    private func submit() {
        guard !account.isEmpty, !password.isEmpty, !steam.signInBusy else { return }
        steam.signIn(account: account, password: password)
        password = ""
    }
}

/// What is happening now, floating over every page.
struct ActivityBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if let session = model.session {
                bar {
                    Image(systemName: "gamecontroller.fill")
                    Text(session.game.title).fontWeight(.medium)
                    Text(session.started, style: .timer).monospacedDigit().foregroundStyle(.secondary)
                    Button("Stop", systemImage: "stop.fill") { model.stop() }.buttonStyle(.borderless)
                }
            } else if let busy = model.busy {
                bar { ProgressView().controlSize(.small); Text("\(busy.text): \(busy.game.title)") }
            } else if case .working(let text, let value) = model.setup {
                bar { ProgressView(value: value).frame(width: 120); Text(text); Button("Cancel") { model.cancelWork() }.buttonStyle(.borderless) }
            } else if let game = model.queue.first {
                bar {
                    ProgressView(value: fraction).frame(width: 120)
                    Text(game.title).fontWeight(.medium)
                    Text(caption).monospacedDigit().foregroundStyle(.secondary)
                    Button("Pause", systemImage: "pause.fill") { model.pause(game) }.buttonStyle(.borderless).labelStyle(.iconOnly)
                }
            }
        }
        .transition(.blurReplace)
    }

    private var fraction: Double {
        let progress = model.progress
        return progress.phase == .checking && progress.checkTotal > 0 ? Double(progress.checkDone) / Double(progress.checkTotal) : progress.fraction
    }
    private var caption: String {
        let progress = model.progress
        func bytes(_ count: UInt64) -> String { Int64(clamping: count).formatted(.byteCount(style: .file)) }
        switch progress.phase {
        case .preparing: return "Getting the file list"
        case .checking: return "Checking files"
        case .finishing: return "Finishing"
        case .downloading:
            let speed = progress.bytesPerSecond > 0 ? ", \(bytes(UInt64(progress.bytesPerSecond)))/s" : ""
            return "\(bytes(progress.doneBytes)) of \(bytes(progress.totalBytes))\(speed)"
        }
    }

    private func bar(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 12) { content() }.lineLimit(1).padding(.horizontal, 20).padding(.vertical, 12).glassEffect(.regular.interactive(), in: .capsule)
    }
}
