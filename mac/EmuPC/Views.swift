// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

enum Tab: String, CaseIterable { case home = "Home", library = "Library" }

enum Filter: String, CaseIterable {
    case all = "All", installed = "Installed", windows = "Windows", mac = "Mac", favorites = "Favorites"
}

enum Order: String, CaseIterable { case recent = "Recently Played", title = "Title", time = "Most Played" }

/// The whole window is the game's picture. Everything else is glass on top of it.
struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var tab = Tab.home
    @State private var opened: Game?
    @State private var spotlight: Game?
    @State private var search = ""
    @State private var dimmed = false
    @FocusState private var searching: Bool

    var body: some View {
        @Bindable var model = model
        ZStack {
            Backdrop(game: opened ?? spotlight ?? model.recent.first, soft: opened == nil && (tab == .library || dimmed))
            Group {
                if let opened { GameView(game: opened).id(opened.id) }
                else if tab == .home { HomeView(spotlight: $spotlight, dimmed: $dimmed, open: open) }
                else { LibraryView(search: search, open: open) }
            }
            .transition(.opacity)
        }
        .overlay(alignment: .top) { bar }
        .overlay(alignment: .bottom) { ActivityBar().padding(.bottom, 20) }
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
        .animation(.smooth(duration: 0.35), value: opened)
        .animation(.smooth(duration: 0.35), value: tab)
        .sheet(isPresented: $model.showsSignIn) { SignInSheet() }
        .onChange(of: search) { if !search.isEmpty { tab = .library; opened = nil } }
        .alert("EmuPC", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") {}
        } message: { Text(model.error ?? "") }
        .modifier(SaveQuestionAlert())
    }

    private func open(_ game: Game) { spotlight = game; opened = game; searching = false }

    private var bar: some View {
        ZStack {
            GlassTabs(selection: Binding(get: { tab }, set: { tab = $0; opened = nil; dimmed = false; if $0 == .home { search = "" } }))
            HStack {
                if opened != nil {
                    Button { opened = nil } label: { Image(systemName: "chevron.left").frame(width: 38, height: 38).contentShape(.circle) }
                        .buttonStyle(.plain).glassEffect(.regular.interactive(), in: .circle)
                        .keyboardShortcut(.cancelAction).accessibilityLabel("Back")
                }
                Spacer()
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search", text: $search).textFieldStyle(.plain).focused($searching)
                    if !search.isEmpty {
                        Button("Clear", systemImage: "xmark.circle.fill") { search = "" }.labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 14).frame(width: searching || !search.isEmpty ? 240 : 150, height: 38)
                .glassEffect(.regular.interactive(), in: .capsule)
                .animation(.snappy, value: searching)
                Button("Search") { searching = true }.keyboardShortcut("f").hidden().frame(width: 0)
            }
            // Clear of the window's own buttons.
            .padding(.leading, 88).padding(.trailing, 18)
        }
        .padding(.top, 14)
    }
}

/// Asks before a game starts when its saves cannot be synced by themselves.
struct SaveQuestionAlert: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        // Every button answers; closing the alert another way counts as Cancel.
        content.alert(title, isPresented: Binding(get: { model.saveQuestion != nil }, set: { if !$0 { model.answer(.cancel) } })) {
            switch model.saveQuestion?.kind {
            case .differ:
                Button("Use Steam Cloud") { model.answer(.cloud) }
                Button("Use This Mac") { model.answer(.mac) }
            default:
                Button("Play Anyway") { model.answer(.play) }
            }
            Button("Cancel", role: .cancel) { model.answer(.cancel) }
        } message: { Text(message) }
    }

    private var title: String {
        guard let question = model.saveQuestion else { return "" }
        if case .differ = question.kind { return "Which \(question.game.title) saves do you want?" }
        return "Your \(question.game.title) saves could not be checked"
    }

    private var message: String {
        switch model.saveQuestion?.kind {
        case .differ(let entries):
            func newest(_ times: [UInt64]) -> String {
                guard let time = times.max(), time > 0 else { return "none" }
                return Date(timeIntervalSince1970: Double(time)).formatted(date: .abbreviated, time: .shortened)
            }
            return "Steam Cloud and this Mac have different saves.\n\nSteam Cloud: \(newest(entries.map(\.cloudTime)))\nThis Mac: \(newest(entries.map(\.localTime)))\n\nEmuPC keeps a backup of the ones you replace."
        case .unreachable(let reason): return "\(reason) You can play now, and EmuPC syncs next time."
        case nil: return ""
        }
    }
}

