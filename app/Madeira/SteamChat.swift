// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
import SwiftUI
import UIKit
import UserNotifications

// EmuPC: Steam chat (one-to-one friend messages) on the Friends overlay's
// companion chat session (SteamFriendsModel.chatSession, iOS client type, New
// Steam Chat mode).
//
// Incoming: FriendMessagesClient.IncomingMessage#1 pushes, forwarded by
// SteamFriendsModel.handleServiceNotification (also the account's own messages
// from other devices, as local echoes, and typing notices).
// History: FriendMessages.GetRecentMessages#1 when a conversation opens.
// Sending: FriendMessages.SendMessage#1. Read: FriendMessages.AckMessage#1, so
// Steam on other devices clears the unread mark too.
// Notifications: an in-app banner (SteamInviteBanner shows it, on the library and
// over a running game) and, when EmuPC is in the background, an iOS notification.
// While a game runs the chat session stays online only with "Chat while playing"
// on (madeira.steamChat.whilePlaying): it is a second logon of the account beside
// Valve's client in Madeira Dock, with its own client type and login ID.
// Log tag: [steam-chat].

struct SteamChatMessage: Identifiable, Equatable {
    let friendID: UInt64
    let fromMe: Bool
    var text: String
    let time: Date
    var ordinal: UInt64
    /// Not yet confirmed by Steam (sent from here).
    var pending = false
    var failed = false
    var localID = UUID()

    var id: String { pending || failed ? localID.uuidString : "\(friendID)-\(Int(time.timeIntervalSince1970))-\(ordinal)-\(fromMe ? 1 : 0)" }
}

@MainActor
final class SteamChatModel: ObservableObject {
    static let shared = SteamChatModel()

    static let notifyKey = "madeira.steamChat.notify"
    static let whilePlayingKey = "madeira.steamChat.whilePlaying"
    /// iOS notifications and in-app banners for new messages (default on).
    static var notify: Bool {
        get { UserDefaults.standard.object(forKey: notifyKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: notifyKey) }
    }
    /// Keep the chat session online while a game runs (default off).
    static var whilePlaying: Bool {
        get { UserDefaults.standard.bool(forKey: whilePlayingKey) }
        set { UserDefaults.standard.set(newValue, forKey: whilePlayingKey) }
    }

    @Published private(set) var conversations: [UInt64: [SteamChatMessage]] = [:]
    @Published private(set) var unread: [UInt64: Int] = [:]
    @Published private(set) var typing: [UInt64: Date] = [:]
    @Published private(set) var loadingHistory: Set<UInt64> = []
    /// The conversation on screen: its messages are read as they arrive.
    @Published var openFriend: UInt64?
    /// The newest message for the in-app banner.
    @Published var banner: SteamChatMessage?
    /// A conversation to open (banner or notification tap); the Friends overlay opens it.
    @Published var presented: PresentedChat?
    @Published var sendError: String?

    struct PresentedChat: Identifiable, Equatable { let id: UInt64 }

    private var loadedHistory: Set<UInt64> = []
    private var bannerTask: Task<Void, Never>?
    private var typingTasks: [UInt64: Task<Void, Never>] = [:]
    private static let steamID64Base: UInt64 = 76561197960265728

    private var friends: SteamFriendsModel { .shared }
    private var session: SteamSession { SteamFriendsModel.shared.chatSession }

    var totalUnread: Int { unread.values.reduce(0, +) }

    func lastMessage(_ friend: UInt64) -> SteamChatMessage? { conversations[friend]?.last }

    /// Steam's own unread counts (GetActiveMessageSessions), so messages that came in
    /// while EmuPC was closed show too. Steam's count wins; the open chat stays at 0.
    func seedUnread(_ counts: [UInt64: Int]) {
        for (friend, count) in counts where friend != openFriend {
            unread[friend] = count > 0 ? count : nil
        }
    }

    // MARK: Incoming

