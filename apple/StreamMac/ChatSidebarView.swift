import AppKit
import StreamCore
import SwiftUI

private enum ChatFilterScope: Equatable, Hashable {
    case all, starred, queued, alerts, platform(String)

    var label: String {
        switch self {
        case .all: "All"
        case .starred: "Starred"
        case .queued: "Queue"
        case .alerts: "Alerts"
        case .platform(let name): name
        }
    }
}

private struct ChatComposeRequest: Identifiable {
    let id = UUID()
    let reply: StudioChatMessage?
}

/// The chat column: every connected network's public messages as one
/// conversation —
///
///     ┌──────────────────────────────┐
///     │ Chat ●             Connect ⋯ │
///     │ (◉)  Name  📌                │  ← avatar + network badge, name, pin
///     │      ╭──────────────╮        │
///     │      │ message      │        │
///     │      ╰──────────────╯        │
///     │              ╭─────────────╮ │  ← the channel owner's own replies
///     │              │ response    │ │
///     │              ╰─────────────╯ │
///     └──────────────────────────────┘
///
/// The pin beside a name puts that message over Program, in its bottom-right
/// corner, and takes it off again.
struct ChatSidebarView: View {
    @ObservedObject var coordinator: StudioChatCoordinator
    @Environment(\.studioReduceMotion) private var reduceMotion
    @State private var scrollAnchor: String?
    @State private var unreadWhileScrolled = 0
    @State private var showingFilters = false
    @State private var searchText = ""
    @State private var filterScope: ChatFilterScope = .all
    @State private var showingOverlayPopover = false
    @State private var composeRequest: ChatComposeRequest?
    @State private var moderationReview: ChatModerationReview?

