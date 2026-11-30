import SwiftUI

struct ChatSidebarView: View {
    @ObservedObject var coordinator: StudioChatCoordinator
    @Environment(\.studioReduceMotion) private var reduceMotion
    @State private var scrollAnchor: String?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(coordinator.queue.messages) { message in row(message).id(message.id) }
                }.scrollTargetLayout().padding(10)
            }
            .defaultScrollAnchor(.bottom)
            .scrollPosition(id: $scrollAnchor, anchor: .bottom)
            .onChange(of: scrollAnchor) { _, id in
                coordinator.retainReadingPosition(id == coordinator.queue.messages.last?.id ? nil : id)
            }
            .onChange(of: coordinator.queue.messages.last?.id) { previous, latest in
                guard let latest, scrollAnchor == nil || scrollAnchor == previous else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                    proxy.scrollTo(latest, anchor: .bottom)
                }
            }
            .overlay {
                if coordinator.queue.messages.isEmpty {
                    Text("No messages yet").studioTextStyle(.caption).foregroundStyle(.studioSecondary)
                }
            }
        }
        .frame(minWidth: 260, idealWidth: 330)
        .onDisappear { coordinator.retainReadingPosition(nil) }
    }

    private func activityColor(_ activity: StudioChatActivity) -> Color {
        switch activity {
        case .support: .orange
        case .membership: .green
        case .reaction: .pink
        case .emotes: .purple
        case .text: .secondary
        }
    }
    private func row(_ message: StudioChatMessage) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(message.author).fontWeight(.semibold)
                Spacer()
                Text(message.platform).studioTextStyle(.caption).foregroundStyle(.studioSecondary)
            }
            HStack {
                Text(message.timestamp, style: .time)
                if message.timestampIsReceiptTime { Text("received") }
                Text(message.roles.joined(separator: ", "))
            }.studioTextStyle(.caption2).foregroundStyle(.studioSecondary)
            if let event = message.audienceEvent, event != .text {
                Label(event.rawValue, systemImage: event.symbol)
                    .studioTextStyle(.caption, weight: .semibold)
                    .foregroundStyle(audienceColor(coordinator.audienceStyle(for: event)))
            }
            HStack(alignment: .top, spacing: 8) {
                if let image = coordinator.staticEmoteImage(for: message.id), let metadata = message.staticEmote {
                    Image(image, scale: 1, label: Text("Static Twitch emote: \(metadata.label)"))
                        .resizable().scaledToFit().frame(width: 32, height: 32)
                }
                Text(message.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(8).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        .overlay(alignment: .leading) {
            if message.activity != .text {
                RoundedRectangle(cornerRadius: 2).fill(activityColor(message.activity)).frame(width: 3)
                    .accessibilityHidden(true).allowsHitTesting(false)
            }
        }
        .modifier(ChatMessageMenu(manager: coordinator.directChat, message: message) {
            messageActions(message)
        })
        .draggable(message.id)
        .accessibilityElement(children: .contain)
    }
    @ViewBuilder
    private func messageActions(_ message: StudioChatMessage) -> some View {
        Button(coordinator.queue.favorites.contains(message.id) ? "Unfavorite" : "Favorite") { coordinator.favorite(message.id) }
        Button("Queue") { coordinator.enqueue(message.id) }
        Button("Show") { coordinator.show(message.id) }
        if message.audienceEvent?.supportsAlert == true {
            Button("Stage Alert") { coordinator.stageAudienceAlert(message.id) }
                .disabled(coordinator.audienceAlertError(for: message.id) != nil)
                .help(coordinator.audienceAlertError(for: message.id) ?? "Show this event in the separate alert slot on the program.")
        }
        if let metadata = message.staticEmote {
            Button("Show emote") { coordinator.showStaticEmote(message.id) }
                .controlSize(.small)
                .accessibilityLabel("Show Twitch emote \(metadata.label) from \(message.author)")
                .disabled(coordinator.staticEmotePreviewError(for: message.id) != nil)
                .help(coordinator.staticEmotePreviewError(for: message.id) ?? "Display this static emote in native chat.")
            Button("Stage Comment + Static Emote") { coordinator.stageStaticEmote(message.id, alert: false) }
                .disabled(coordinator.staticEmoteStagingError(for: message.id, alert: false) != nil)
                .help(coordinator.staticEmoteStagingError(for: message.id, alert: false) ?? "Load the first static emote tile and show it on the program.")
            Button("Stage Alert + Static Emote") { coordinator.stageStaticEmote(message.id, alert: true) }
                .disabled(coordinator.staticEmoteStagingError(for: message.id, alert: true) != nil)
                .help(coordinator.staticEmoteStagingError(for: message.id, alert: true) ?? "Load the first static emote tile and show it on the program.")
        }
    }

    private func audienceColor(_ style: StudioAudienceEventStyle) -> Color {
        switch style {
        case .neutral: .primary
        case .gold: .yellow
        case .violet: .purple
        case .teal: .teal
        }
    }
}

