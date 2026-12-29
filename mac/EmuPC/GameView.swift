// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

struct GameView: View {
    @Environment(AppModel.self) private var model
    let game: Game
    @State private var removing = false

    var body: some View {
        GeometryReader { space in
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    GameLogo(game: game, height: 170)
                        .frame(maxWidth: .infinity, minHeight: max(260, space.size.height * 0.52), alignment: .bottomLeading)
                    HStack(spacing: 12) {
                        PlayButton(game: game)
                        let on = choices.wrappedValue.favorite
                        circle(on ? "heart.fill" : "heart", on ? "Remove from Favorites" : "Add to Favorites") { choices.wrappedValue.favorite.toggle() }
                        if game.kind == .windows, model.state(game).installed {
                            circle("trash", "Remove Game") { removing = true }.disabled(model.session != nil || model.busy != nil)
                        }
                    }
                    if let names = model.antiCheat[game.id], game.kind == .windows {
                        note("This game uses \(names.formatted()). Anti-cheat usually blocks Windows games on a Mac, so it may not start, or may only work offline.", "exclamationmark.shield.fill")
                    }
                    if game.needsDirectX12 {
                        note("This game needs DirectX 12, which EmuPC can't run yet. It won't start.", "exclamationmark.triangle.fill")
                    }
                    if game.oldMacBuild {
                        note("The Mac version is 32-bit, which macOS no longer runs. EmuPC uses the Windows version.", "info.circle.fill")
                    }
                    GlassEffectContainer(spacing: 14) {
                        HStack(spacing: 14) {
                            ForEach(facts, id: \.0) { name, value in
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(name).font(.callout).foregroundStyle(.secondary)
                                    Text(value).font(.title3.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading).padding(18)
                                .glassEffect(.regular, in: .rect(cornerRadius: 22))
                            }
                        }
                    }
                    if game.kind == .windows { options }
                }
                .padding(.horizontal, 48).padding(.bottom, 90)
            }
            .scrollIndicators(.never)
        }
        .confirmationDialog("Remove \(game.title)?", isPresented: $removing) {
            Button("Move to Trash", role: .destructive) { model.remove(game) }
        } message: { Text("Its files go to the Trash. Saves that the game keeps in its own folder go with them.") }
    }

    private func circle(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.title3).frame(width: 50, height: 50).contentShape(.circle) }
            .buttonStyle(.plain).glassEffect(.regular.interactive(), in: .circle).help(title).accessibilityLabel(title)
    }

    private var choices: Binding<GameChoices> {
        Binding(get: { model.choices[game.id] ?? GameChoices() }, set: { model.choices[game.id] = $0 })
    }

    private var facts: [(String, String)] {
        var facts = [("Runs as", game.kind == .mac ? "Mac game" : "Windows game")]
        if let time = game.playTime { facts.append(("Played", time)) }
        if let date = game.lastPlayed { facts.append(("Last played", date.formatted(date: .abbreviated, time: .omitted))) }
        let size = model.state(game).size
        if size > 0 { facts.append(("Size", size.formatted(.byteCount(style: .file)))) }
        if game.controller { facts.append(("Controller", "Supported")) }
        return facts
    }

    private func note(_ text: String, _ symbol: String) -> some View {
        Label(text, systemImage: symbol).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 20).padding(.vertical, 14).glassEffect(.regular, in: .rect(cornerRadius: 20))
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
                    Text("Steam Cloud saves")
                    HStack(spacing: 12) {
                        Toggle("Steam Cloud saves", isOn: Binding(get: { choices.wrappedValue.cloudOff != true }, set: { choices.wrappedValue.cloudOff = $0 ? nil : true }))
                            .labelsHidden().toggleStyle(.switch)
                        if model.usesCloud(game), let note = model.cloudNotes[game.id] { Text(note).foregroundStyle(.secondary) }
                    }
                }
                GridRow {
                    Text("FPS counter")
                    Toggle("FPS counter", isOn: choices.hud).labelsHidden().toggleStyle(.switch)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(22)
        .glassEffect(.regular, in: .rect(cornerRadius: 26))
    }
}
