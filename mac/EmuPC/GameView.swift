// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

struct GameView: View {
    @Environment(AppModel.self) private var model
    let game: Game
    @State private var removing = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HeroImage(game: game, height: 380)
                    .overlay(alignment: .bottomLeading) { GameLogo(game: game, height: 120).padding(24) }
                VStack(alignment: .leading, spacing: 24) {
                    HStack(spacing: 28) {
                        PlayButton(game: game)
                        ForEach(facts, id: \.0) { name, value in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(name).font(.caption).foregroundStyle(.secondary)
                                Text(value).font(.callout.weight(.medium))
                            }
                        }
                    }
                    if let names = model.antiCheat[game.id], game.kind == .windows {
                        note("This game uses \(names.formatted()). Anti-cheat usually blocks Windows games on a Mac, so it may not start, or may only work offline.", "exclamationmark.shield")
                    }
                    if game.oldMacBuild {
                        note("The Mac version is 32-bit, which macOS no longer runs. EmuPC uses the Windows version.", "info.circle")
                    }
                    if game.kind == .windows { options }
                }
                .padding(.horizontal, 24)
                .frame(maxWidth: 900, alignment: .leading)
            }
            .padding(.bottom, 72)
        }
        .ignoresSafeArea(edges: .top)
        .navigationTitle(game.title)
        .toolbar {
            ToolbarItem {
                let on = choices.wrappedValue.favorite
                Button(on ? "Remove from Favorites" : "Add to Favorites", systemImage: on ? "heart.fill" : "heart") { choices.wrappedValue.favorite.toggle() }
            }
            if game.kind == .windows, model.state(game).installed {
                ToolbarItem { Button("Remove Game", systemImage: "trash") { removing = true }.disabled(model.session != nil || model.busy != nil) }
            }
        }
        .confirmationDialog("Remove \(game.title)?", isPresented: $removing) {
            Button("Move to Trash", role: .destructive) { model.remove(game) }
        } message: { Text("Its files go to the Trash. Saves that the game keeps in its own folder go with them.") }
    }

    private var choices: Binding<GameChoices> {
        Binding(get: { model.choices[game.id] ?? GameChoices() }, set: { model.choices[game.id] = $0 })
    }

    private var facts: [(String, String)] {
        var facts = [("Runs as", game.kind == .mac ? "Mac game" : "Windows game")]
        if game.minutesPlayed > 0 {
            facts.append(("Played", game.minutesPlayed < 60 ? "\(game.minutesPlayed) min" : "\((Double(game.minutesPlayed) / 60).formatted(.number.precision(.fractionLength(0...1)))) hours"))
        }
        if let date = game.lastPlayed { facts.append(("Last played", date.formatted(date: .abbreviated, time: .omitted))) }
        let size = model.state(game).size
        if size > 0 { facts.append(("Size", size.formatted(.byteCount(style: .file)))) }
        if game.controller { facts.append(("Controller", "Supported")) }
        return facts
    }

    private func note(_ text: String, _ symbol: String) -> some View {
        Label(text, systemImage: symbol).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Options").font(.title3.bold())
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 18, verticalSpacing: 12) {
                if game.launches.count > 1 {
                    GridRow {
                        Text("Start with")
                        Picker("Start with", selection: Binding(get: { model.launch(for: game) }, set: { option in
                            choices.wrappedValue.launch = option.map { .init(executable: $0.executable, arguments: $0.arguments) }
                        })) {
                            ForEach(game.launches, id: \.self) { option in
                                Text(option.name.isEmpty ? option.executable + " " + option.arguments : option.name).tag(Optional(option))
                            }
                        }
                        .labelsHidden().fixedSize()
                    }
                }
                GridRow {
                    Text("Start arguments")
                    TextField("Start arguments", text: choices.arguments, prompt: Text("None")).labelsHidden().frame(maxWidth: 320)
                }
                GridRow {
                    Text("Frame rate display")
                    Toggle("Frame rate display", isOn: choices.hud).labelsHidden().toggleStyle(.switch)
                }
            }
        }
    }
}
