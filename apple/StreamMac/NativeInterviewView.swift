import AppKit
import SwiftUI
import StreamCore

/// Guests › Guest Connection: the room, the guests in it, and the saved guest
/// slots, as one settings page.
struct NativeInterviewView: View {
    @ObservedObject var manager: NativeInterviewManager
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher
    @EnvironmentObject private var sceneStore: SceneStore
    @EnvironmentObject private var previewProgram: PreviewProgramModel
    @State private var serviceURL = ""
    @State private var origin = ""
    @State private var operatorCredential = ""
    @State private var formMessage: String?

    /// The one message that reports a success, so it reads as one.
    private static let inviteCopied = "A private invite link that expires is on the clipboard. Share it only with your guest."

    private var phase: NativeInterviewPhase { manager.state.snapshot.phase }
    /// No room is open: the page offers to create one.
    private var showsCreationForm: Bool { [.idle, .ended, .expired, .failed, .closed].contains(phase) }
    private var showsRoomControls: Bool {
        manager.state.snapshot.room != nil && [.connected, .connecting, .disconnected, .ending].contains(phase)
    }

    var body: some View {
        SettingsForm {
            roomSection
            if showsCreationForm { serviceSection }
            ForEach(manager.state.snapshot.members) { member in guest(member) }
            if phase == .connected && manager.state.snapshot.members.isEmpty {
                SettingsSection("Guest", footer: "A guest who opens the invite link waits in the lobby until you admit them.") {
                    SettingsEmptyRow("No guest has joined yet. Share the invite link to bring one into the lobby.")
                }
            }
            GuestSlotsView(store: sceneStore)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Guest interview controls")
        // Runtime ownership deliberately survives view/window detach. Every
        // callback captures this manager, never a mutable workspace runtime.
    }

    // MARK: - Room

    private var roomSection: some View {
        SettingsSection("Room",
                        footer: "One guest connects at a time, with their camera, screen and audio. The guest's own section shows whether the show's audio and a Program, Secondary or Clean video return are available.") {
            LabeledContent("Status") {
                HStack(spacing: 8) {
                    if manager.state.busy { ProgressView().controlSize(.small) }
                    Text(NativeInterviewViewValues.phase(phase))
                        .foregroundStyle(.studioSecondary)
                }
            }
            if showsRoomControls { roomControls }
            if !showsCreationForm { notices }
        }
    }

    private var serviceSection: some View {
        SettingsSection("Interview Service",
                        footer: "The service URL must start with https://. Leave Allowed Origin empty to use the service URL. The credential is used privately, for this room only. Ending the room stops further use of the credential; requests already under way finish or are canceled on their own.") {
            TextField("Service URL", text: $serviceURL, prompt: Text(verbatim: "https://interviews.example.com"))
                .accessibilityIdentifier("interview.serviceURL")
            TextField("Allowed Origin", text: $origin, prompt: Text("Same as Service URL"))
            SecureField("Operator Credential", text: $operatorCredential, prompt: Text("Required"))
                .accessibilityIdentifier("interview.operatorCredential")
            HStack {
                Spacer()
                Button("Create and Connect Room") { create() }
                    .disabled(manager.state.busy || operatorCredential.isEmpty || serviceURL.isEmpty)
                    .accessibilityIdentifier("interview.create")
            }
            notices
        }
    }

    @ViewBuilder
    private var roomControls: some View {
        let members = manager.state.snapshot.members
        let admitted = members.filter { $0.membership != .waiting }.count
        let waiting = members.filter { $0.membership == .waiting }.count
        let locked = manager.state.snapshot.locked
        let disconnected = phase == .disconnected
        LabeledContent("Guests") {
            Text("\(admitted) of 1 admitted · \(waiting) waiting")
                .foregroundStyle(.studioSecondary)
                .accessibilityIdentifier("interview.capacity")
        }
        LabeledContent {
            Button("Copy Link") { share() }
                .disabled(manager.state.busy || ![.connected, .disconnected].contains(phase))
                .accessibilityLabel("Copy Guest Invite Link")
                .accessibilityIdentifier("interview.share")
        } label: {
            SettingsRowLabel(title: "Guest Invite Link",
                             subtitle: "A private link that expires. Share it only with your guest.")
        }
        LabeledContent {
            commandButton(locked ? "Unlock" : "Lock", .lock(!locked), name: locked ? "Unlock Room" : "Lock Room")
        } label: {
            SettingsRowLabel(title: "Room Lock",
                             subtitle: locked ? "Locked. New guests can't join."
                                              : "Unlocked. A guest with the invite link can join the lobby.")
        }
        LabeledContent {
            if disconnected { commandButton("Rejoin", .rejoin, name: "Rejoin Room") }
            else { commandButton("Disconnect", .disconnect) }
        } label: {
            SettingsRowLabel(title: "Connection",
                             subtitle: disconnected ? "You are disconnected from the room. Stream rejoins only when you ask."
                                                    : "Disconnecting leaves the room without ending it.")
        }
        LabeledContent {
            commandButton("End", .end, name: "End Room", role: .destructive)
                .accessibilityIdentifier("interview.end")
        } label: {
            SettingsRowLabel(title: "End Room",
                             subtitle: "Ends the room and stops further use of its credential. Create a new room to connect again.")
        }
    }

    /// What the room or the last request reported, beside the controls that
    /// caused it.
    @ViewBuilder
    private var notices: some View {
        if let failure = manager.state.failure {
            SettingsNotice(NativeInterviewViewValues.message(failure))
                .accessibilityLabel("Guest connection issue: " + NativeInterviewViewValues.message(failure))
        }
        if let formMessage {
            if formMessage == Self.inviteCopied {
                SettingsNotice(formMessage, kind: .success)
                    .accessibilityLabel(formMessage)
            } else {
                SettingsNotice(formMessage)
            }
        }
    }

    // MARK: - Guests

    @ViewBuilder
    private func guest(_ member: NativeInterviewMember) -> some View {
        if member.membership == .waiting {
            lobbySection(member)
        } else {
            stageSection(member)
            previewSection(member)
            if let context = dispatcher.currentGuestCommandContext(for: member.id) {
                // The rendered controls belong to this exact connection: a
                // reconnect replaces them, with their drafts and any press.
                ForEach([context], id: \.self) { context in
                    NativeGuestLocalControls(dispatcher: dispatcher, context: context,
                        serviceName: member.name,
                        localName: sceneStore.guestSlots.first(where: { $0.id == context.receive.slot })?.localName ?? "")
                    NativeGuestPrivateMessages(manager: manager, dispatcher: dispatcher, context: context)
                    NativeGuestTalkbackView(manager: manager, dispatcher: dispatcher, context: context)
                    if member.publicChat != .unavailable {
                        publicChatSection(member, context: context)
                    }
                }
            }
            returnSection(member)
        }
    }

    /// A guest waiting in the lobby: where they will appear, and admission.
    private func lobbySection(_ member: NativeInterviewMember) -> some View {
        SettingsSection(manager.displayName(for: member.id),
                        footer: "Admitting a guest brings them backstage: connected, but out of Program until you put them On Air. Automatic gives the guest a saved slot that isn't in use.") {
            SettingsValueRow("Status", value: NativeInterviewViewValues.membership(member.membership))
            SettingsValueRow("Media", value: NativeInterviewViewValues.media(member.media))
            Picker("Guest Slot", selection: Binding<UUID?>(
                get: { manager.assignedSlot(for: member.id) },
                set: { slot in if let slot { _ = manager.assignSlot(slot, to: member.id) } })) {
                Text("Automatic").tag(Optional<UUID>.none)
                ForEach(sceneStore.guestSlots) { slot in Text(slot.name).tag(Optional(slot.id)) }
            }
            .accessibilityLabel("Saved Guest Slot")
            LabeledContent {
                commandButton("Admit", .admit(member.id), name: "Admit Backstage")
            } label: {
                SettingsRowLabel(title: "Admit Backstage", subtitle: "Lets the guest out of the lobby and connects their media.")
            }
            removeRow(member)
        }
    }

    /// An admitted guest: where they are, and what they are allowed.
    private func stageSection(_ member: NativeInterviewMember) -> some View {
        let route = manager.state.routes[member.id]
        let monitorAllowed = route?.monitorAllowed == true
        return SettingsSection(manager.displayName(for: member.id)) {
            SettingsValueRow("Status", value: NativeInterviewViewValues.membership(member.membership))
            SettingsValueRow("Media", value: NativeInterviewViewValues.media(member.media))
            if route?.programAllowed == true {
                SettingsNotice("Allowed in Program.", kind: .success)
            }
            LabeledContent {
                HStack(spacing: 8) {
                    commandButton("On Air", .onair(member.id))
                    commandButton("Backstage", .backstage(member.id))
                }
            } label: {
                SettingsRowLabel(title: "Stage",
                                 subtitle: "On Air allows this guest's media in Program. Backstage keeps the guest connected and out of Program.")
            }
            LabeledContent {
                commandButton(monitorAllowed ? "Remove from Monitor" : "Allow in Monitor",
                              .monitor(member.id, !monitorAllowed))
            } label: {
                SettingsRowLabel(title: "Monitor",
                                 subtitle: monitorAllowed ? "You can listen to this guest privately in Monitor."
                                                          : "Lets you listen to this guest privately in Monitor.")
            }
            LabeledContent {
                commandButton(member.screenApproved ? "Revoke" : "Approve",
                              .approveScreen(member.id, !member.screenApproved),
                              name: member.screenApproved ? "Revoke Screen Sharing" : "Approve Screen Sharing")
            } label: {
                SettingsRowLabel(title: "Screen Sharing", subtitle: NativeInterviewViewValues.screen(member))
            }
            LabeledContent {
                commandButton("Reconnect", .restartMedia(member.id), name: "Reconnect Media")
            } label: {
                SettingsRowLabel(title: "Reconnect Media", subtitle: "Restarts this guest's media connection.")
            }
            removeRow(member)
        }
    }

    private func removeRow(_ member: NativeInterviewMember) -> some View {
        LabeledContent {
            commandButton("Remove", .remove(member.id), name: "Remove Guest", role: .destructive)
        } label: {
            SettingsRowLabel(title: "Remove Guest", subtitle: "Takes this guest out of the room.")
        }
    }

    private func previewSection(_ member: NativeInterviewMember) -> some View {
        SettingsSection("Add to Preview",
                        footer: "Adds the guest's camera or screen to the scene in Preview as a full-frame layer. Take publishes the layout. On Air is a separate step that allows the guest's media in Program.") {
            LabeledContent("Camera") {
                addLayerButton("Add", member: member, role: .camera, name: "Add Camera to Preview")
            }
            LabeledContent("Screen") {
                addLayerButton("Add", member: member, role: .screen, name: "Add Screen to Preview")
            }
        }
    }

    private func publicChatSection(_ member: NativeInterviewMember, context: NativeInterviewPeerLease) -> some View {
        let shared = member.publicChat == .sharing
        return SettingsSection("Public Chat",
                               footer: "Shares only new public messages from the studio's shared chat. Long messages may be clipped, and bursts of messages left out. Private messages stay separate, reconnecting stops sharing, and your public overlays don't change.") {
            LabeledContent {
                commandButton(shared ? "Stop Sharing" : "Share", .setPublicChatReturn(context, !shared),
                              name: shared ? "Stop Sharing Public Chat" : "Share Future Public Chat")
            } label: {
                SettingsRowLabel(title: "Share Future Public Chat",
                                 subtitle: shared ? "The guest sees new public messages as they arrive." : "Off.")
            }
            if member.publicChatDropped > 0 {
                SettingsNotice(member.publicChatDropped == 1
                               ? "1 public message was left out because of format, rate or connection limits."
                               : "\(member.publicChatDropped) public messages were left out because of format, rate or connection limits.",
                               kind: .info)
            }
            if member.publicChat == .offUnconfirmed {
                SettingsNotice("Sharing stopped here, but the guest's display hasn't confirmed it. Its feed expires when it stops receiving updates from you.")
            }
        }
    }

    /// What goes back to the guest: the show's audio, and one video feed.
    private func returnSection(_ member: NativeInterviewMember) -> some View {
        let video = returnVideoContext(for: member)
        return SettingsSection("Return to Guest", footer: video == nil ? nil : NativeInterviewViewValues.returnVideoFooter) {
            LabeledContent {
                Text(NativeInterviewViewValues.returnAudio(member.returnAudio))
                    .foregroundStyle(.studioSecondary)
            } label: {
                SettingsRowLabel(title: "Show Audio", subtitle: NativeInterviewViewValues.returnAudioDetail(member.returnAudio))
            }
            if let video {
                returnVideoRows(member, context: video)
            }
        }
    }

    /// The connection video return acts on, when this guest can receive it.
    private func returnVideoContext(for member: NativeInterviewMember) -> NativeInterviewPeerLease? {
        guard let context = manager.currentReadyLease, context.receive.peerID == member.id,
              member.returnVideo != .unavailable else { return nil }
        return context
    }

    @ViewBuilder
    private func returnVideoRows(_ member: NativeInterviewMember, context: NativeInterviewPeerLease) -> some View {
        let enabled = member.returnVideo == .preparing || member.returnVideo == .ready
        LabeledContent("Video Source") {
            Menu(member.returnVideoSource.title) {
                ForEach(NativeInterviewReturnVideoSource.allCases, id: \.self) { source in
                    returnSourceButton(source, member: member, context: context)
                }
            }
            .fixedSize()
        }
        LabeledContent {
            commandButton(enabled ? "Stop" : "Start", .setProgramReturn(context, !enabled),
                          name: enabled ? "Stop Video Return" : "Start \(member.returnVideoSource.title) Video Return")
        } label: {
            SettingsRowLabel(title: "Video Return", subtitle: NativeInterviewViewValues.returnVideo(member))
        }
        if member.returnVideo == .bandwidthLimited {
            SettingsNotice("Video return stopped because the connection couldn't carry fresh video frames. Audio continues. Check the connection, then start video return again.")
        }
        if member.returnVideo == .failed {
            SettingsNotice("Video return stopped or couldn't start. Check the preview and the studio's encoder budget, then try again.")
        }
    }

    /// One choice of the video source menu. The source in use is checked.
    private func returnSourceButton(_ source: NativeInterviewReturnVideoSource, member: NativeInterviewMember,
                                    context: NativeInterviewPeerLease) -> some View {
        let command = StudioCommand.interview(.selectReturnVideoSource(context, source))
        let selected = member.returnVideoSource == source
        return Button {
            dispatcher.execute(command)
        } label: {
            if selected { Label(source.title, systemImage: "checkmark") } else { Text(source.title) }
        }
        .disabled(!dispatcher.canExecute(command) || selected)
        .help(dispatcher.availabilityError(for: command)?.description ?? source.title)
    }

    // MARK: - Actions

    /// A button that runs one room or guest command. `name` is its full name
    /// where the row already says what the short title acts on.
    private func commandButton(_ title: String, _ command: NativeInterviewCommand, name: String? = nil,
                               role: ButtonRole? = nil) -> some View {
        Button(title, role: role) { dispatcher.execute(.interview(command)) }
            .disabled(!dispatcher.canExecute(.interview(command)))
            .help(dispatcher.availabilityError(for: .interview(command))?.description ?? name ?? title)
            .accessibilityLabel(name ?? title)
    }
    private func addLayerButton(_ title: String, member: NativeInterviewMember, role: GuestSourceRole,
                                name: String) -> some View {
        let slot = manager.state.routes[member.id]?.slot
        let source = NativeInterviewViewValues.source(sceneStore.sources, slot: slot, role: role)
        return Button(title) {
            guard let source, var scene = previewProgram.stagedScene else { return }
            scene.layers.append(.init(name: source.name, sourceID: source.id, payload: source.payload, transform: .fullscreen))
            dispatcher.execute(.updateScene(scene))
        }
        .disabled(source == nil || member.media != .ready)
        .accessibilityLabel(name)
    }
    private func create() {
        do {
            guard let url = URL(string: serviceURL), let allowed = URL(string: origin.isEmpty ? serviceURL : origin) else {
                throw NativeInterviewError.configuration
            }
            let configuration = try NativeInterviewConfiguration(serviceURL: url, allowedOrigin: allowed)
            let secret = try NativeInterviewSecret(operatorCredential)
            operatorCredential = ""; formMessage = nil
            Task { [manager] in
                do { try await manager.create(configuration: configuration, credential: secret) }
                catch { formMessage = NativeInterviewViewValues.message((error as? NativeInterviewError) ?? .transport) }
            }
        } catch { formMessage = NativeInterviewViewValues.message((error as? NativeInterviewError) ?? .configuration) }
    }
    private func share() {
        formMessage = nil
        Task { [manager] in
            do {
                let url = try await manager.inviteForSharing()
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(url.absoluteString, forType: .string)
                formMessage = Self.inviteCopied
            } catch { formMessage = NativeInterviewViewValues.message((error as? NativeInterviewError) ?? .transport) }
        }
    }
}

/// The rendered controls retain their exact connection, rather than looking
/// up a replacement while processing an old button or text-field callback.
private struct NativeGuestLocalControls: View {
    @ObservedObject var dispatcher: StudioCommandDispatcher
    let context: NativeInterviewPeerLease
    let serviceName: String
    @State private var name: String