    /// One FriendMessagesClient.IncomingMessage notification (SteamFriendsModel forwards it).
    func ingest(notification body: Data) {
        // 1 steamid_friend fixed64, 2 chat_entry_type (1 message, 2 typing), 4 message,
        // 5 rtime32_server_timestamp, 6 ordinal, 7 local_echo, 8 message_no_bbcode.
        let f = Proto.fields(body)
        guard let friend = f[1]?.first?.u64, friend != session.steamID else { return }
        let entryType = f[2]?.first?.u64 ?? 1
        let echo = f[7]?.first?.u64 == 1
        if entryType == 2 {
            if !echo { markTyping(friend) }
            return
        }
        guard entryType == 1, let raw = f[4]?.first?.string, !raw.isEmpty else { return }
        let time = f[5]?.first?.u64.map { Date(timeIntervalSince1970: Double($0)) } ?? Date()
        let ordinal = f[6]?.first?.u64 ?? 0
        let message = SteamChatMessage(friendID: friend, fromMe: echo, text: Self.display(raw),
                                       time: time, ordinal: ordinal)
        typing[friend] = nil
        guard insert(message) else { return }
        guard !echo else { return }
        SteamLog.event("[steam-chat] message from=\(friend) chars=\(message.text.count)")
        if openFriend == friend, UIApplication.shared.applicationState == .active {
            ack(friend, time: time)
        } else {
            unread[friend, default: 0] += 1
            announce(message)
        }
    }

    /// Adds a message once (Steam can deliver a pushed message again in the history).
    @discardableResult
    private func insert(_ message: SteamChatMessage) -> Bool {
        var list = conversations[message.friendID] ?? []
        if list.contains(where: { !$0.pending && !$0.failed && $0.fromMe == message.fromMe
                                  && $0.ordinal == message.ordinal
                                  && abs($0.time.timeIntervalSince(message.time)) < 1 && $0.text == message.text }) {
            return false
        }
        // A local echo of a message sent from here confirms the pending copy.
        if message.fromMe, let i = list.firstIndex(where: { $0.pending && $0.text == message.text }) {
            list[i] = message
        } else {
            list.append(message)
        }
        list.sort { ($0.time, $0.ordinal) < ($1.time, $1.ordinal) }
        conversations[message.friendID] = list
        return true
    }

