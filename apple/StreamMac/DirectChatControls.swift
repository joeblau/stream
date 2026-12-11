import StreamCore
import SwiftUI

/// Destinations › Accounts and Events › a service: start or stop reading one
/// public chat by hand. The account page and the chat sidebar observe the
/// same reader, presets and outbox, so posting, viewer counts and the action
/// history are the Chat Tools sections themselves. Emits form sections.
struct DirectChatControls: View {
    @ObservedObject var manager: StudioDirectChatManager
    @State private var provider = ManagedProvider.youtube
    @State private var eventID = ""

    var body: some View {
        SettingsSection("Public Chat",
                        footer: "Connect the service’s account first. Twitch grants reading, posting, deleting messages, and timeouts and bans as separate optional permissions. Chat from Restream and other services can only be read.") {
            Picker("Service", selection: $provider) {
                Text("YouTube").tag(ManagedProvider.youtube)
                Text("Twitch").tag(ManagedProvider.twitch)
            }
            .accessibilityLabel("Direct public chat")
            if provider == .youtube {
                TextField("Broadcast ID", text: $eventID, prompt: Text("A live broadcast you own"))
                    .autocorrectionDisabled()
                    .accessibilityLabel("Owned live broadcast ID")
            }
            LabeledContent {
                Button("Read Public Chat") { manager.connect(provider, eventID: eventID) }
                    .disabled(provider == .youtube && eventID.isEmpty)
            } label: {
                SettingsRowLabel(title: "\(provider.name) Chat", subtitle: manager.snapshot(provider).state)
            }
            LabeledContent {
                Button("Disconnect") { manager.stop(provider) }
            } label: {
                Text("Stop Reading")
            }
            if let failure = manager.snapshot(provider).failure {
                SettingsNotice(failure)
            }
            if let notice = manager.snapshot(provider).notice {
                SettingsNotice(notice, kind: .info)
            }
            if let date = manager.snapshot(provider).retryUntil, date > Date() {
                SettingsNotice("The service asked Stream to wait until \(date.formatted(date: .omitted, time: .standard)). Nothing is sent again automatically.",
                               kind: .info)
            }
        }
        CommentAccountTools(manager: manager)
    }
}
struct ChatMessageMenu<Actions: View>: ViewModifier {
    let manager: StudioDirectChatManager?
    let message: StudioChatMessage
    @ViewBuilder var actions: () -> Actions

    func body(content: Content) -> some View {
        if let manager {
            content.modifier(DirectChatMessageActions(manager: manager, message: message, actions: actions))
        } else {
            content.contextMenu { actions() }
        }
    }
}

private struct DirectChatMessageActions<Actions: View>: ViewModifier {
    @ObservedObject var manager: StudioDirectChatManager
    let message: StudioChatMessage
    @ViewBuilder var actions: () -> Actions
    @State private var reply = false
    @State private var review: ModerationReview?
    private struct ModerationReview { let kind: DirectChatWriteKind; let target: DirectChatWriteTarget }
    func body(content: Content) -> some View {
        content.contextMenu {
            actions()
            if manager.canReply(message.id) { Button("Reply…") { reply = true } }
            Menu("Moderate…") {
                moderationButton(.delete)
                moderationButton(.timeout)
                moderationButton(.ban)
                if manager.targetForMessage(message.id) == nil { Text("No current direct-provider route. This message is read-only.") }
                Text("Owner/moderator roles are protected. Unban and role changes use the provider's controls.")
            }
        }
        .studioSheet(isPresented: $reply) { DirectChatCompose(manager: manager, presets: manager.presets, reply: message) }
        .confirmationDialog("\(review?.kind.label ?? "Moderate") — \(message.author)?", isPresented: Binding(
            get: { review != nil }, set: { if !$0 { review = nil } }), titleVisibility: .visible) {
            if let action = review {
                Button(action.kind.label, role: .destructive) {
                    manager.moderate(message.id, kind: action.kind, expectedTarget: action.target); review = nil
                }
            }
        } message: {
            Text("Target: \(review?.target.label ?? "Unavailable").\n\nDeletion affects the selected public message. Timeout/ban affects this author in the selected chat and removes their known local messages only after acknowledgement. Take publishes staged comment removal unless Direct Live Editing is enabled.")
        }
    }
    private func moderationButton(_ kind: DirectChatWriteKind) -> some View {
        let reason = manager.moderationAvailabilityError(message.id, kind: kind)
        return Button("\(kind.label)…", role: .destructive) {
            if let target = manager.targetForMessage(message.id) { review = .init(kind: kind, target: target) }
        }.disabled(reason != nil).help(reason ?? "Review the exact author and provider before requesting this action")
    }
}