/// Glass tabs whose highlight slides between them.
struct GlassTabs: View {
    @Binding var selection: Tab
    @Namespace private var space

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Tab.allCases, id: \.self) { tab in
                Button { withAnimation(.snappy) { selection = tab } } label: {
                    Text(tab.rawValue).fontWeight(.semibold).padding(.horizontal, 20).frame(height: 32)
                        .background { if tab == selection { Capsule().fill(.white.opacity(0.2)).matchedGeometryEffect(id: "tab", in: space) } }
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain).foregroundStyle(tab == selection ? .primary : .secondary)
                .accessibilityAddTraits(tab == selection ? .isSelected : [])
            }
        }
        .padding(3)
        .glassEffect(.regular, in: .capsule)
    }
}

/// The game's picture across the window, melting into its own colours.
struct Backdrop: View {
    let game: Game?
    let soft: Bool

    var body: some View {
        ZStack {
            Color.black
            if let game {
                let sources = [game.hero, game.header].compactMap { $0 } + game.webHeaders
                GeometryReader { space in
                    ZStack(alignment: .top) {
                        Art(sources: sources, pixels: 160) { Color.clear }
                            .frame(width: space.size.width, height: space.size.height).clipped()
                            .blur(radius: 70, opaque: true).saturation(1.5).overlay(.black.opacity(0.45))
                        Art(sources: sources, pixels: 2800) { Color.clear }
                            .frame(width: space.size.width, height: space.size.height * 0.8).clipped()
                            .overlay { LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .leading, endPoint: .center) }
                            .mask(LinearGradient(stops: [.init(color: .black, location: 0.45), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
                            .opacity(soft ? 0 : 1)
                    }
                }
                .id(game.id)
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.6), value: game?.id)
        .animation(.easeInOut(duration: 0.4), value: soft)
        .accessibilityHidden(true)
    }
}

struct HomeView: View {
    @Environment(AppModel.self) private var model
    @Binding var spotlight: Game?
    @Binding var dimmed: Bool
    let open: (Game) -> Void
    @State private var hovered: Game?

    var body: some View {
        GeometryReader { space in
            ScrollView {
                VStack(alignment: .leading, spacing: 34) {
                    if let game = spotlight ?? model.recent.first {
                        VStack(alignment: .leading, spacing: 20) {
                            GameLogo(game: game, height: 130)
                            Text(summary(game)).font(.title3.weight(.medium)).foregroundStyle(.white.opacity(0.8)).shadow(radius: 6)
                            HStack(spacing: 12) {
                                PlayButton(game: game)
                                Button("More") { open(game) }.buttonStyle(SecondaryButton())
                            }
                        }
                        .id(game.id).transition(.opacity)
                        .padding(.horizontal, 48)
                        // Leaves the first row in view below.
                        .frame(maxWidth: .infinity, minHeight: max(360, space.size.height - 250), alignment: .bottomLeading)
                    }
                    if model.setup != .ready { SetupCard().padding(.horizontal, 48) }
                    row("Jump Back In", Array(model.recent.prefix(12)), wide: true)
                    row("Installed", model.games.filter { model.state($0).installed })
                    row("Favorites", model.games.filter { model.choices[$0.id]?.favorite == true })
                    row("Windows Games", model.games.filter { $0.kind == .windows })
                    row("Made for Mac", model.games.filter { $0.kind == .mac })
                }
                .padding(.bottom, 90)
                .animation(.easeInOut(duration: 0.4), value: spotlight)
            }
            .scrollIndicators(.never)
            .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y > 160 } action: { dimmed = $1 }
        }
        .overlay {
            if model.games.isEmpty, let problem = model.libraryError {
                ContentUnavailableView("No games found", systemImage: "gamecontroller", description: Text(problem))
            }
        }
        // The picture follows the pointer once it rests on a game.
        .task(id: hovered) {
            guard let hovered, (try? await Task.sleep(for: .milliseconds(300))) != nil else { return }
            spotlight = hovered
        }
    }

    private func summary(_ game: Game) -> String {
        var parts = [game.kind == .mac ? "Mac" : "Windows"]
        if let time = game.playTime { parts.append("\(time) played") }
        if let date = game.lastPlayed { parts.append(date.formatted(.relative(presentation: .named))) }
        return parts.joined(separator: "  ·  ")
    }

    @ViewBuilder private func row(_ title: String, _ games: [Game], wide: Bool = false) -> some View {
        if !games.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                Text(title).font(.title2.bold()).padding(.horizontal, 48)
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 18) {
                        ForEach(games) { game in
                            GameCard(game: game, wide: wide) { open(game) }
                                .frame(width: wide ? 270 : 160)
                                .onHover { if wide { hovered = $0 ? game : nil } }
                        }
                    }
                    .padding(.horizontal, 48).padding(.vertical, 12)
                }
                .scrollIndicators(.never).scrollClipDisabled().padding(.vertical, -12)
            }
        }
    }
}