struct ChatPresentationSettings: View {
    @ObservedObject var coordinator: StudioChatCoordinator
    @State private var styledKind = StudioAudienceEventKind.superChat

    var body: some View {
        if let manager = coordinator.directChat {
            Section("Direct YouTube / Twitch") { DirectChatControls(manager: manager) }
        }
        Section("Comment Presentation") { queueControls }
        Section { audienceControls }
        if let error = coordinator.error { Text(error).foregroundStyle(.orange) }
    }

    private var audienceControls: some View {
        DisclosureGroup("Audience Events") {
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Enable Manual Static Twitch Emote Tiles", isOn: $coordinator.staticEmotesEnabled)
                    .toggleStyle(.checkbox)
                Text("Show emote displays the first supported static emote in chat beside the complete caption. Separate Stage buttons use the comment artwork area and apply to the program immediately. Up to 32 identities stay in memory for this app run; existing taken tiles are never evicted.")
                    .studioTextStyle(.caption2).foregroundStyle(.studioSecondary)
                if coordinator.staticEmoteLoads > 0 { Text("Loading \(coordinator.staticEmoteLoads) artwork request(s)…").studioTextStyle(.caption) }
                Toggle("Enable Manual Alert Promotion", isOn: $coordinator.alertPromotionEnabled)
                    .toggleStyle(.checkbox)
                Picker("Style event", selection: $styledKind) {
                    ForEach(StudioAudienceEventKind.allCases.filter(\.supportsAlert), id: \.self) { Text($0.rawValue).tag($0) }
                }
                Picker("Card palette", selection: Binding(get: { coordinator.audienceStyle(for: styledKind) },
                    set: { coordinator.setAudienceStyle($0, for: styledKind) })) {
                    ForEach(StudioAudienceEventStyle.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Picker("Staged alert slot", selection: $coordinator.selectedAlertSlot) {
                    Text("Choose a separate alert slot").tag(Optional<LayerID>.none)
                    ForEach(coordinator.availableAlertSlots) { Text($0.name).tag(Optional($0.id)) }
                }
                HStack {
                    Button("Create Alert Slot") { coordinator.createAlertSlot() }
                        .disabled(coordinator.alertSlotCreationError != nil)
                        .help(coordinator.alertSlotCreationError ?? "Create a separate staged text card for audience alerts.")
                    Button("Hide Alert") { coordinator.hideAudienceAlert() }
                        .disabled(coordinator.selectedAlertSlot == nil)
                }.controlSize(.small).disabled(coordinator.audienceStagingError != nil)
                if let layout = coordinator.selectedAlertPresentation {
                    if layout.needsLargerBox { Text("Enlarge this slot to show the alert.").studioTextStyle(.caption).foregroundStyle(.orange) }
                    else if layout.pages.count > 1 {
                        HStack {
                            Button("Previous Alert Page") { coordinator.advanceAudienceAlertPage(-1) }
                            Button("Next Alert Page") { coordinator.advanceAudienceAlertPage(1) }
                            Text("\(coordinator.selectedAlertPage + 1) / \(layout.pages.count)").studioTextStyle(.caption)
                        }.controlSize(.small).disabled(coordinator.audienceStagingError != nil)
                    }
                }
                Text("Event arrival never promotes an alert. Stage Alert on a supported event puts it on the program immediately, and so does Hide. Palettes apply on the next deliberate promotion; text-only Stage Alert preserves public text without inferred amounts. Static artwork needs its separate explicit tile button.")
                    .studioTextStyle(.caption2).foregroundStyle(.studioSecondary)
                if let reason = coordinator.audienceStagingError { Text(reason).studioTextStyle(.caption).foregroundStyle(.orange) }
                else if let reason = coordinator.alertSlotCreationError { Text(reason).studioTextStyle(.caption).foregroundStyle(.studioSecondary) }
            }
        }
    }
    private var queueControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Comment Queue · \(coordinator.queue.queue.count)").studioTextStyle(.caption, weight: .semibold)
            Text("Current: \(coordinator.queue.current?.author ?? "None") · Next: \(coordinator.queue.next?.author ?? "None")")
                .studioTextStyle(.caption).lineLimit(2)
            HStack {
                Button("Previous") { coordinator.advance(-1) }
                Button("Next") { coordinator.advance(1) }
                Button("Show") { if let current = coordinator.queue.current { coordinator.show(current.id) } }
                    .disabled(coordinator.queue.current == nil)
                Button("Hide") { coordinator.hide() }
            }.controlSize(.small)
            Picker("Comment slot", selection: $coordinator.selectedSlot) {
                Text("Choose a slot").tag(Optional<LayerID>.none)
                ForEach(coordinator.availableSlots) { Text($0.name).tag(Optional($0.id)) }
            }
            .dropDestination(for: String.self) { values, _ in
                guard values.count == 1, let id = values.first else { return false }
                return coordinator.dropMessage(id)
            }
            Button("Create Comment Slot") { coordinator.createSlot() }
            if let layout = coordinator.selectedCommentPresentation {
                if layout.needsLargerBox { Text("Enlarge this slot to show the comment.").studioTextStyle(.caption).foregroundStyle(.orange) }
                else if layout.pages.count > 1 {
                    HStack {
                        Button("Previous Page") { coordinator.advanceCommentPage(-1) }
                        Button("Next Page") { coordinator.advanceCommentPage(1) }
                        Text("\(coordinator.selectedCommentPage + 1) / \(layout.pages.count)").studioTextStyle(.caption)
                    }.controlSize(.small)
                    Text("Each page goes to the program as you select it; the original message stays intact.").studioTextStyle(.caption2).foregroundStyle(.studioSecondary)
                }
            }
            HStack {
                Toggle("Author", isOn: $coordinator.includeAuthor).toggleStyle(.checkbox)
                Toggle("Platform", isOn: $coordinator.includePlatform).toggleStyle(.checkbox)
                Toggle("Avatar", isOn: $coordinator.includeAvatar).toggleStyle(.checkbox)
                    .help("Load a public avatar from supported provider image servers when showing a comment.")
            }
            Text("Show, replace and hide apply to the program immediately. Style and resize the slot from Properties in the layer editor.")
                .studioTextStyle(.caption2).foregroundStyle(.studioSecondary)
            if !coordinator.queue.queue.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(coordinator.queue.queue, id: \.self) { id in
                            if let message = coordinator.queue.message(id) {
                                Button(message.author) { coordinator.select(id) }
                                    .modifier(StudioGlassButtonStyle(prominent: false))
                                    .tint(coordinator.queue.selectedID == id ? Color.accentColor : Color.secondary)
                                    .contextMenu { Button("Remove from Queue") { coordinator.dequeue(id) } }
                            }
                        }
                    }
                }
            }
        }
    }
}