    private var isFiltering: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || filterScope != .all
    }

    private var activePlatforms: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for message in coordinator.queue.messages {
            if seen.insert(message.platform).inserted { result.append(message.platform) }
        }
        return result
    }

    private var displayedMessages: [StudioChatMessage] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch filterScope {
        case .all:
            return query.isEmpty ? coordinator.queue.messages : coordinator.queue.filtered(search: query)
        case .starred:
            return coordinator.queue.filtered(search: query, favoritesOnly: true)
        case .queued:
            let queued = coordinator.queue.queue.compactMap { coordinator.queue.message($0) }
            guard !query.isEmpty else { return queued }
            return queued.filter {
                $0.author.localizedCaseInsensitiveContains(query) || $0.text.localizedCaseInsensitiveContains(query)
            }
        case .alerts:
            let base = query.isEmpty ? coordinator.queue.messages : coordinator.queue.filtered(search: query)
            return base.filter { $0.audienceEvent?.supportsAlert == true }
        case .platform(let platform):
            return coordinator.queue.filtered(search: query, platform: platform)
        }
    }

    private var canComposeDirect: Bool {
        guard let direct = coordinator.directChat else { return false }
        return direct.canSend(.youtube) || direct.canSend(.twitch)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            if showingFilters || isFiltering {
                filterBar
            }
            if coordinator.isFeaturedVisibleOnAir, let featured = coordinator.queue.featured {
                onAirCard(featured)
            } else if !coordinator.queue.queue.isEmpty {
                compactQueueBar
            }
            if let error = coordinator.error {
                errorBanner(error)
            }
            Divider()
            messageStream
        }
        .frame(minWidth: 260, idealWidth: 330)
        .onDisappear { coordinator.retainReadingPosition(nil) }
        .studioSheet(item: $composeRequest) { request in
            if let manager = coordinator.directChat {
                DirectChatCompose(manager: manager, presets: manager.presets, reply: request.reply)
            }
        }
        .confirmationDialog(
            "\(moderationReview?.kind.label ?? "Moderate") — \(moderationReview?.message.author ?? "")?",
            isPresented: Binding(get: { moderationReview != nil }, set: { if !$0 { moderationReview = nil } }),
            titleVisibility: .visible
        ) {
            if let action = moderationReview, let manager = coordinator.directChat {
                Button(action.kind.label, role: .destructive) {
                    manager.moderate(action.message.id, kind: action.kind, expectedTarget: action.target)
                    moderationReview = nil
                }
            }
        } message: {
            Text("Target: \(moderationReview?.target.label ?? "Unavailable").\n\nDeletion affects the selected public message. Timeout/ban affects this author in the selected chat and removes their known local messages only after acknowledgement.")
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 8) {
            Text("Chat")
                .studioTextStyle(.headline)
                .accessibilityAddTraits(.isHeader)
            connectionBadge
            Spacer(minLength: 4)
            if !coordinator.isAnyChatConnected && !coordinator.isAnyChatConnecting {
                connectButton("Connect")
                    .help("Connect Restream, YouTube, or Twitch chat in Settings")
            }
            moreMenu
        }
        .padding(.horizontal, 12)
        .frame(height: StudioChromeMetrics.columnHeaderHeight)
    }

    private func connectButton(_ title: LocalizedStringKey) -> some View {
        Button(title) { coordinator.openCommentSettings() }
            .controlSize(.regular)
            .buttonBorderShape(.capsule)
            .modifier(StudioGlassButtonStyle(prominent: false))
    }

    @ViewBuilder
    private var connectionBadge: some View {
        if coordinator.isAnyChatConnected {
            Circle()
                .fill(.green)
                .frame(width: 7, height: 7)
                .help("Chat connected")
                .accessibilityLabel("Chat connected")
        } else if coordinator.isAnyChatConnecting {
            ProgressView()
                .controlSize(.mini)
                .help("Connecting to chat…")
        }
    }

    /// Everything about the conversation that is not a message: search,
    /// posting, where a pinned comment appears, and the chat settings.
    private var moreMenu: some View {
        Menu {
            Button(showingFilters || isFiltering ? "Hide Search and Filters" : "Search and Filter Messages",
                   systemImage: "magnifyingglass") {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                    if showingFilters || isFiltering {
                        showingFilters = false
                        searchText = ""
                        filterScope = .all
                    } else {
                        showingFilters = true
                    }
                }
            }
            if canComposeDirect {
                Button("Post a Message…", systemImage: "square.and.pencil") {
                    composeRequest = ChatComposeRequest(reply: nil)
                }
            }
            Divider()
            Button("Pinned Comment Options…", systemImage: "pin") {
                showingOverlayPopover = true
            }
            Button("Chat Settings…", systemImage: "gearshape") {
                coordinator.openCommentSettings()
            }
        } label: {
            Label("Chat Options", systemImage: isFiltering ? "line.3.horizontal.decrease.circle.fill" : "ellipsis.circle")
        }
        .labelStyle(.iconOnly)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(isFiltering ? Color.accentColor : .secondary)
        .help("Search, post, and pinned comment options")
        .studioPopover(isPresented: $showingOverlayPopover, arrowEdge: .bottom) {
            commentOverlayPopover
        }
    }

    // MARK: - Quick Scene Overlay Popover

    private var commentOverlayPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Pinned Comment")
                    .studioTextStyle(.headline)
                Spacer()
                Text(coordinator.activeSlotTargetLabel)
                    .studioTextStyle(.caption, weight: .medium)
                    .foregroundStyle(.studioSecondary)
            }
            if !coordinator.availableSlots.isEmpty {
                Picker("Target", selection: $coordinator.selectedSlot) {
                    ForEach(coordinator.availableSlots) { slot in
                        let suffix = coordinator.isOverlaySlot(slot.id) ? " (All Scenes)" : " (This Scene)"
                        Text(slot.name + suffix).tag(Optional(slot.id))
                    }
                }
                .labelsHidden()
            }
            HStack(spacing: 8) {
                Button("All-Scenes Overlay") { coordinator.createOverlaySlot() }
                    .controlSize(.small)
                    .help("Create a project overlay that stays visible across scene switches")
                Button("This-Scene Slot") { coordinator.createSceneSlot() }
                    .controlSize(.small)
                    .help("Create a comment layer scoped only to the current scene")
            }
            Divider()
            HStack(spacing: 12) {
                Toggle("Author", isOn: $coordinator.includeAuthor).toggleStyle(.checkbox)
                Toggle("Platform", isOn: $coordinator.includePlatform).toggleStyle(.checkbox)
                Toggle("Avatar", isOn: $coordinator.includeAvatar).toggleStyle(.checkbox)
            }
            .studioTextStyle(.caption)
            Divider()
            HStack {
                Text("Pin a message or drag it onto Program to show it live.")
                    .studioTextStyle(.caption2)
                    .foregroundStyle(.studioSecondary)
                Spacer(minLength: 8)
                Button("Settings…") {
                    showingOverlayPopover = false
                    coordinator.openCommentSettings()
                }
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 300)
    }

    // MARK: - Search & Filter Strip

    private var filterBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.caption)
                TextField("Filter messages…", text: $searchText)
                    .textFieldStyle(.plain)
                    .studioTextStyle(.callout)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: StudioChromeMetrics.controlRadius, style: .continuous))

            ScrollView(.horizontal) {
                HStack(spacing: 5) {
                    filterPill(.all)
                    if !coordinator.queue.favorites.isEmpty || filterScope == .starred {
                        filterPill(.starred, badge: coordinator.queue.favorites.count)
                    }
                    if !coordinator.queue.queue.isEmpty || filterScope == .queued {
                        filterPill(.queued, badge: coordinator.queue.queue.count)
                    }
                    if coordinator.queue.messages.contains(where: { $0.audienceEvent?.supportsAlert == true }) || filterScope == .alerts {
                        filterPill(.alerts)
                    }
                    ForEach(activePlatforms, id: \.self) { platform in
                        filterPill(.platform(platform))
                    }
                }
            }
            .scrollIndicators(.never)
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }

    private func filterPill(_ scope: ChatFilterScope, badge: Int? = nil) -> some View {
        let selected = filterScope == scope
        return Button {
            filterScope = scope
        } label: {
            HStack(spacing: 4) {
                if case .platform(let name) = scope {
                    ChatPlatformIcon(platform: name, size: 11)
                }
                Text(badge.map { "\($0) \(scope.label)" } ?? scope.label)
                    .studioTextStyle(.caption, weight: selected ? .semibold : .regular)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(selected ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.06), in: Capsule())
            .foregroundStyle(selected ? Color.accentColor : .primary)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Pinned On-Air / Queue Card

    private func onAirCard(_ message: StudioChatMessage) -> some View {
        let layout = coordinator.selectedCommentPresentation
        let pageCount = layout?.pages.count ?? 1
        let hasQueue = !coordinator.queue.queue.isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "pin.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.red)
                    .accessibilityHidden(true)
                Text("PINNED")
                    .studioTextStyle(.caption2, weight: .bold)
                    .foregroundStyle(.red)
                Text("· \(coordinator.activeSlotTargetLabel)")
                    .studioTextStyle(.caption2)
                    .foregroundStyle(.studioSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if pageCount > 1 {
                    HStack(spacing: 2) {
                        Button { coordinator.advanceCommentPage(-1) } label: {
                            Image(systemName: "chevron.left")
                        }
                        .disabled(coordinator.selectedCommentPage <= 0)
                        .accessibilityLabel("Previous page")
                        Text("\(coordinator.selectedCommentPage + 1)/\(pageCount)")
                            .studioTextStyle(.caption2, weight: .medium)
                            .monospacedDigit()
                        Button { coordinator.advanceCommentPage(1) } label: {
                            Image(systemName: "chevron.right")
                        }
                        .disabled(coordinator.selectedCommentPage + 1 >= pageCount)
                        .accessibilityLabel("Next page")
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.mini)
                }
                if hasQueue {
                    Button("Next") { coordinator.showNextQueued() }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                        .help("Show the next queued comment")
                }
                Button("Unpin") { coordinator.hide() }
                    .controlSize(.small)
                    .modifier(StudioGlassButtonStyle(prominent: true))
                    .tint(.red)
                    .help("Take this comment off Program")
            }
            HStack(spacing: 6) {
                ChatPlatformIcon(platform: message.platform, size: 12)
                Text(message.author)
                    .studioTextStyle(.caption, weight: .semibold)
                    .lineLimit(1)
                Text(message.text)
                    .studioTextStyle(.caption)
                    .foregroundStyle(.studioSecondary)
                    .lineLimit(2)
            }
        }
        .padding(10)
        .studioInteractiveGlass(in: RoundedRectangle(cornerRadius: StudioChromeMetrics.cardRadius, style: .continuous),
                                tint: Color.red.opacity(0.08))
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }

    private var compactQueueBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "text.line.first.and.arrowtriangle.forward")
                .foregroundStyle(.secondary)
                .font(.caption)
            Text("Queue · \(coordinator.queue.queue.count)")
                .studioTextStyle(.caption, weight: .semibold)
            if let current = coordinator.queue.current {
                Text(current.author)
                    .studioTextStyle(.caption)
                    .foregroundStyle(.studioSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button("Show Next") { coordinator.showNextQueued() }
                .controlSize(.small)
                .modifier(StudioGlassButtonStyle(prominent: true))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .studioInteractiveGlass(in: RoundedRectangle(cornerRadius: StudioChromeMetrics.cardRadius, style: .continuous))
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }

    private func errorBanner(_ error: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.caption)
            Text(error)
                .studioTextStyle(.caption)
                .foregroundStyle(.orange)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button { coordinator.error = nil } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss message")
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    // MARK: - Message Stream

    private var messageStream: some View {
        let messages = displayedMessages
        let featuredID = coordinator.isFeaturedVisibleOnAir ? coordinator.queue.featuredID : nil
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(messages) { message in
                        let emoteImage = message.staticEmote != nil ? coordinator.staticEmoteImage(for: message.id) : nil
                        let eventColor = message.audienceEvent.flatMap { $0 != .text ? audienceColor(coordinator.audienceStyle(for: $0)) : nil }
                        ChatMessageRow(
                            message: message,
                            isPinned: message.id == featuredID,
                            isFavorited: coordinator.queue.favorites.contains(message.id),
                            isQueued: coordinator.queue.isQueued(message.id),
                            staticEmoteImage: emoteImage,
                            audienceTint: eventColor,
                            onTogglePin: { coordinator.toggleShow(message.id) },
                            onFavorite: { coordinator.favorite(message.id) },
                            onToggleQueue: {
                                if coordinator.queue.isQueued(message.id) { coordinator.dequeue(message.id) }
                                else { coordinator.enqueue(message.id) }
                            }
                        )
                        .id(message.id)
                        .contextMenu { rowContextMenu(message) }
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            .defaultScrollAnchor(.bottom)
            .scrollPosition(id: $scrollAnchor, anchor: .bottom)
            .onChange(of: scrollAnchor) { _, id in
                let atBottom = id == nil || id == coordinator.queue.messages.last?.id
                coordinator.retainReadingPosition(atBottom ? nil : id)
                if atBottom && unreadWhileScrolled > 0 { unreadWhileScrolled = 0 }
            }
            .onChange(of: coordinator.queue.messages.last?.id) { previous, latest in
                guard let latest else { return }
                let atBottom = scrollAnchor == nil || scrollAnchor == previous
                if atBottom && !isFiltering {
                    unreadWhileScrolled = 0
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                        proxy.scrollTo(latest, anchor: .bottom)
                    }
                } else if previous != nil {
                    unreadWhileScrolled = min(999, unreadWhileScrolled + 1)
                }
            }
            .overlay(alignment: .bottom) {
                if unreadWhileScrolled > 0, let latest = messages.last?.id {
                    Button {
                        unreadWhileScrolled = 0
                        scrollAnchor = nil
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                            proxy.scrollTo(latest, anchor: .bottom)
                        }
                    } label: {
                        Label("\(unreadWhileScrolled) new", systemImage: "arrow.down")
                            .studioTextStyle(.caption, weight: .semibold)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                    .studioInteractiveGlass(in: Capsule())
                    .padding(.bottom, 10)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .overlay {
                if messages.isEmpty {
                    emptyState
                }
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        VStack(spacing: 8) {
            if isFiltering {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                Text("No matching messages")
                    .studioTextStyle(.callout, weight: .medium)
                Button("Clear Filters") {
                    searchText = ""
                    filterScope = .all
                }
                .controlSize(.small)
            } else if coordinator.isAnyChatConnected {
                Text("Waiting for messages…")
                    .studioTextStyle(.caption)
                    .foregroundStyle(.studioSecondary)
                Text("Pin a message to show it over Program.")
                    .studioTextStyle(.caption2)
                    .foregroundStyle(.studioSecondary)
                    .multilineTextAlignment(.center)
            } else {
                Text("No messages yet")
                    .studioTextStyle(.caption)
                    .foregroundStyle(.studioSecondary)
                connectButton("Connect Chat…")
            }
        }
        .padding(16)
    }

    @ViewBuilder
    private func rowContextMenu(_ message: StudioChatMessage) -> some View {
        let isFeatured = coordinator.isFeaturedVisibleOnAir && coordinator.queue.featuredID == message.id
        Button(isFeatured ? "Unpin from Program" : "Pin to Program") { coordinator.toggleShow(message.id) }
        Button(coordinator.queue.isQueued(message.id) ? "Remove from Queue" : "Add to Queue") {
            if coordinator.queue.isQueued(message.id) { coordinator.dequeue(message.id) }
            else { coordinator.enqueue(message.id) }
        }
        Button(coordinator.queue.favorites.contains(message.id) ? "Remove Star" : "Star") {
            coordinator.favorite(message.id)
        }
        if message.audienceEvent?.supportsAlert == true {
            Divider()
            Button("Stage Alert") { coordinator.stageAudienceAlert(message.id) }
                .disabled(coordinator.audienceAlertError(for: message.id) != nil)
                .help(coordinator.audienceAlertError(for: message.id) ?? "Show this event in the separate alert slot on the program.")
        }
        if let metadata = message.staticEmote {
            Divider()
            Button("Show Emote") { coordinator.showStaticEmote(message.id) }
                .accessibilityLabel("Show Twitch emote \(metadata.label) from \(message.author)")
                .disabled(coordinator.staticEmotePreviewError(for: message.id) != nil)
                .help(coordinator.staticEmotePreviewError(for: message.id) ?? "Display this static emote in native chat.")
            Button("Show Comment + Static Emote") { coordinator.stageStaticEmote(message.id, alert: false) }
                .disabled(coordinator.staticEmoteStagingError(for: message.id, alert: false) != nil)
                .help(coordinator.staticEmoteStagingError(for: message.id, alert: false) ?? "Load the first static emote tile and show it on the program.")
            Button("Stage Alert + Static Emote") { coordinator.stageStaticEmote(message.id, alert: true) }
                .disabled(coordinator.staticEmoteStagingError(for: message.id, alert: true) != nil)
                .help(coordinator.staticEmoteStagingError(for: message.id, alert: true) ?? "Load the first static emote tile and show it on the program.")
        }
        if let manager = coordinator.directChat {
            Divider()
            if manager.canReply(message.id) {
                Button("Reply…") { composeRequest = ChatComposeRequest(reply: message) }
            }
            Menu("Moderate…") {
                moderationMenuButton(.delete, message: message, manager: manager)
                moderationMenuButton(.timeout, message: message, manager: manager)
                moderationMenuButton(.ban, message: message, manager: manager)
                if manager.targetForMessage(message.id) == nil {
                    Text("No current direct-provider route. This message is read-only.")
                }
                Text("Owner/moderator roles are protected. Unban and role changes use the provider's controls.")
            }
        }
    }

    private func moderationMenuButton(_ kind: DirectChatWriteKind, message: StudioChatMessage, manager: StudioDirectChatManager) -> some View {
        let reason = manager.moderationAvailabilityError(message.id, kind: kind)
        return Button("\(kind.label)…", role: .destructive) {
            if let target = manager.targetForMessage(message.id) {
                moderationReview = ChatModerationReview(message: message, kind: kind, target: target)
            }
        }
        .disabled(reason != nil)
        .help(reason ?? "Review the exact author and provider before requesting this action")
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

// MARK: - Message Row

/// One message, laid out like a group conversation: the sender's picture
/// (with the network it came from as a badge), their name with the pin beside
/// it, and the message in a bubble underneath. The channel owner's own
/// messages sit on the right, as replies do.
private struct ChatMessageRow: View, Equatable {
    let message: StudioChatMessage
    let isPinned: Bool
    let isFavorited: Bool
    let isQueued: Bool
    let staticEmoteImage: CGImage?
    let audienceTint: Color?
    let onTogglePin: () -> Void
    let onFavorite: () -> Void
    let onToggleQueue: () -> Void

    @State private var isHovering = false

    nonisolated static func == (lhs: ChatMessageRow, rhs: ChatMessageRow) -> Bool {
        lhs.message == rhs.message
            && lhs.isPinned == rhs.isPinned
            && lhs.isFavorited == rhs.isFavorited
            && lhs.isQueued == rhs.isQueued
            && lhs.staticEmoteImage === rhs.staticEmoteImage
            && lhs.audienceTint == rhs.audienceTint
    }

    /// The channel owner writing in their own chat: a response.
    private var isOutgoing: Bool { message.roles.contains("Owner") }

    private var activityColor: Color {
        switch message.activity {
        case .support: .orange
        case .membership: .green
        case .reaction: .pink
        case .emotes: .purple
        case .text: .secondary
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if isOutgoing {
                Spacer(minLength: 36)
            } else {
                ChatAvatarView(author: message.author, url: message.avatarURL, platform: message.platform)
            }
            VStack(alignment: isOutgoing ? .trailing : .leading, spacing: 4) {
                nameLine
                if let event = message.audienceEvent, event != .text {
                    Label(event.rawValue, systemImage: event.symbol)
                        .studioTextStyle(.caption, weight: .semibold)
                        .foregroundStyle(audienceTint ?? activityColor)
                }
                bubble
            }
            .frame(maxWidth: .infinity, alignment: isOutgoing ? .trailing : .leading)
        }
        .contentShape(Rectangle())
        .onHover { hovering in isHovering = hovering }
        .onTapGesture(count: 2) { onTogglePin() }
        .draggable(message.id)
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: isPinned ? "Unpin from Program" : "Pin to Program") { onTogglePin() }
    }

    /// Name, role, and the pin right beside them; the quieter star / queue
    /// actions appear at the far edge while the pointer is over the row.
    private var nameLine: some View {
        HStack(spacing: 5) {
            if isOutgoing {
                ChatPlatformIcon(platform: message.platform, size: 11)
            }
            // A long name gives way before the badge, pin, or time do.
            Text(message.author)
                .studioTextStyle(.callout, weight: .semibold)
                .lineLimit(1)
                .truncationMode(.tail)
            if let primaryRole = message.roles.first, !isOutgoing {
                Text(primaryRole.uppercased())
                    .font(.system(size: 9, weight: .bold))
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.accentColor.opacity(0.16), in: Capsule())
                    .foregroundStyle(Color.accentColor)
            }
            pinButton
            if !isOutgoing {
                Spacer(minLength: 4)
                accessories
            }
        }
    }

    private var pinButton: some View {
        Button(action: onTogglePin) {
            Image(systemName: isPinned ? "pin.fill" : "pin")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isPinned ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isPinned ? "Unpin from Program" : "Pin over Program, bottom right")
        .accessibilityLabel(isPinned ? "Unpin \(message.author)’s message from Program"
                                     : "Pin \(message.author)’s message to Program")
    }

    @ViewBuilder
    private var accessories: some View {
        if isHovering {
            HStack(spacing: 4) {
                Button(action: onFavorite) {
                    Image(systemName: isFavorited ? "star.fill" : "star")
                        .foregroundStyle(isFavorited ? .yellow : .secondary)
                }
                .buttonStyle(.borderless)
                .help(isFavorited ? "Remove star" : "Star message")

                Button(action: onToggleQueue) {
                    Image(systemName: isQueued ? "text.badge.checkmark" : "text.badge.plus")
                        .foregroundStyle(isQueued ? Color.accentColor : .secondary)
                }
                .buttonStyle(.borderless)
                .help(isQueued ? "Remove from queue" : "Add to queue")
            }
        } else {
            HStack(spacing: 4) {
                if isFavorited {
                    Image(systemName: "star.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.yellow)
                }
                if isQueued {
                    Image(systemName: "text.line.first.and.arrowtriangle.forward")
                        .font(.system(size: 9))
                        .foregroundStyle(Color.accentColor)
                }
                Text(message.timestamp, style: .time)
                    .studioTextStyle(.caption2)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
            }
        }
    }

    /// Stays under half the height of a one-line bubble, where a continuous
    /// corner stops being a clean arc and its outline grows ticks.
    private var bubbleShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
    }

    private var bubbleFill: AnyShapeStyle {
        if isPinned { return AnyShapeStyle(Color.red.opacity(0.22)) }
        if isOutgoing { return AnyShapeStyle(Color.accentColor) }
        return AnyShapeStyle(Color.primary.opacity(isHovering ? 0.14 : 0.1))
    }

    private var bubble: some View {
        HStack(alignment: .top, spacing: 8) {
            if let image = staticEmoteImage, let metadata = message.staticEmote {
                Image(image, scale: 1, label: Text("Static Twitch emote: \(metadata.label)"))
                    .resizable()
                    .scaledToFit()
                    .frame(width: 28, height: 28)
            }
            Text(message.text)
                .studioTextStyle(.body)
                .foregroundStyle(isOutgoing && !isPinned ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(bubbleFill, in: bubbleShape)
        .overlay {
            if isPinned {
                bubbleShape.strokeBorder(Color.red.opacity(0.7), lineWidth: 1).allowsHitTesting(false)
            } else if message.activity != .text {
                bubbleShape.strokeBorder((audienceTint ?? activityColor).opacity(0.7), lineWidth: 1).allowsHitTesting(false)
            }
        }
    }
}

// MARK: - Avatar

/// The sender's public picture, or their initials on a color of their own,
/// with the network the message came from badged on the corner.
private struct ChatAvatarView: View {
    let author: String
    let url: URL?
    let platform: String
    @State private var image: CGImage?

    private static let size: CGFloat = 32

    private var initials: String {
        let letters = author.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).prefix(2).compactMap(\.first)
        return letters.isEmpty ? String(author.prefix(1)).uppercased() : String(letters).uppercased()
    }

    /// A stable hue per author, so a face-less sender is still recognizable.
    private var tint: Color {
        var hash: UInt32 = 5381
        for scalar in author.unicodeScalars { hash = hash &* 33 &+ scalar.value }
        return Color(hue: Double(hash % 360) / 360, saturation: 0.55, brightness: 0.62)
    }

    var body: some View {
        ZStack {
            Circle().fill(tint)
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFill()
            } else {
                Text(initials)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: Self.size, height: Self.size)
        .clipShape(Circle())
        .overlay(alignment: .bottomTrailing) {
            ChatPlatformIcon(platform: platform, size: 11)
                .padding(2.5)
                .background(Color(nsColor: .windowBackgroundColor), in: Circle())
                .offset(x: 4, y: 4)
        }
        .accessibilityHidden(true)
        .task(id: url) {
            image = ChatAvatarCache.shared.cached(url)
            if image == nil, let url { image = await ChatAvatarCache.shared.image(for: url) }
        }
    }
}

/// Pictures for the conversation only. The program's comment chip keeps its
/// own bounded store (`CommentAvatarStore`); filling that from a scrolling
/// chat would evict the picture that is on air.
@MainActor private final class ChatAvatarCache {
    static let shared = ChatAvatarCache()
    private final class Entry { let image: CGImage; init(_ image: CGImage) { self.image = image } }
    private let images = NSCache<NSURL, Entry>()
    private var loads: [URL: Task<CGImage?, Never>] = [:]
    /// Hosts that refused or failed once are not asked again this session.
    private var failed: Set<URL> = []

    private init() {
        // Decoded pictures are at most 256 px square (about 260 KB each).
        images.countLimit = 200
        images.totalCostLimit = 24 * 1_048_576
    }

    func cached(_ url: URL?) -> CGImage? {
        guard let url else { return nil }
        return images.object(forKey: url as NSURL)?.image
    }

    func image(for url: URL) async -> CGImage? {
        if let image = cached(url) { return image }
        guard !failed.contains(url), CommentAvatarLoader.accepts(url) else { return nil }
        if let load = loads[url] { return await load.value }
        let load = Task<CGImage?, Never> { try? await CommentAvatarLoader.load(url) }
        loads[url] = load
        let image = await load.value
        loads[url] = nil
        if let image {
            images.setObject(Entry(image), forKey: url as NSURL, cost: image.bytesPerRow * image.height)
        } else if failed.count < 2_000 {
            failed.insert(url)
        }
        return image
    }
}

private struct ChatPlatformIcon: View {
    let platform: String
    let size: CGFloat

    private var assetName: String? {
        switch platform.lowercased() {
        case "youtube": "DestinationYouTube"
        case "twitch": "DestinationTwitch"
        case "kick": "DestinationKick"
        case "x", "twitter": "DestinationX"
        case "restream": "DestinationRestream"
        default: nil
        }
    }

    var body: some View {
        if let assetName, NSImage(named: assetName) != nil {
            Image(assetName)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        } else {
            Image(systemName: "bubble.left.fill")
                .font(.system(size: max(9, size - 2)))
                .foregroundStyle(.secondary)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }
}

/// Comments › Pinned Comment: the queue of comments to pin, where a pinned
/// comment sits and what it shows, and the cards for audience events.
struct ChatPresentationSettings: View {
    @ObservedObject var coordinator: StudioChatCoordinator

    var body: some View {
        queueSection
        if let error = coordinator.error {
            Section { SettingsNotice(error) }
        }
        queuedCommentsSection
        placementSection
        contentSection
        emoteSection
        alertSection
        cardSection
    }

    // MARK: Queue

    /// The comment Show would pin, the one after it, and what is pinned now.
    @ViewBuilder
    private var queueSection: some View {
        let queue = coordinator.queue
        let pinned = coordinator.isFeaturedVisibleOnAir ? queue.featured : nil
        SettingsSection("Queue",
                        footer: "Showing, replacing and hiding a comment change Program right away.") {
            LabeledContent {
                HStack(spacing: 10) {
                    Text(queue.current?.author ?? "None")
                        .foregroundStyle(.studioSecondary)
                        .lineLimit(1)
                    Button("Previous") { coordinator.advance(-1) }
                    Button("Next") { coordinator.advance(1) }
                }
            } label: {
                SettingsRowLabel(title: "Selected", subtitle: queueSummary)
            }
            SettingsValueRow("Up Next", value: queue.next?.author ?? "None")
            LabeledContent {
                HStack(spacing: 10) {
                    Text(pinned?.author ?? "None")
                        .foregroundStyle(.studioSecondary)
                        .lineLimit(1)
                    Button("Show") { if let current = coordinator.queue.current { coordinator.show(current.id) } }
                        .disabled(queue.current == nil)
                    Button("Hide") { coordinator.hide() }
                }
            } label: {
                SettingsRowLabel(title: "On Program", subtitle: "Show pins the selected comment.")
            }
            if let layout = coordinator.selectedCommentPresentation, !layout.needsLargerBox, layout.pages.count > 1 {
                LabeledContent {
                    HStack(spacing: 10) {
                        Text("\(coordinator.selectedCommentPage + 1) of \(layout.pages.count)")
                            .monospacedDigit()
                            .foregroundStyle(.studioSecondary)
                        Button("Previous") { coordinator.advanceCommentPage(-1) }
                            .accessibilityLabel("Previous Page")
                        Button("Next") { coordinator.advanceCommentPage(1) }
                            .accessibilityLabel("Next Page")
                    }
                } label: {
                    SettingsRowLabel(title: "Page",
                                     subtitle: "A long comment is shown a page at a time. Each page goes to Program as you choose it, and the original message isn't changed.")
                }
            }
        }
    }

    /// How many comments are waiting, under "Selected".
    private var queueSummary: String? {
        let count = coordinator.queue.queue.count
        if count == 0 { return nil }
        return count == 1 ? "1 comment is queued." : "\(count) comments are queued."
    }

    /// Every queued comment: choose the one Show pins, or take one out.
    private var queuedCommentsSection: some View {
        SettingsSection("Queued Comments", footer: "Add comments to the queue from the chat.") {
            if coordinator.queue.queue.isEmpty {
                SettingsEmptyRow("No comments are queued.")
            }
            ForEach(coordinator.queue.queue, id: \.self) { id in
                if let message = coordinator.queue.message(id) {
                    LabeledContent {
                        HStack(spacing: 10) {
                            if coordinator.queue.selectedID == id {
                                Text("Selected").foregroundStyle(.studioSecondary)
                            } else {
                                Button("Select") { coordinator.select(id) }
                                    .accessibilityLabel("Select \(message.author)’s comment")
                            }
                            Button("Remove", role: .destructive) { coordinator.dequeue(id) }
                                .accessibilityLabel("Remove \(message.author)’s comment from the queue")
                        }
                    } label: {
                        SettingsRowLabel(title: message.author,
                                         subtitle: message.text.isEmpty ? nil : message.text)
                            .lineLimit(2)
                    }
                    .contextMenu { Button("Remove from Queue") { coordinator.dequeue(id) } }
                }
            }
        }
    }

    // MARK: The pinned comment

    /// Which slot a pinned comment appears in, and making a new one.
    private var placementSection: some View {
        SettingsSection("Placement",
                        footer: "Automatic uses a slot you already have, or makes one when you show a comment and there is none. You can have up to 16 comment and alert slots in all.") {
            Picker("Comment Slot", selection: $coordinator.selectedSlot) {
                Text("Automatic").tag(Optional<LayerID>.none)
                ForEach(coordinator.availableSlots) { slot in
                    let scope = coordinator.isOverlaySlot(slot.id) ? " · All Scenes" : " · This Scene"
                    Text(slot.name + scope).tag(Optional(slot.id))
                }
            }
            .dropDestination(for: String.self) { values, _ in
                guard values.count == 1, let id = values.first else { return false }
                return coordinator.dropMessage(id)
            }
            if coordinator.selectedCommentPresentation?.needsLargerBox == true {
                SettingsNotice("The comment doesn't fit in this slot. Enlarge the slot to show it.")
            }
            LabeledContent {
                Button("Create") { coordinator.createOverlaySlot() }
                    .accessibilityLabel("Create All-Scenes Overlay")
            } label: {
                SettingsRowLabel(title: "All-Scenes Overlay",
                                 subtitle: "Sits over every scene, so a pinned comment stays in place as you switch scenes.")
            }
            LabeledContent {
                Button("Create") { coordinator.createSceneSlot() }
                    .accessibilityLabel("Create Scene Slot")
            } label: {
                SettingsRowLabel(title: "Scene Slot",
                                 subtitle: "A comment layer in the current scene only.")
            }
        }
    }

    /// What a pinned comment carries besides its text.
    private var contentSection: some View {
        SettingsSection("Show on the Comment",
                        footer: "An avatar is the author's public picture, loaded from supported chat services when the comment is shown. Changes apply to the next comment you show.") {
            Toggle("Author", isOn: $coordinator.includeAuthor)
            Toggle("Platform", isOn: $coordinator.includePlatform)
            Toggle("Avatar", isOn: $coordinator.includeAvatar)
                .help("Load a public avatar from supported provider image servers when showing a comment.")
        }
    }

    // MARK: Emotes and audience events

    /// Twitch emote artwork, shown only when asked for.
    private var emoteSection: some View {
        SettingsSection("Emotes",
                        footer: "Emote artwork appears only when you ask for it. Show Emote displays a message's first supported static emote in the chat, beside its full text. The separate + Static Emote commands put the emote where a comment's picture goes and change Program right away. Stream keeps up to 32 different emotes in memory until you quit, and never drops one that is already on Program.") {
            Toggle(isOn: $coordinator.staticEmotesEnabled) {
                SettingsRowLabel(title: "Static Twitch Emote Tiles",
                                 subtitle: "Turns on the emote commands for Twitch messages in the chat.")
            }
            if coordinator.staticEmoteLoads > 0 {
                SettingsNotice(coordinator.staticEmoteLoads == 1
                                   ? "Loading 1 emote image…"
                                   : "Loading \(coordinator.staticEmoteLoads) emote images…",
                               kind: .info)
            }
        }
    }

    /// Alerts staged from audience events: the switch, the slot they use,
    /// and taking the current one off Program.
    @ViewBuilder
    private var alertSection: some View {
        let blocked = coordinator.audienceStagingError != nil
        SettingsSection("Audience Events",
                        footer: "An event never becomes an alert by itself. Stage Alert on a supported event in the chat puts it on Program right away, and so does Hide. A text-only alert shows the event's public text as written, without working out amounts. Emote artwork needs its own Stage Alert + Static Emote command.") {
            Toggle(isOn: $coordinator.alertPromotionEnabled) {
                SettingsRowLabel(title: "Manual Alert Promotion",
                                 subtitle: "Turns on Stage Alert for supported events in the chat.")
            }
            Picker("Alert Slot", selection: $coordinator.selectedAlertSlot) {
                Text("Choose a Slot").tag(Optional<LayerID>.none)
                ForEach(coordinator.availableAlertSlots) { Text($0.name).tag(Optional($0.id)) }
            }
            if coordinator.selectedAlertPresentation?.needsLargerBox == true {
                SettingsNotice("The alert doesn't fit in this slot. Enlarge the slot to show it.")
            }
            LabeledContent {
                Button("Create") { coordinator.createAlertSlot() }
                    .disabled(blocked || coordinator.alertSlotCreationError != nil)
                    .help(coordinator.alertSlotCreationError ?? "Create a separate staged text card for audience alerts.")
                    .accessibilityLabel("Create Alert Slot")
            } label: {
                SettingsRowLabel(title: "New Alert Slot",
                                 subtitle: "A text card in the staged scene, separate from the comment slot.")
            }
            LabeledContent {
                Button("Hide") { coordinator.hideAudienceAlert() }
                    .disabled(blocked || coordinator.selectedAlertSlot == nil)
                    .accessibilityLabel("Hide Alert")
            } label: {
                SettingsRowLabel(title: "Current Alert",
                                 subtitle: "Hide takes the card in the alert slot off Program.")
            }
            if let layout = coordinator.selectedAlertPresentation, !layout.needsLargerBox, layout.pages.count > 1 {
                LabeledContent("Alert Page") {
                    HStack(spacing: 10) {
                        Text("\(coordinator.selectedAlertPage + 1) of \(layout.pages.count)")
                            .monospacedDigit()
                            .foregroundStyle(.studioSecondary)
                        Button("Previous") { coordinator.advanceAudienceAlertPage(-1) }
                            .accessibilityLabel("Previous Alert Page")
                        Button("Next") { coordinator.advanceAudienceAlertPage(1) }
                            .accessibilityLabel("Next Alert Page")
                    }
                    .disabled(blocked)
                }
            }
            if let reason = coordinator.audienceStagingError {
                SettingsNotice(reason)
            } else if let reason = coordinator.alertSlotCreationError {
                SettingsNotice(reason, kind: .info)
            }
        }
    }

    /// The colors of the card each kind of audience event is shown on.
    private var cardSection: some View {
        SettingsSection("Audience Event Cards",
                        footer: "A palette applies the next time you stage an alert of that type.") {
            ForEach(StudioAudienceEventKind.allCases.filter(\.supportsAlert), id: \.self) { kind in
                Picker(kind.rawValue, selection: Binding(get: { coordinator.audienceStyle(for: kind) },
                                                         set: { coordinator.setAudienceStyle($0, for: kind) })) {
                    ForEach(StudioAudienceEventStyle.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .accessibilityLabel("\(kind.rawValue) card palette")
            }
        }
    }
}