    private func markTyping(_ friend: UInt64) {
        typing[friend] = Date()
        typingTasks[friend]?.cancel()
        typingTasks[friend] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled else { return }
            self?.typing[friend] = nil
        }
    }

    // MARK: Notifications

    private func announce(_ message: SteamChatMessage) {
        guard Self.notify else { return }
        if UIApplication.shared.applicationState == .active {
            banner = message
            bannerTask?.cancel()
            bannerTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 7_000_000_000)
                guard !Task.isCancelled, self?.banner == message else { return }
                withAnimation(.easeInOut(duration: 0.25)) { self?.banner = nil }
            }
        } else {
            let content = UNMutableNotificationContent()
            content.title = friends.name(message.friendID)
            content.body = message.text
            content.sound = .default
            content.threadIdentifier = "steam-chat-\(message.friendID)"
            content.userInfo = ["steamChatFriend": String(message.friendID)]
            let request = UNNotificationRequest(identifier: "madeira.steam-chat.\(message.friendID).\(message.ordinal).\(Int(message.time.timeIntervalSince1970))",
                                                content: content, trigger: nil)
            UNUserNotificationCenter.current().add(request)
        }
    }

    func dismissBanner() {
        bannerTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) { banner = nil }
    }

    /// Asks once for notification permission (the first time chat is used).
    static func requestNotificationPermission() {
        guard notify else { return }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                SteamLog.event("[steam-chat] notification permission granted=\(granted)")
            }
        }
    }

    func open(_ friend: UInt64) {
        dismissBanner()
        presented = PresentedChat(id: friend)
    }

    // MARK: History, read marks

    func opened(_ friend: UInt64) async {
        openFriend = friend
        Self.requestNotificationPermission()
        if let last = conversations[friend]?.last(where: { !$0.fromMe }) { ack(friend, time: last.time) }
        unread[friend] = nil
        let thread = "steam-chat-\(friend)"
        UNUserNotificationCenter.current().getDeliveredNotifications { delivered in
            let ids = delivered.filter { $0.request.content.threadIdentifier == thread }.map(\.request.identifier)
            if !ids.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids) }
        }
        guard !loadedHistory.contains(friend) else { return }
        await loadHistory(friend)
    }

    func closed(_ friend: UInt64) {
        if openFriend == friend { openFriend = nil }
    }

    func loadHistory(_ friend: UInt64) async {
        guard !loadingHistory.contains(friend) else { return }
        loadingHistory.insert(friend)
        defer { loadingHistory.remove(friend) }
        do {
            try await session.ensureConnected()
            // CFriendMessages_GetRecentMessages_Request: 1 steamid1, 2 steamid2, 3 count,
            // 4 most_recent_conversation, 6 bbcode_format.
            var r = ProtobufEncoder()
            r.writeFixed64(fieldNumber: 1, value: session.steamID)
            r.writeFixed64(fieldNumber: 2, value: friend)
            r.writeUInt32(fieldNumber: 3, value: 60)
            r.writeBool(fieldNumber: 4, value: false)
            r.writeBool(fieldNumber: 6, value: true)
            // time_last: messages up to this time. Unset it is 0, and Steam returns none.
            r.writeUInt32(fieldNumber: 8, value: UInt32.max)
            let body = try await session.callServiceMethod(method: .friendMessagesRecent, body: r.data, timeout: 15)
            let me = session.steamID & 0xFFFFFFFF
            var count = 0
            // 1 messages { 1 accountid, 2 timestamp, 3 message, 4 ordinal }
            for entry in Proto.messages(body, 1) {
                let m = Proto.fields(entry)
                guard let account = m[1]?.first?.u64, let raw = m[3]?.first?.string,
                      let stamp = m[2]?.first?.u64 else { continue }
                let message = SteamChatMessage(friendID: friend, fromMe: account == me, text: Self.display(raw),
                                               time: Date(timeIntervalSince1970: Double(stamp)),
                                               ordinal: m[4]?.first?.u64 ?? 0)
                if insert(message) { count += 1 }
            }
            loadedHistory.insert(friend)
            SteamLog.event("[steam-chat] history friend=\(friend) messages=\(count)")
        } catch {
            sendError = "Couldn't load this chat: \(error.localizedDescription)"
            SteamLog.event("[steam-chat] history failed friend=\(friend): \(error)")
        }
    }

    private func ack(_ friend: UInt64, time: Date) {
        // CFriendMessages_AckMessage_Notification: 1 steamid_partner fixed64, 2 timestamp.
        var n = ProtobufEncoder()
        n.writeFixed64(fieldNumber: 1, value: friend)
        n.writeUInt32(fieldNumber: 2, value: UInt32(max(0, time.timeIntervalSince1970)))
        let session = self.session
        Task { @MainActor in try? await session.sendServiceNotification(method: .friendMessagesAck, body: n.data) }
    }

    // MARK: Sending

    func send(_ text: String, to friend: UInt64) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var message = SteamChatMessage(friendID: friend, fromMe: true, text: trimmed, time: Date(), ordinal: 0, pending: true)
        conversations[friend, default: []].append(message)
        do {
            try await session.ensureConnected()
            // CFriendMessages_SendMessage_Request: 1 steamid, 2 chat_entry_type (1), 3 message,
            // 4 contains_bbcode, 5 echo_to_sender (Steam on the account's other devices shows it).
            var req = ProtobufEncoder()
            req.writeFixed64(fieldNumber: 1, value: friend)
            req.writeInt32(fieldNumber: 2, value: 1)
            req.writeString(fieldNumber: 3, value: trimmed)
            req.writeBool(fieldNumber: 4, value: false)
            req.writeBool(fieldNumber: 5, value: true)
            let body = try await session.callServiceMethod(method: .friendMessagesSendMessage, body: req.data, timeout: 15)
            // Response: 1 modified_message, 2 server_timestamp, 3 ordinal, 4 message_without_bb_code.
            let f = Proto.fields(body)
            let stamp = f[2]?.first?.u64.map { Date(timeIntervalSince1970: Double($0)) } ?? message.time
            let sent = SteamChatMessage(friendID: friend, fromMe: true,
                                        text: f[4]?.first?.string.flatMap { $0.isEmpty ? nil : $0 } ?? trimmed,
                                        time: stamp, ordinal: f[3]?.first?.u64 ?? 0)
            var list = conversations[friend] ?? []
            list.removeAll { $0.localID == message.localID }
            conversations[friend] = list
            insert(sent)
            SteamLog.event("[steam-chat] sent to=\(friend) chars=\(trimmed.count)")
        } catch {
            message.pending = false
            message.failed = true
            if var list = conversations[friend], let i = list.firstIndex(where: { $0.localID == message.localID }) {
                list[i] = message
                conversations[friend] = list
            }
            sendError = "Message not sent: \(error.localizedDescription)"
            SteamLog.event("[steam-chat] send failed to=\(friend): \(error)")
        }
    }

    func retry(_ message: SteamChatMessage) async {
        conversations[message.friendID]?.removeAll { $0.localID == message.localID }
        await send(message.text, to: message.friendID)
    }

    // MARK: Text

    /// Steam's BBCode as plain text: game invites named, emoticons as :name:,
    /// links as their text or address, any other tag dropped.
    static func display(_ raw: String) -> String {
        if raw.contains("[lobbyinvite") || raw.contains("[gameinvite") {
            let rest = raw.replacingOccurrences(of: #"\[(lobbyinvite|gameinvite)[^\]]*\](.*?)\[/\1\]"#, with: "",
                                                options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return rest.isEmpty ? "🎮 Game invite" : "🎮 Game invite · \(rest)"
        }
        var s = raw
        s = s.replacingOccurrences(of: #"\[emoticon\](.*?)\[/emoticon\]"#, with: ":$1:", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\[sticker type="([^"]*)"[^\]]*\]\[/sticker\]"#, with: "Sticker: $1", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\[url=([^\]]*)\](.*?)\[/url\]"#, with: "$2", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\[img[^\]]*\](.*?)\[/img\]"#, with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\[/?(b|i|u|s|code|quote|spoiler|url|random|flip|tradeofferlink|tradeoffer)(?:[ =][^\]]*)?\]"#,
                                   with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\[", with: "[")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Look

/// Steam's status colours: in a game green, online blue, offline grey.
enum SteamStatusColor {
    static let inGame = Color(red: 0.57, green: 0.75, blue: 0.27)
    static let online = Color(red: 0.34, green: 0.78, blue: 0.93)
    static let offline = Color(white: 0.5)
    static func of(_ friend: SteamFriend?) -> Color {
        guard let friend else { return offline }
        return friend.inGame ? inGame : friend.online ? online : offline
    }
}

/// A friend's Steam avatar, round, with Steam's status colour as a ring.
struct SteamAvatar: View {
    let friend: SteamFriend
    var size: CGFloat = 40
    var showsStatus = false

    var body: some View {
        AsyncImage(url: friend.avatarURL, transaction: Transaction(animation: .easeOut(duration: 0.2))) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                ZStack {
                    LinearGradient(colors: [Color(white: 0.32), Color(white: 0.2)], startPoint: .top, endPoint: .bottom)
                    Text(String(friend.name.prefix(1)).uppercased())
                        .font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.9))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .padding(showsStatus ? max(2, size * 0.05) : 0)
        .overlay {
            if showsStatus {
                Circle().strokeBorder(SteamStatusColor.of(friend), lineWidth: max(2, size * 0.05))
            }
        }
        .accessibilityHidden(true)
    }
}

/// Names of Steam games the account doesn't own (a friend's game), from the store,
/// cached across launches.
@MainActor
final class SteamAppNames: ObservableObject {
    static let shared = SteamAppNames()
    private static let key = "madeira.steamAppNames"
    @Published private var names: [Int: String]
    private var asked: Set<Int> = []

    private init() {
        let saved = UserDefaults.standard.dictionary(forKey: Self.key) as? [String: String] ?? [:]
        names = Dictionary(uniqueKeysWithValues: saved.compactMap { k, v in Int(k).map { ($0, v) } })
    }

    /// The game's name, or "A Steam game" while it is looked up.
    func name(_ appID: Int) -> String {
        if let known = names[appID] { return known }
        fetch(appID)
        return "A Steam game"
    }

    private func fetch(_ appID: Int) {
        guard appID > 0, !asked.contains(appID),
              let url = URL(string: "https://store.steampowered.com/api/appdetails?appids=\(appID)&filters=basic&l=english") else { return }
        asked.insert(appID)
        Task { @MainActor in
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let entry = root[String(appID)] as? [String: Any],
                  let info = entry["data"] as? [String: Any],
                  let name = info["name"] as? String, !name.isEmpty else { return }
            names[appID] = name
            UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: names.map { (String($0.key), $0.value) }), forKey: Self.key)
        }
    }
}

extension SteamFriend {
    /// "Playing <game>", "Online" or "Offline", with the game's real name.
    @MainActor var statusText: String {
        if inGame {
            if !gameName.isEmpty { return gameName }
            return SteamOwnedLibrary.shared.game(appID)?.name ?? SteamAppNames.shared.name(appID)
        }
        switch state {
        case 0: return "Offline"
        case 2: return "Busy"
        case 3, 4: return "Away"
        default: return "Online"
        }
    }
}

// MARK: - Chat banner

/// The in-app banner for a new message (SteamInviteBanner shows it when no invite is up).
struct SteamChatBanner: View {
    @ObservedObject private var chat = SteamChatModel.shared
    @ObservedObject private var friends = SteamFriendsModel.shared

    var body: some View {
        if let message = chat.banner {
            Button { chat.open(message.friendID) } label: {
                HStack(spacing: 12) {
                    SteamAvatar(friend: friends.friends[message.friendID] ?? SteamFriend(id: message.friendID, name: friends.name(message.friendID)), size: 38)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(friends.name(message.friendID))
                            .font(.system(size: 14, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                        Text(message.text)
                            .font(.system(size: 13)).foregroundStyle(.white.opacity(0.8)).lineLimit(2)
                    }
                    Spacer(minLength: 6)
                    Button { chat.dismissBanner() } label: {
                        Image(systemName: "xmark").font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white.opacity(0.65)).frame(width: 26, height: 26)
                    }.buttonStyle(.plain).accessibilityLabel("Dismiss")
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .frame(maxWidth: 390)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .shadow(color: .black.opacity(0.35), radius: 16, y: 6)
            }
            .buttonStyle(.plain)
            .environment(\.colorScheme, .dark)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}

// MARK: - Conversation

struct SteamChatView: View {
    let friendID: UInt64
    @ObservedObject private var chat = SteamChatModel.shared
    @ObservedObject private var friends = SteamFriendsModel.shared
    @ObservedObject private var appNames = SteamAppNames.shared
    @Environment(\.verticalSizeClass) private var verticalSize
    @State private var draft = ""
    @FocusState private var composing: Bool

    private var messages: [SteamChatMessage] { chat.conversations[friendID] ?? [] }
    private var friend: SteamFriend { friends.friends[friendID] ?? SteamFriend(id: friendID, name: friends.name(friendID)) }
    private static let mine = Color(red: 0.10, green: 0.56, blue: 1.0)
    private static let theirs = Color(white: 0.17)

    var body: some View {
        ScrollViewReader { scroller in
            ScrollView {
                LazyVStack(spacing: 2) {
                    if messages.isEmpty {
                        emptyState
                    } else {
                        if chat.loadingHistory.contains(friendID) { ProgressView().padding(.vertical, 12) }
                        ForEach(Array(messages.enumerated()), id: \.element.id) { index, message in
                            let previous = index > 0 ? messages[index - 1] : nil
                            let next = index + 1 < messages.count ? messages[index + 1] : nil
                            let newTime = previous == nil || message.time.timeIntervalSince(previous!.time) > 15 * 60
                            if newTime { timeStamp(message.time) }
                            let startsGroup = newTime || previous?.fromMe != message.fromMe
                            let endsGroup = next == nil || next!.fromMe != message.fromMe
                                || next!.time.timeIntervalSince(message.time) > 15 * 60
                            bubble(message, endsGroup: endsGroup)
                                .padding(.top, startsGroup && !newTime ? 8 : 0)
                                .id(message.id)
                        }
                    }
                    if chat.typing[friendID] != nil { typingBubble.id("typing") }
                }
                .padding(.horizontal, 12).padding(.vertical, 12)
                .frame(maxWidth: 760).frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .defaultScrollAnchor(.bottom)
            .onChange(of: messages.last?.id) { _, id in
                guard let id else { return }
                withAnimation(.easeOut(duration: 0.25)) { scroller.scrollTo(id, anchor: .bottom) }
            }
            .onChange(of: chat.typing[friendID] != nil) { _, on in
                if on { withAnimation { scroller.scrollTo("typing", anchor: .bottom) } }
            }
            .onChange(of: composing) { _, on in
                if on, let id = messages.last?.id {
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 300_000_000)
                        withAnimation { scroller.scrollTo(id, anchor: .bottom) }
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { composer }
        .background(Color.black.ignoresSafeArea())
        .navigationTitle(friend.name.isEmpty ? "Chat" : friend.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .principal) { header }
        }
        .task { await chat.opened(friendID) }
        .onDisappear { chat.closed(friendID) }
        .alert("Steam chat", isPresented: Binding(get: { chat.sendError != nil }, set: { if !$0 { chat.sendError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(chat.sendError ?? "") }
        .environment(\.colorScheme, .dark)
    }

    // MARK: Pieces

    /// Avatar, name and status, one line in a short (landscape) bar.
    private var header: some View {
        HStack(spacing: 8) {
            SteamAvatar(friend: friend, size: verticalSize == .compact ? 24 : 32)
            if verticalSize == .compact {
                HStack(spacing: 6) {
                    Text(friend.name).font(.subheadline.weight(.semibold))
                    Text(friend.statusText).font(.caption).foregroundStyle(SteamStatusColor.of(friend))
                }
                .lineLimit(1)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Text(friend.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(friend.statusText).font(.caption2).foregroundStyle(SteamStatusColor.of(friend)).lineLimit(1)
                }
            }
        }
        .frame(maxWidth: 280)
        .accessibilityElement(children: .combine)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            if chat.loadingHistory.contains(friendID) {
                ProgressView().padding(.top, 60)
            } else {
                SteamAvatar(friend: friend, size: 88, showsStatus: true).padding(.top, 40)
                Text(friend.name).font(.title2.weight(.bold))
                Text(friend.statusText).font(.subheadline).foregroundStyle(SteamStatusColor.of(friend))
                Text("No messages yet. Messages you send here show in Steam chat on their PC and phone too.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .frame(maxWidth: 300).padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func timeStamp(_ date: Date) -> some View {
        Text(Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened)
             : date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute()))
            .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity).padding(.top, 14).padding(.bottom, 6)
    }

    private func bubble(_ message: SteamChatMessage, endsGroup: Bool) -> some View {
        HStack(alignment: .bottom, spacing: 6) {
            if message.fromMe {
                Spacer(minLength: 56)
            } else {
                // Their avatar beside the last message of a run, as in Messages.
                Group {
                    if endsGroup { SteamAvatar(friend: friend, size: 28) } else { Color.clear.frame(width: 28, height: 28) }
                }
            }
            VStack(alignment: message.fromMe ? .trailing : .leading, spacing: 3) {
                Text(message.text)
                    .font(.body)
                    .foregroundStyle(.white)
                    .textSelection(.enabled)
                    .padding(.horizontal, 13).padding(.vertical, 8)
                    .background(message.fromMe ? Self.mine : Self.theirs,
                                in: UnevenRoundedRectangle(cornerRadii: corners(fromMe: message.fromMe, tail: endsGroup), style: .continuous))
                    .opacity(message.pending ? 0.6 : 1)
                if message.failed {
                    Button { Task { await chat.retry(message) } } label: {
                        Label("Not delivered. Tap to retry", systemImage: "exclamationmark.circle.fill")
                            .font(.caption2).foregroundStyle(.red)
                    }.buttonStyle(.plain)
                }
            }
            if !message.fromMe { Spacer(minLength: 56) }
        }
        .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity), removal: .opacity))
    }

    /// Rounded all round, with the corner by the sender tightened on a run's last message.
    private func corners(fromMe: Bool, tail: Bool) -> RectangleCornerRadii {
        let big: CGFloat = 19, small: CGFloat = 5
        return fromMe
            ? RectangleCornerRadii(topLeading: big, bottomLeading: big, bottomTrailing: tail ? small : big, topTrailing: big)
            : RectangleCornerRadii(topLeading: big, bottomLeading: tail ? small : big, bottomTrailing: big, topTrailing: big)
    }

    private var typingBubble: some View {
        HStack(alignment: .bottom, spacing: 6) {
            SteamAvatar(friend: friend, size: 28)
            TypingDots()
                .padding(.horizontal, 14).padding(.vertical, 12)
                .background(Self.theirs, in: Capsule())
            Spacer()
        }
        .padding(.top, 8)
        .accessibilityLabel("\(friend.name) is typing")
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Message \(friend.name.isEmpty ? "" : friend.name)", text: $draft, axis: .vertical)
                .lineLimit(1...5)
                .focused($composing)
                .submitLabel(.send)
                .onSubmit(send)
                .padding(.leading, 14).padding(.trailing, 40).padding(.vertical, 8)
                .frame(minHeight: 36)
                .background(Capsule().strokeBorder(Color.white.opacity(0.18)))
                .overlay(alignment: .bottomTrailing) {
                    if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button(action: send) {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(size: 28)).foregroundStyle(.white, Self.mine)
                        }
                        .padding(4)
                        .accessibilityLabel("Send")
                        .transition(.scale.combined(with: .opacity))
                    }
                }
                .animation(.spring(response: 0.25, dampingFraction: 0.8), value: draft.isEmpty)
        }
        .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 8)
        .background(.bar)
    }

    private func send() {
        let text = draft
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        draft = ""
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        Task { await chat.send(text, to: friendID) }
    }
}

/// Three dots pulsing in turn, as a "typing" bubble.
private struct TypingDots: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 0.05)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 4) {
                ForEach(0..<3) { i in
                    let phase = (sin((t * 5) - Double(i) * 0.8) + 1) / 2
                    Circle().fill(Color.white.opacity(0.35 + 0.5 * phase)).frame(width: 7, height: 7)
                        .scaleEffect(0.85 + 0.2 * phase)
                }
            }
        }
    }
}