struct LibraryView: View {
    @Environment(AppModel.self) private var model
    let search: String
    let open: (Game) -> Void
    @State private var filter = Filter.all
    @AppStorage("order") private var order = Order.recent

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                HStack(spacing: 10) {
                    Text(search.isEmpty ? "Library" : "Results").font(.system(size: 38, weight: .bold))
                    Spacer()
                    GlassEffectContainer(spacing: 8) {
                        HStack(spacing: 8) { ForEach(Filter.allCases, id: \.self) { chip($0) } }
                    }
                    Menu { Picker("Sort by", selection: $order) { ForEach(Order.allCases, id: \.self) { Text($0.rawValue) } }.pickerStyle(.inline) }
                        label: { Image(systemName: "arrow.up.arrow.down") }
                        .menuIndicator(.hidden).buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large).accessibilityLabel("Sort")
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 158, maximum: 210), spacing: 22)], spacing: 22) {
                    ForEach(visible) { game in GameCard(game: game) { open(game) } }
                }
            }
            .padding(.horizontal, 48).padding(.top, 84).padding(.bottom, 90)
        }
        .scrollIndicators(.never)
        .overlay { if visible.isEmpty { empty } }
        .animation(.smooth, value: filter)
    }

    private func chip(_ item: Filter) -> some View {
        Button { filter = item } label: {
            Text(item.rawValue).fontWeight(.medium).foregroundStyle(filter == item ? .black : .white)
                .padding(.horizontal, 16).frame(height: 34).contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .background(.white.opacity(filter == item ? 0.95 : 0), in: .capsule)
        .glassEffect(filter == item ? .clear.interactive() : .regular.interactive(), in: .capsule)
        .accessibilityAddTraits(filter == item ? .isSelected : [])
    }

    private var visible: [Game] {
        let games = model.games.filter { game in
            guard search.isEmpty || game.title.localizedStandardContains(search) else { return false }
            return switch filter {
            case .all: true
            case .installed: model.state(game).installed
            case .favorites: model.choices[game.id]?.favorite == true
            case .mac: game.kind == .mac
            case .windows: game.kind == .windows
            }
        }
        return switch order {
        case .title: games
        case .recent: games.sorted { ($0.lastPlayed ?? .distantPast) > ($1.lastPlayed ?? .distantPast) }
        case .time: games.sorted { $0.minutesPlayed > $1.minutesPlayed }
        }
    }

    @ViewBuilder private var empty: some View {
        if let problem = model.libraryError {
            ContentUnavailableView("No games found", systemImage: "gamecontroller", description: Text(problem))
        } else if !search.isEmpty {
            ContentUnavailableView.search(text: search)
        } else if filter == .installed {
            ContentUnavailableView("Nothing installed", systemImage: "internaldrive", description: Text("Open a game and press Install."))
        } else if filter == .favorites {
            ContentUnavailableView("No favorites", systemImage: "heart", description: Text("Open a game and press the heart to keep it here."))
        }
    }
}

struct GameLogo: View {
    let game: Game
    let height: CGFloat

    var body: some View {
        if let logo = game.logo {
            Art(sources: [logo], pixels: 1100, mode: .fit) { title }
                .frame(maxWidth: 440, maxHeight: height, alignment: .bottomLeading)
                .shadow(color: .black.opacity(0.5), radius: 14)
                .accessibilityElement().accessibilityLabel(game.title)
        } else { title }
    }

    private var title: some View {
        Text(game.title).font(.system(size: 52, weight: .heavy)).foregroundStyle(.white).shadow(color: .black.opacity(0.6), radius: 12)
    }
}