    init(dispatcher: StudioCommandDispatcher, context: NativeInterviewPeerLease,
         serviceName: String, localName: String) {
        self.dispatcher = dispatcher; self.context = context; self.serviceName = serviceName
        _name = State(initialValue: localName)
    }
    private var channel: AudioChannelID { AudioMixEngine.guestChannelID(for: context.receive) }
    var body: some View {
        let muted = dispatcher.state.mixer.channelMutes[channel.label] == true
        let soloed = dispatcher.state.mixer.soloedChannels.contains(channel.label)
        SettingsSection("Audio",
                        footer: "Mute uses this guest's saved mixer channel. Solo plays only this guest in your private Monitor, once the guest is allowed there. It doesn't allow the guest in Monitor or in Program.") {
            LabeledContent {
                button(muted ? "Unmute" : "Mute", .setMuted(context, !muted))
            } label: {
                SettingsRowLabel(title: "Mixer Channel", subtitle: muted ? "Muted." : "On.")
            }
            LabeledContent {
                button(soloed ? "Clear Monitor Solo" : "Solo in Monitor", .setSolo(context, !soloed))
            } label: {
                SettingsRowLabel(title: "Monitor Solo", subtitle: soloed ? "Soloed in Monitor." : "Off.")
            }
        }
        SettingsSection("Local Name",
                        footer: "A local name labels this guest in your project and its overlays. It isn't sent to the guest service.") {
            SettingsValueRow("Guest's Own Name", value: serviceName)
            TextField("Local Name", text: $name, prompt: Text(verbatim: serviceName))
            HStack {
                Spacer()
                Button("Use Guest Name") {
                    if dispatcher.execute(.interview(.rename(context, ""))).error == nil { name = "" }
                }.disabled(!dispatcher.canExecute(.interview(.rename(context, ""))))
                button("Save Local Name", .rename(context, name))
            }
        }
    }
    private func button(_ title: String, _ action: NativeInterviewCommand) -> some View {
        Button(title) { dispatcher.execute(.interview(action)) }
            .disabled(!dispatcher.canExecute(.interview(action)))
            .help(dispatcher.availabilityError(for: .interview(action))?.description ?? title)
    }
}

/// Private conversation contents never enter the shared command snapshot.
private struct NativeGuestPrivateMessages: View {
    @ObservedObject var manager: NativeInterviewManager
    @ObservedObject var dispatcher: StudioCommandDispatcher
    let context: NativeInterviewPeerLease
    @State private var draft = ""
    var body: some View {
        SettingsSection("Private Messages",
                        footer: "Messages stay in this connection and are cleared when the guest reconnects or the room ends. “Guest received” means the guest's browser accepted the message; without that receipt, delivery is unknown. Nothing is sent again automatically.") {
            if manager.privateMessages.isEmpty {
                SettingsEmptyRow("No private messages yet.")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(manager.privateMessages) { message in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(message.fromGuest ? "Guest" : "You")
                                    .studioTextStyle(.caption)
                                    .foregroundStyle(.studioSecondary)
                                Text(message.text).textSelection(.enabled)
                                if !message.fromGuest {
                                    Text(receipt(message.delivery))
                                        .studioTextStyle(.caption)
                                        .foregroundStyle(.studioSecondary)
                                }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 150)
            }
            TextField("Message", text: $draft, prompt: Text("Message this guest privately"), axis: .vertical)
                .lineLimit(1...3)
                .accessibilityLabel("Message this guest privately")
                .onChange(of: manager.privateMessageConnectionOpen(context: context)) { _, open in
                    if !open { draft = "" }
                }
            HStack {
                Spacer()
                Button("Send") {
                    let command = StudioCommand.interview(.sendPrivateMessage(context, draft))
                    if dispatcher.execute(command).error == nil { draft = "" }
                }.disabled(!dispatcher.canExecute(.interview(.sendPrivateMessage(context, draft))))
                    .accessibilityLabel("Send Private Message")
            }
        }
    }
    private func receipt(_ state: NativeInterviewPrivateDelivery) -> String {
        switch state { case .pending: return "Waiting for guest receipt"; case .received: return "Guest received"; case .unknown: return "Delivery unknown" }
    }
}

private enum NativeInterviewViewValues {
    /// Constraints of video return that hold whatever its state.
    static let returnVideoFooter = "Video return uses one encoder while it is on. Secondary needs a secondary layout in Program. Clean leaves out project overlays and live annotations and keeps scene layers. Sending more than one composition at a time needs qualified hardware. Quality follows the guest's measured connection, and Stream can't confirm that the video plays for the guest."