struct ChatModerationReview: Identifiable {
    let id = UUID()
    let message: StudioChatMessage
    let kind: DirectChatWriteKind
    let target: DirectChatWriteTarget
}

struct DirectChatCompose: View {
    @ObservedObject var manager: StudioDirectChatManager
    @ObservedObject var presets: StudioChatPresetStore
    var reply: StudioChatMessage?
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var selected: Set<ManagedProvider> = []
    @State private var presetID: UUID?
    @State private var presetName = ""
    @State private var review: SendReview?
    private struct SendReview { let text: String; let targets: [DirectChatWriteTarget] }
    private var targets: [DirectChatWriteTarget] {
        if let reply { return manager.targetForMessage(reply.id).map { [$0] } ?? [] }
        return [ManagedProvider.youtube, .twitch].compactMap { selected.contains($0) ? manager.writeTarget($0) : nil }
    }
    private var canReview: Bool {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.utf8.count > 4096 || targets.isEmpty { return false }
        if reply == nil && targets.count != selected.count { return false }
        if let reply, !manager.canReply(reply.id) { return false }
        for target in targets {
            if !manager.canSend(target.provider) || text.count > (target.provider == .youtube ? 200 : 500) { return false }
        }
        return true
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(reply.map { "Reply to \($0.author)" } ?? "Post a public message").font(.headline)
            if let reply { Text(reply.text).font(.caption).lineLimit(3) }
            else {
                Text("Choose each destination explicitly. Only the current owned direct chats are supported.").font(.caption)
                targetToggle(.youtube)
                targetToggle(.twitch)
            }
            TextEditor(text: $text).frame(height: 100)
            Text("\(text.count) characters · YouTube limit 200 · Twitch limit 500 · 4096 UTF-8 bytes maximum").font(.caption)
            presetControls
            Text("Twitch user-token messages may appear in all participating Shared Chat channels. YouTube posts public text without threaded replies. Every target receives one request; receipts report provider acknowledgements independently. Stream never inserts a local echo.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Cancel") { dismiss() }; Spacer()
                Button("Review Send…") { review = .init(text: text, targets: targets) }.disabled(!canReview)
            }
        }.padding(20).frame(width: 480)
        .onChange(of: manager.writeTarget(.youtube)) { _, _ in selected.remove(.youtube) }
        .onChange(of: manager.writeTarget(.twitch)) { _, _ in selected.remove(.twitch) }
        .confirmationDialog("Send this public message?", isPresented: Binding(
            get: { review != nil }, set: { if !$0 { review = nil } }), titleVisibility: .visible) {
            if let draft = review {
                Button("Send to Reviewed Targets") {
                    if let reply, let target = draft.targets.first {
                        manager.send(draft.text, provider: target.provider, replyingTo: reply.id, expectedTarget: target)
                    } else { manager.send(draft.text, to: draft.targets) }
                    review = nil; dismiss()
                }
            }
        } message: {
            Text("\(review?.targets.map(\.label).joined(separator: "\n") ?? "No target")\n\n\(review?.text ?? "")\n\nA changed account or broadcast invalidates this review. Unconfirmed writes are never replayed.")
        }
    }
    private func targetToggle(_ provider: ManagedProvider) -> some View {
        let reason = manager.sendAvailabilityError(provider)
        return VStack(alignment: .leading, spacing: 2) {
            Toggle("\(provider.name) · \(manager.snapshot(provider).target.isEmpty ? "No verified target" : manager.snapshot(provider).target)", isOn: Binding(
                get: { selected.contains(provider) }, set: { if $0 { selected.insert(provider) } else { selected.remove(provider) } }))
                .disabled(reason != nil && !selected.contains(provider))
            if let reason { Text(reason).font(.caption2).foregroundStyle(.secondary) }
        }
    }
    private var presetControls: some View {
        DisclosureGroup("Reusable message presets") {
            VStack(alignment: .leading, spacing: 6) {
                Picker("Preset", selection: $presetID) {
                    Text("New preset").tag(Optional<UUID>.none)
                    ForEach(presets.document.presets) { Text($0.name).tag(Optional($0.id)) }
                }
                .onChange(of: presetID) { _, id in
                    if let preset = presets.document.presets.first(where: { $0.id == id }) { text = preset.text; presetName = preset.name }
                    else { presetName = "" }
                }
                TextField("Preset name", text: $presetName)
                HStack {
                    Button(presetID == nil ? "Save New Preset" : "Update Preset") { _ = presets.save(name: presetName, text: text, replacing: presetID) }
                        .disabled(!presets.writable || presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.isEmpty || text.count > 500 || text.utf8.count > 4096)
                    if let id = presetID { Button("Remove Preset") { presets.remove(id); presetID = nil } }
                }.controlSize(.small)
                if let error = presets.error { Text(error).font(.caption).foregroundStyle(.orange) }
                Text("Only your preset names/text are saved in this project. Targets, receipts and credentials are never saved, and loading a preset never sends it.").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

struct CommentAccountConnections: View {
    @ObservedObject var manager: StudioDirectChatManager
    var body: some View {
        ForEach([ManagedProvider.youtube, .twitch], id: \.self) { provider in
            SettingsLink(provider.name,
                         detail: manager.snapshot(provider).isConnected ? "Connected" : "Not Connected",
                         value: CommentAccountPage.account(provider)) {
                SettingsBrandIcon(service: provider.name)
            }
        }
    }
}

/// Comments › Chat Tools: post a public comment, read each service's viewer
/// count, and review what Stream sent.
struct CommentAccountTools: View {
    @ObservedObject var manager: StudioDirectChatManager
    @State private var compose = false

    var body: some View {
        Section {
            LabeledContent {
                Button("Compose…") { compose = true }
                    .accessibilityLabel("Post a Comment")
                    .studioSheet(isPresented: $compose) {
                        DirectChatCompose(manager: manager, presets: manager.presets)
                    }
            } label: {
                SettingsRowLabel(title: "Post a Comment",
                                 subtitle: "Write a public message and choose the chats it goes to.")
            }
        }
        SettingsSection("Viewers",
                        footer: "Each service reports its own concurrent viewers. Someone watching in two places is counted in both, and Stream doesn't add the counts into one total. A count changes only when you refresh it, and is out of date after 60 seconds. Counts from Restream and other services aren't available.") {
            ForEach([ManagedProvider.youtube, .twitch], id: \.self) { provider in
                ChatToolsViewerRow(manager: manager, provider: provider)
            }
        }
        ChatToolsHistory(manager: manager)
    }
}

/// The broadcast or channel a chat row is about, as the ID its service uses.
private struct ChatTargetLine: View {
    let provider: ManagedProvider
    let target: String

    var body: some View {
        Text((provider == .youtube ? "Broadcast: " : "Channel: ") + target)
            .font(.callout.monospaced())
            .foregroundStyle(.studioSecondary)
            .textSelection(.enabled)
    }
}

/// Chat Tools › Viewers: one service's count, how current it is, and Refresh.
private struct ChatToolsViewerRow: View {
    @ObservedObject var manager: StudioDirectChatManager
    let provider: ManagedProvider

    var body: some View {
        let sample = manager.audience(provider)
        let target = sample.target.isEmpty ? manager.snapshot(provider).target : sample.target
        // Whether a count is current, and when Refresh is allowed again, both
        // depend on the clock, so the row reads them again every few seconds.
        TimelineView(.periodic(from: .now, by: 5)) { context in
            LabeledContent {
                HStack(spacing: 10) {
                    if let count = sample.count {
                        Text(count.formatted())
                            .monospacedDigit()
                            .foregroundStyle(.studioSecondary)
                            .accessibilityLabel("\(count.formatted()) concurrent viewers")
                    }
                    Button(sample.isRefreshing ? "Refreshing…" : "Refresh") { manager.refreshAudience(provider) }
                        .disabled(!manager.canRefreshAudience(provider))
                        .accessibilityLabel(sample.isRefreshing ? "Refreshing \(provider.name) viewers"
                                                                : "Refresh \(provider.name) viewers")
                }
            } label: {
                HStack(spacing: 10) {
                    SettingsBrandIcon(service: provider.name)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(provider.name)
                        Text(status(of: sample, at: context.date))
                            .studioTextStyle(.callout)
                            .foregroundStyle(.studioSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if !target.isEmpty {
                            ChatTargetLine(provider: provider, target: target)
                        }
                    }
                }
            }
        }
        if let failure = sample.failure {
            SettingsNotice(failure)
        }
    }

    /// The sentences under the service's name: how current the count is, or
    /// why there is none, and when Refresh is allowed again.
    private func status(of sample: DirectChatAudience, at date: Date) -> String {
        let checked = sample.observedAt.map { $0.formatted(date: .omitted, time: .standard) }
        var sentences: [String] = []
        if sample.count != nil {
            if sample.isFresh(at: date) {
                sentences.append(checked.map { "Concurrent viewers as of \($0)." } ?? "Concurrent viewers.")
            } else {
                sentences.append(checked.map { "Last known count, from \($0). It is out of date." }
                                 ?? "Last known count. It is out of date.")
            }
        }
        switch sample.availability {
        case .notRequested:
            sentences.append(manager.writeTarget(provider) == nil
                             ? "Connect \(provider.name) comments to read its viewer count."
                             : "Not checked yet.")
        case .available:
            break
        case .unavailable:
            sentences.append("\(provider.name) didn't report a count.")
        case .offline:
            sentences.append("The broadcast is offline.")
        case .failed:
            sentences.append("The last refresh failed.")
        }
        if sample.count == nil, let checked {
            sentences.append("Checked at \(checked).")
        }
        if let until = sample.retryUntil, until > date {
            sentences.append("You can refresh again at \(until.formatted(date: .omitted, time: .standard)).")
        }
        return sentences.joined(separator: " ")
    }
}

/// Chat Tools › Recent Actions: what Stream posted or moderated, and what
/// each service answered.
private struct ChatToolsHistory: View {
    @ObservedObject var manager: StudioDirectChatManager

    var body: some View {
        SettingsSection("Recent Actions",
                        footer: "Stream keeps up to 64 actions in memory until you quit. They aren't restored the next time or included in an export. Stop Waiting only stops Stream from waiting: it can't undo an action the service already received. When an outcome is unknown, check the service before you try again.") {
            if manager.receipts.isEmpty {
                SettingsEmptyRow("No comments or moderation actions have been sent.")
            }
            ForEach(manager.receipts.reversed()) { receipt in
                row(receipt)
                    .accessibilityElement(children: .contain)
            }
            if !manager.receipts.isEmpty {
                HStack {
                    Spacer()
                    Button("Clear Completed") { manager.clearReceipts() }
                        .accessibilityLabel("Clear Completed Receipts")
                }
            }
        }
    }

    /// An action still waiting for its service carries Stop Waiting.
    @ViewBuilder
    private func row(_ receipt: DirectChatWriteReceipt) -> some View {
        if receipt.state.isPending {
            LabeledContent {
                Button("Stop Waiting") { manager.cancelWrite(receiptID: receipt.id) }
            } label: {
                label(receipt)
            }
        } else {
            label(receipt)
        }
    }

    private func label(_ receipt: DirectChatWriteReceipt) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(receipt.provider.name) · \(receipt.kind.label)")
            Text(receipt.summary)
                .studioTextStyle(.callout)
                .foregroundStyle(.studioSecondary)
                .lineLimit(2)
                .textSelection(.enabled)
            if !receipt.target.isEmpty {
                ChatTargetLine(provider: receipt.provider, target: receipt.target)
            }
            SettingsNotice(receipt.state.label, kind: noticeKind(receipt.state))
        }
    }

    private func noticeKind(_ state: DirectChatWriteState) -> SettingsNotice.Kind {
        switch state {
        case .sending: .info
        case .acknowledged: .success
        case .rejected: .error
        case .notSent, .unconfirmed, .stopped: .warning
        }
    }
}

enum CommentAccountPage: Hashable { case account(ManagedProvider), authorization(ManagedProvider) }

/// The "Connected" state at the trailing edge of an account row.
private struct CommentConnectedLabel: View {
    var body: some View {
        Label {
            Text("Connected").foregroundStyle(.studioSecondary)
        } icon: {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        }
    }
}

/// Comments › YouTube or Twitch: the account, whether its comments are being
/// read, and which live broadcast to read when YouTube has more than one.
struct CommentAccountDetail: View {
    let provider: ManagedProvider
    @ObservedObject var manager: StudioDirectChatManager
    @ObservedObject var accounts: ProviderAccountSession
    @Binding var path: NavigationPath
    @State private var broadcastID = ""

    /// What the page offers, in the order the states take precedence.
    private enum Phase {
        case connected, connecting, ready, needsChatAccess, needsAccount
    }

    @ViewBuilder var body: some View {
        let reader = manager.snapshot(provider)
        let account = accounts.snapshot(provider)
        let allowed = account.hasCredential && StudioDirectChatManager.canRead(provider, scopes: account.scopes)
        let phase = currentPhase(reader: reader, allowed: allowed, hasAccount: account.hasCredential)
        let choosesBroadcast = provider == .youtube && reader.state == "Choose a live broadcast"
        SettingsSection(footer: purpose) {
            LabeledContent("Account") {
                HStack(spacing: 10) {
                    Text(accountName(account))
                        .foregroundStyle(.studioSecondary)
                        .lineLimit(1)
                    if phase == .needsAccount {
                        Button("Connect…") { path.append(CommentAccountPage.authorization(provider)) }
                            .accessibilityLabel("Connect Account")
                    }
                }
            }
            if phase != .needsAccount {
                LabeledContent {
                    HStack(spacing: 10) {
                        commentsState(phase, offersConnect: !choosesBroadcast)
                    }
                } label: {
                    SettingsRowLabel(title: "Comments",
                                     subtitle: commentsDetail(phase, reader: reader, allowed: allowed))
                }
            }
            if allowed, !reader.isConnected, let failure = reader.failure {
                SettingsNotice(failure)
            }
        }
        if choosesBroadcast {
            SettingsSection("Live Broadcast",
                            footer: "More than one broadcast is live on this account. Enter the ID of the one whose chat you want. It is part of the broadcast's link.") {
                TextField("Broadcast ID", text: $broadcastID, prompt: Text("Required"))
                    .multilineTextAlignment(.trailing)
                    .autocorrectionDisabled()
                    .accessibilityLabel("Live broadcast ID")
                if phase == .ready {
                    HStack {
                        Spacer()
                        Button("Connect") { connect() }
                            .accessibilityLabel("Connect Comments")
                    }
                }
            }
        }
    }

    private func currentPhase(reader: DirectChatSnapshot, allowed: Bool, hasAccount: Bool) -> Phase {
        if reader.isConnected { return .connected }
        if reader.publicReaderState == "connecting" { return .connecting }
        if allowed { return .ready }
        return hasAccount ? .needsChatAccess : .needsAccount
    }

    private var purpose: String {
        switch provider {
        case .youtube:
            "Connecting your account brings the chat from your live YouTube broadcast into the studio, where you can pin comments over Program."
        case .twitch:
            "Connecting your account brings your Twitch channel's chat into the studio, where you can pin comments over Program."
        default:
            "Connecting your account brings its chat into the studio, where you can pin comments over Program."
        }
    }

    /// Who is connected: the channel's name once the account has been read,
    /// "Connected" before that.
    private func accountName(_ account: ProviderAccountSnapshot) -> String {
        guard account.hasCredential else { return "Not Connected" }
        guard account.channels.count == 1, !account.channels[0].title.isEmpty else { return "Connected" }
        return account.channels[0].title
    }

    /// The state of the comments reader and the one action it offers.
    @ViewBuilder
    private func commentsState(_ phase: Phase, offersConnect: Bool) -> some View {
        switch phase {
        case .connected:
            CommentConnectedLabel()
            Button("Disconnect") { manager.stop(provider) }
        case .connecting:
            ProgressView().controlSize(.small)
            Text("Connecting…").foregroundStyle(.studioSecondary)
            Button("Cancel") { manager.stop(provider) }
        case .ready:
            Text("Not Connected").foregroundStyle(.studioSecondary)
            // While a broadcast has to be chosen, Connect sits under its field.
            if offersConnect {
                Button("Connect") { connect() }
                    .accessibilityLabel("Connect Comments")
            }
        case .needsChatAccess:
            Text("Not Authorized").foregroundStyle(.studioSecondary)
            Button("Authorize…") { path.append(CommentAccountPage.authorization(provider)) }
                .accessibilityLabel("Authorize Chat")
        case .needsAccount:
            EmptyView()
        }
    }

    /// The line under "Comments": what the reader is doing or waiting for.
    /// A failure is shown as its own notice instead.
    private func commentsDetail(_ phase: Phase, reader: DirectChatSnapshot, allowed: Bool) -> String? {
        switch phase {
        case .connected, .needsAccount:
            return nil
        case .needsChatAccess:
            return "This account hasn't given Stream permission to read its chat."
        case .connecting, .ready:
            guard allowed, reader.failure == nil, reader.state != "Offline" else { return nil }
            return reader.state
        }
    }

    private func connect() {
        manager.connect(provider, eventID: provider == .youtube ? broadcastID : "")
    }
}

/// Comments › Restream: the application credentials Restream asks for when
/// Stream signs in with your own Restream application, then the account's
/// state and the action for it.
struct CommentRestreamAccount: View {
    let chat: RestreamChat
    @State private var clientID = ""
    @State private var secret = ""
    /// Shows the credential fields although credentials are saved, so they
    /// can be replaced.
    @State private var editing = false

    private var isSignedOut: Bool {
        switch chat.status {
        case .connected, .connecting: false
        case .needsCredentials, .signedOut, .failed: true
        }
    }

    /// The credential fields are showing: none are saved yet, or the saved
    /// ones are being replaced.
    private var entersCredentials: Bool {
        isSignedOut && !chat.usesAuthorizationService && (!chat.hasCredentials || editing)
    }

    private var hasBothCredentials: Bool {
        !clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        if !chat.usesAuthorizationService {
            if entersCredentials {
                credentialFields
            } else if chat.hasCredentials {
                savedCredentials
            }
        }
        SettingsSection(footer: "Restream brings in comments from every channel it relays.") {
            LabeledContent("Account") {
                HStack(spacing: 10) {
                    accountState
                }
            }
            .onChange(of: isSignedOut) { _, signedOut in
                // What was typed lasts only while signed out.
                if !signedOut {
                    clientID = ""
                    secret = ""
                    editing = false
                }
            }
            if case .failed(let message) = chat.status {
                LabeledContent {
                    Button("Forget Authorization", role: .destructive) { chat.signOut() }
                        .accessibilityLabel("Forget Stored Authorization")
                } label: {
                    SettingsNotice(message)
                }
            }
        }
    }

    private var credentialFields: some View {
        SettingsSection("App Credentials",
                        footer: "Stream signs in to Restream through an application you create in your Restream account. Register the redirect address above for that application and turn on its chat.read permission, then enter its client ID and secret here.") {
            TextField("Client ID", text: $clientID, prompt: Text("Required"))
                .multilineTextAlignment(.trailing)
                .autocorrectionDisabled()
            SecureField("Client Secret", text: $secret, prompt: Text("Required"))
                .multilineTextAlignment(.trailing)
            LabeledContent("Redirect Address") {
                Text(RestreamAPI.redirectURI)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
            }
            if editing {
                HStack {
                    Spacer()
                    Button("Cancel") {
                        secret = ""
                        editing = false
                    }
                }
            }
        }
    }

    private var savedCredentials: some View {
        SettingsSection("App Credentials",
                        footer: isSignedOut
                            ? "The client ID and secret of your Restream application are saved in this Mac's Keychain."
                            : "The client ID and secret of your Restream application are saved in this Mac's Keychain. Sign out to change them.") {
            LabeledContent("Client ID and Secret") {
                HStack(spacing: 10) {
                    Text("Saved").foregroundStyle(.studioSecondary)
                    Button("Change…") { editing = true }
                        .disabled(!isSignedOut)
                        .accessibilityLabel("Change Restream Credentials")
                }
            }
        }
    }

    /// The account's state and the one action it offers.
    @ViewBuilder
    private var accountState: some View {
        switch chat.status {
        case .connected:
            CommentConnectedLabel()
            Button("Sign Out") { chat.signOut() }
        case .connecting:
            ProgressView().controlSize(.small)
            Text("Connecting…").foregroundStyle(.studioSecondary)
            Button("Cancel") { chat.cancelConnection() }
        case .needsCredentials, .signedOut, .failed:
            Text("Not Connected").foregroundStyle(.studioSecondary)
            if entersCredentials {
                // Signing in saves what was entered first.
                Button("Sign In…") {
                    guard chat.savePersonalCredentials(id: clientID, secret: secret) else { return }
                    secret = ""
                    editing = false
                    chat.connect()
                }
                .disabled(!hasBothCredentials)
            } else {
                Button(chat.hasProviderAuthorization ? "Connect" : "Sign In…") { chat.connect() }
            }
        }
    }
}