struct GameCard: View {
    @Environment(AppModel.self) private var model
    let game: Game
    var wide = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Color.clear.aspectRatio(wide ? 460 / 215 : 2 / 3, contentMode: .fit)
                .overlay { if wide { banner } else { cover } }
                .clipShape(.rect(cornerRadius: 18))
                .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(.white.opacity(hovering ? 0.7 : 0.12), lineWidth: hovering ? 2 : 1) }
                .overlay(alignment: .topTrailing) {
                    if model.state(game).installed { badge("checkmark", "Installed", .white) }
                    else if game.kind == .windows, game.needsDirectX12 || model.antiCheat[game.id] != nil { badge("exclamationmark.triangle.fill", "This game may not run", .yellow) }
                }
                .shadow(color: .black.opacity(hovering ? 0.55 : 0.3), radius: hovering ? 24 : 10, y: hovering ? 14 : 5)
                .scaleEffect(hovering ? 1.05 : 1)
                .contentShape(.rect(cornerRadius: 18))
        }
        .buttonStyle(.plain)
        .help(game.title)
        .accessibilityLabel(game.title)
        .onHover { hovering = $0 }
        .zIndex(hovering ? 1 : 0)
        .animation(.spring(duration: 0.3, bounce: 0.25), value: hovering)
    }

    private func badge(_ symbol: String, _ text: String, _ color: Color) -> some View {
        // Solid behind the glass: clear glass disappears on a bright cover.
        Image(systemName: symbol).font(.callout.bold()).foregroundStyle(color).frame(width: 30, height: 30)
            .background(.black.opacity(0.75), in: .circle).glassEffect(.clear, in: .circle).padding(8).help(text).accessibilityLabel(text)
    }

    private var banners: [URL] { [game.header].compactMap { $0 } + game.webHeaders }
    private var banner: some View {
        Art(sources: banners, pixels: 700) { ZStack { Rectangle().fill(.white.opacity(0.08)); name } }
    }
    private var cover: some View {
        Art(sources: [game.cover].compactMap { $0 } + game.webCovers, pixels: 600) {
            // No tall cover anywhere: the wide picture over a blurred copy of itself.
            ZStack {
                Art(sources: banners, pixels: 200) { Rectangle().fill(.white.opacity(0.08)) }.blur(radius: 24).overlay(.black.opacity(0.25))
                Art(sources: banners, pixels: 600, mode: .fit) { name }
            }
        }
    }
    private var name: some View { Text(game.title).font(.title3.bold()).multilineTextAlignment(.center).padding() }
}

/// The one thing to press: white glass, the same in every state of the window.
struct PrimaryButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.title3.weight(.semibold)).foregroundStyle(.black)
            .padding(.horizontal, 28).frame(minHeight: 50)
            // Tinted glass turns grey in a window that is not in front, so the white is its own layer.
            .background(.white.opacity(0.95), in: .capsule)
            .glassEffect(.clear.interactive(), in: .capsule)
            .opacity(enabled ? 1 : 0.5).contentShape(.capsule)
            .scaleEffect(configuration.isPressed ? 0.96 : 1).animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}

struct SecondaryButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.title3.weight(.semibold)).padding(.horizontal, 26).frame(minHeight: 50)
            .glassEffect(.regular.interactive(), in: .capsule).contentShape(.capsule)
            .scaleEffect(configuration.isPressed ? 0.96 : 1).animation(.snappy(duration: 0.15), value: configuration.isPressed)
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
                Button { model.stop() } label: { label("Stop", "stop.fill") }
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
        .buttonStyle(PrimaryButton())
    }

    private var occupied: Bool { game.kind == .windows && (model.busy != nil || model.session != nil) }
    private func label(_ text: String, _ symbol: String) -> some View { Label(text, systemImage: symbol).monospacedDigit() }
}

struct SetupButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        switch model.setup {
        case .needed: Button { model.setUpEngine() } label: { Label("Set Up Windows Games", systemImage: "wand.and.sparkles") }
        case .working(let text, _): Button(text) {}.disabled(true)
        case .locked:
            Button { Task { await model.checkSignIn() } } label: { Label("Unlock", systemImage: "lock.open") }
        case .signIn:
            Button { model.showsSignIn = true } label: { Label("Sign In to Steam", systemImage: "person.crop.circle") }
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
            SetupButton().buttonStyle(PrimaryButton())
        }
        .padding(.horizontal, 26).padding(.vertical, 20)
        .glassEffect(.regular, in: .rect(cornerRadius: 28))
    }

    private var title: String {
        switch model.setup {
        case .needed: "Play your Windows games here"
        case .working: "Setting up"
        case .locked: "Your Steam sign-in is locked"
        case .signIn, .ready: "One sign-in left"
        }
    }
    private var detail: String {
        switch model.setup {
        case .needed: "EmuPC downloads what it needs, about 320 MB, and sets it up by itself."
        case .working: "This takes a few minutes. You can keep browsing."
        case .locked: "macOS asks before a new version of EmuPC may use it. Your Mac password unlocks it."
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
        .frame(width: 380)
        .preferredColorScheme(.dark)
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
        .buttonStyle(PrimaryButton()).disabled(!ready || steam.signInBusy)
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