    nonisolated static func source(_ sources: [SourceDefinition], slot: UUID?, role: GuestSourceRole) -> SourceDefinition? {
        guard let slot else { return nil }
        return sources.first { source in
            guard case .guest(let payload) = source.payload else { return false }
            return payload.slotID == slot && payload.role == role
        }
    }
    nonisolated static func phase(_ phase: NativeInterviewPhase) -> String {
        switch phase {
        case .idle: return "No Room"
        case .creating: return "Creating Room…"
        case .connecting: return "Connecting…"
        case .connected: return "Connected"
        case .disconnected: return "Disconnected"
        case .ending: return "Ending Room…"
        case .ended: return "Room Ended"
        case .expired: return "Room Expired"
        case .failed: return "Failed"
        case .closed: return "Closed"
        }
    }
    nonisolated static func membership(_ membership: NativeInterviewMembership) -> String {
        switch membership {
        case .waiting: return "In the Lobby"
        case .backstage: return "Backstage"
        case .onair: return "On Air"
        }
    }
    nonisolated static func media(_ state: NativeInterviewMediaState) -> String {
        switch state {
        case .unavailable: return "Unavailable"
        case .preparing: return "Preparing…"
        case .negotiating: return "Connecting…"
        case .ready: return "Connected"
        case .failed: return "Connection Failed"
        }
    }
    nonisolated static func screen(_ member: NativeInterviewMember) -> String {
        let approval = member.screenApproved ? "Approved." : "The guest's screen needs your approval."
        return member.screenSharing ? approval + " The guest is sharing their screen now." : approval
    }
    nonisolated static func returnAudio(_ state: NativeInterviewReturnAudioState) -> String {
        switch state {
        case .ready: return "On"
        case .preparing: return "Preparing…"
        case .unavailable, .failed: return "Unavailable"
        }
    }
    nonisolated static func returnAudioDetail(_ state: NativeInterviewReturnAudioState) -> String {
        switch state {
        case .ready: return "The guest hears the show's public audio, without their own voice."
        case .preparing: return "Start the preview to supply the show's audio mix."
        case .unavailable, .failed: return "The show's public audio can't reach the guest right now."
        }
    }
    nonisolated static func returnVideo(_ member: NativeInterviewMember) -> String {
        let source = member.returnVideoSource.title
        switch member.returnVideo {
        case .ready:
            let profile = member.returnVideoProfile
            return "Sending \(source) video, up to \(profile.width) × \(profile.height) at \(profile.framesPerSecond) fps and \(profile.maximumBitrate / 1000) kbps."
        case .preparing:
            return "Preparing \(source) video."
        default:
            return "Off."
        }
    }
    nonisolated static func message(_ error: NativeInterviewError) -> String {
        switch error {
        case .configuration: return "Enter the service URL, starting with https://, and its allowed origin."
        case .authorization: return "Interview authorization was refused. Check the credential and current room."
        case .expired: return "This room or media credential expired. Create a new room or deliberately reconnect media."
        case .unavailable: return "The media relay is unavailable or not configured. Guest media cannot connect."
        case .uncertainMutation: return "The request may have reached the service. It will not be replayed automatically."
        case .busy, .capacity: return "The single guest connection or previous preparation is still occupied. Wait and try again."
        case .rateLimited: return "The service rate limit was reached. Wait before trying again."
        case .timeout: return "The connection timed out. Reconnecting requires a new deliberate action."
        case .changed, .cancelled, .closed: return "The room or guest changed; the previous action was retired."
        case .malformed: return "The service or guest returned an invalid response."
        case .transport: return "The service connection failed. Rejoin or retry deliberately."
        }
    }
}