// MARK: - Notification taps

/// Opens the conversation a tapped Steam chat notification came from. EmuPC had no
/// notification delegate before this; willPresent keeps the old foreground behaviour
/// (nothing shown while the app is open; chat uses its own banner then).
final class SteamChatNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = SteamChatNotifications()

    @MainActor static func install() {
        let center = UNUserNotificationCenter.current()
        if center.delegate == nil { center.delegate = shared }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let raw = response.notification.request.content.userInfo["steamChatFriend"] as? String, let id = UInt64(raw) {
            Task { @MainActor in SteamChatModel.shared.open(id) }
        }
        completionHandler()
    }
}

// MARK: - Library button

/// Steam Friends and chat from the touch library's toolbar, with the unread count.
struct SteamFriendsButton: View {
    @ObservedObject private var chat = SteamChatModel.shared
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "person.2.fill")
                .overlay(alignment: .topTrailing) {
                    if chat.totalUnread > 0 {
                        Text(chat.totalUnread > 99 ? "99+" : "\(chat.totalUnread)")
                            .font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 4).frame(minWidth: 16, minHeight: 16)
                            .background(Color.red, in: Capsule())
                            .offset(x: 10, y: -8)
                    }
                }
        }
        .accessibilityLabel(chat.totalUnread > 0 ? "Steam Friends, \(chat.totalUnread) unread" : "Steam Friends")
    }
}
