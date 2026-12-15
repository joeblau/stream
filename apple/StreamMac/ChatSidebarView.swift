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

private enum ChatProviderSeverity: Int, Comparable {
    case offline, waiting, connected, connecting, warning, error

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

private struct ChatProviderStatus: Identifiable, Equatable {
    let provider: ManagedProvider
    let isConnected: Bool
    let severity: ChatProviderSeverity
    let statusLabel: String
    let detail: String?
    let target: String?
    let showsInlineBanner: Bool
    let isDismissible: Bool
    let signature: String

    var id: ManagedProvider { provider }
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
/// The pin beside a name puts that message over Program, in its bottom-left
/// corner, and takes it off again.
struct ChatSidebarView: View {
    @ObservedObject var coordinator: StudioChatCoordinator
    @Environment(\.openURL) private var openURL
    @Environment(\.studioReduceMotion) private var reduceMotion
    @State private var scrollAnchor: String?
    @State private var unreadWhileScrolled = 0
    @State private var showingFilters = false
    @State private var searchText = ""
    @State private var filterScope: ChatFilterScope = .all
    @State private var alertEventFilter: StudioAudienceEventKind?
    @State private var showingOverlayPopover = false
    @State private var showingConnectionsPopover = false
    @State private var dismissedStatusSignatures: Set<String> = []
    @State private var dismissedReceiptIDs: Set<UUID> = []
    @State private var observedPendingReceiptIDs: Set<UUID> = []
    @State private var clockTick: Date = .distantPast
    @State private var composeRequest: ChatComposeRequest?
    @State private var moderationReview: ChatModerationReview?
    @FocusState private var searchToggleFocused: Bool

    private static let routineDirectChatNotices: Set<String> = [
        "YouTube REST polling follows the provider interval; limited recent history and quota apply.",
        "Own-channel public EventSub chat. A lost session may leave an unrecoverable message gap.",
        "Provider acknowledged the action. Sends appear only when delivered by the public reader."
    ]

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

    private var audienceEventCounts: [StudioAudienceEventKind: Int] {
        var counts: [StudioAudienceEventKind: Int] = [:]
        for message in coordinator.queue.messages {
            if let event = message.audienceEvent, event.supportsAlert {
                counts[event, default: 0] += 1
            }
        }
        return counts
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
            if let eventKind = alertEventFilter {
                return coordinator.queue.filtered(search: query, audienceEvent: eventKind)
            }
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

    private var pendingReceiptIDs: [UUID] {
        coordinator.directChat?.receipts.filter(\.state.isPending).map(\.id) ?? []
    }

    private var activeReceipts: [DirectChatWriteReceipt] {
        guard let manager = coordinator.directChat else { return [] }
        let all = manager.receipts
        guard !all.isEmpty else { return [] }
        let latestBatchID = all.last?.batchID
        return all.filter { receipt in
            if receipt.state.isPending { return true }
            guard !dismissedReceiptIDs.contains(receipt.id) else { return false }
            return receipt.batchID == latestBatchID || observedPendingReceiptIDs.contains(receipt.id)
        }
    }

    private func needsFreshnessClock(at now: Date, viewerItems: [StudioChatCoordinator.DestinationViewerSummary]) -> Bool {
        if let direct = coordinator.directChat {
            for provider in [ManagedProvider.youtube, .twitch] {
                if let retry = direct.snapshot(provider).retryUntil, retry > now { return true }
                if let retry = direct.audience(provider).retryUntil, retry > now { return true }
            }
        }
        return viewerItems.contains { item in
            if item.state == .fresh { return true }
            if let retry = item.retryUntil, retry > now { return true }
            return false
        }
    }

    var body: some View {
        let _ = clockTick
        let now = Date()
        let receipts = activeReceipts
        let coveredWriteFailureProviders = Set(receipts.compactMap { receipt -> ManagedProvider? in
            switch receipt.state {
            case .rejected, .unconfirmed: receipt.provider
            case .sending, .acknowledged, .notSent, .stopped: nil
            }
        })
        let statuses = providerStatuses(at: now, coveredWriteFailureProviders: coveredWriteFailureProviders)
        let primary = statuses.max { $0.severity < $1.severity }
        let viewerItems = coordinator.viewerSummaries(at: now)
        let inlineNotices = statuses.filter { $0.showsInlineBanner && !dismissedStatusSignatures.contains($0.signature) }
        let runClock = needsFreshnessClock(at: now, viewerItems: viewerItems)
        VStack(alignment: .leading, spacing: 0) {
            headerBar(statuses: statuses)
            if !viewerItems.isEmpty {
                viewerCountsStrip(viewerItems, at: now)
            }
            if !inlineNotices.isEmpty {
                providerStatusStrip(inlineNotices)
            }
            if showingFilters || isFiltering {
                filterBar
            }
            if coordinator.isFeaturedVisibleOnAir, let featured = coordinator.queue.featured {
                onAirCard(featured)
            } else if !coordinator.queue.queue.isEmpty {
                compactQueueBar
            }
            if !receipts.isEmpty, let manager = coordinator.directChat {
                deliveryReceiptCard(receipts, manager: manager)
            }
            if let error = coordinator.error {
                errorBanner(error)
            }
            Divider()
            messageStream(waitingDetail: primary?.severity == .waiting ? primary?.detail : nil)
        }
        .frame(maxWidth: .infinity)
        .background {
            if runClock {
                TimelineView(.periodic(from: .now, by: 5)) { context in
                    Color.clear
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .onChange(of: context.date) { _, date in
                            clockTick = date
                        }
                }
            }
        }
        .onChange(of: pendingReceiptIDs, initial: true) { _, ids in
            for id in ids { observedPendingReceiptIDs.insert(id) }
            if let existing = coordinator.directChat.map({ Set($0.receipts.map(\.id)) }) {
                observedPendingReceiptIDs.formIntersection(existing)
                dismissedReceiptIDs.formIntersection(existing)
            }
        }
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

    // MARK: - Header, Provider Status & Viewer Counts

    private func headerBar(statuses: [ChatProviderStatus]) -> some View {
        HStack(spacing: 8) {
            Text("Chat")
                .studioTextStyle(.headline)
                .accessibilityAddTraits(.isHeader)
            connectionBadge(statuses: statuses)
            Spacer(minLength: 4)
            if !coordinator.isAnyChatConnected && !coordinator.isAnyChatConnecting {
                connectButton("Connect")
                    .help("Connect Restream, YouTube, or Twitch chat in Settings")
            }
            searchFilterToggleButton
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
    private func connectionBadge(statuses: [ChatProviderStatus]) -> some View {
        let connectedCount = statuses.filter { $0.isConnected && $0.severity != .waiting }.count
        if let primary = statuses.max(by: { $0.severity < $1.severity }), primary.severity != .offline {
            Button {
                showingConnectionsPopover = true
            } label: {
                HStack(spacing: 4) {
                    switch primary.severity {
                    case .error:
                        providerSeverityIcon(.error)
                        Text(connectedCount > 0 ? "\(connectedCount) · Failed" : "Failed")
                            .studioTextStyle(.caption2, weight: .semibold)
                    case .warning:
                        providerSeverityIcon(.warning)
                        ViewThatFits(in: .horizontal) {
                            Text(connectedCount > 0 ? "\(connectedCount) · Notice" : shortHeaderStatus(primary.statusLabel))
                                .fixedSize()
                            Text("Notice")
                        }
                        .studioTextStyle(.caption2, weight: .semibold)
                    case .connecting:
                        providerSeverityIcon(.connecting)
                        Text(connectedCount > 0 ? "\(connectedCount) · Connecting" : "Connecting")
                            .studioTextStyle(.caption2, weight: .medium)
                            .foregroundStyle(.studioSecondary)
                    case .waiting:
                        Text("Waiting")
                            .studioTextStyle(.caption2, weight: .semibold)
                    case .connected:
                        Image(systemName: "checkmark.circle.fill")
                            .studioTextStyle(.caption2)
                            .foregroundStyle(.green)
                            .accessibilityHidden(true)
                        Text(connectedCount == 1 ? "Live" : "\(connectedCount) Live")
                            .studioTextStyle(.caption2, weight: .semibold)
                            .foregroundStyle(.studioSecondary)
                    case .offline:
                        EmptyView()
                    }
                }
                .lineLimit(1)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(badgeBackground(for: primary.severity), in: Capsule())
            }
            .buttonStyle(.plain)
            .help(connectionSummaryHelp(statuses))
            .accessibilityLabel(connectionSummaryAccessibility(statuses))
            .studioPopover(isPresented: $showingConnectionsPopover, arrowEdge: .bottom) {
                connectionsPopover(statuses)
            }
        }
    }

    private func badgeBackground(for severity: ChatProviderSeverity) -> Color {
        switch severity {
        case .error: Color.red.opacity(0.16)
        case .warning: Color.orange.opacity(0.16)
        default: Color.primary.opacity(0.07)
        }
    }

    private func shortHeaderStatus(_ label: String) -> String {
        switch label {
        case "Rate limited": "Limited"
        case "Reconnecting": "Reconnecting"
        case "Choose a live broadcast", "No live broadcast": "Setup"
        default: "Notice"
        }
    }

    private func connectionSummaryHelp(_ statuses: [ChatProviderStatus]) -> String {
        let active = statuses.filter { $0.severity != .offline }
        let summary = active.map { "\($0.provider.name): \($0.statusLabel)" }.joined(separator: " · ")
        return summary.isEmpty ? "View per-provider chat connection status" : "\(summary) — click for details"
    }

    private func connectionSummaryAccessibility(_ statuses: [ChatProviderStatus]) -> String {
        let active = statuses.filter { $0.severity != .offline }
        let summary = active.map { "\($0.provider.name) \($0.statusLabel)" }.joined(separator: ", ")
        return "Chat connections: \(summary)"
    }

    private func connectionsPopover(_ statuses: [ChatProviderStatus]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Chat Connections")
                    .studioTextStyle(.headline)
                Spacer()
                Button("Settings…") {
                    showingConnectionsPopover = false
                    coordinator.openCommentSettings()
                }
                .controlSize(.small)
            }
            Divider()
            ForEach(statuses) { item in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        ChatPlatformIcon(platform: item.provider.name, size: 13)
                        Text(item.provider.name)
                            .studioTextStyle(.callout, weight: .semibold)
                        Spacer(minLength: 6)
                        providerSeverityIcon(item.severity)
                        Text(item.statusLabel)
                            .studioTextStyle(.caption, weight: .medium)
                            .foregroundStyle(.studioSecondary)
                    }
                    if let target = item.target {
                        Text(target)
                            .studioTextStyle(.caption2)
                            .foregroundStyle(.studioSecondary)
                            .textSelection(.enabled)
                    }
                    if let detail = item.detail, !detail.isEmpty {
                        Text(detail)
                            .studioTextStyle(.caption)
                            .foregroundStyle(item.severity >= .warning ? AnyShapeStyle(.primary) : AnyShapeStyle(.studioSecondary))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(14)
        .frame(width: 310)
    }

    @ViewBuilder
    private func providerSeverityIcon(_ severity: ChatProviderSeverity) -> some View {
        switch severity {
        case .error:
            Image(systemName: "xmark.octagon.fill")
                .studioTextStyle(.caption)
                .foregroundStyle(.red)
                .accessibilityHidden(true)
        case .warning:
            Image(systemName: "exclamationmark.triangle.fill")
                .studioTextStyle(.caption)
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
        case .connecting:
            ProgressView()
                .controlSize(.mini)
                .accessibilityHidden(true)
        case .waiting:
            Image(systemName: "clock")
                .studioTextStyle(.caption)
                .foregroundStyle(.studioSecondary)
                .accessibilityHidden(true)
        case .connected:
            Image(systemName: "checkmark.circle.fill")
                .studioTextStyle(.caption)
                .foregroundStyle(.green)
                .accessibilityHidden(true)
        case .offline:
            Image(systemName: "slash.circle")
                .studioTextStyle(.caption)
                .foregroundStyle(.studioSecondary)
                .accessibilityHidden(true)
        }
    }

    private func providerStatusStrip(_ items: [ChatProviderStatus]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(items) { item in
                let tint: Color? = switch item.severity {
                case .error: Color.red.opacity(0.10)
                case .warning: Color.orange.opacity(0.09)
                default: nil
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        providerSeverityIcon(item.severity)
                        ChatPlatformIcon(platform: item.provider.name, size: 11)
                        Text("\(item.provider.name) · \(item.statusLabel)")
                            .studioTextStyle(.caption, weight: .semibold)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if item.provider == .restream && item.isConnected && item.severity == .warning {
                            Button {
                                openURL(URL(string: "https://app.restream.io")!)
                            } label: {
                                Image(systemName: "arrow.up.right.square")
                            }
                            .buttonStyle(.plain)
                            .help("Open the Restream dashboard")
                            .accessibilityLabel("Open Restream dashboard")
                        } else if item.severity >= .warning {
                            Button("Settings…") { coordinator.openCommentSettings() }
                                .controlSize(.mini)
                                .buttonStyle(.bordered)
                                .accessibilityLabel("Open chat settings for \(item.provider.name)")
                        }
                        if item.isDismissible {
                            Button {
                                dismissedStatusSignatures.insert(item.signature)
                            } label: {
                                Image(systemName: "xmark")
                                    .studioTextStyle(.caption2)
                                    .foregroundStyle(.studioSecondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Dismiss \(item.provider.name) status notice")
                        }
                    }
                    if let detail = item.detail, !detail.isEmpty {
                        Text(detail)
                            .studioTextStyle(.caption)
                            .foregroundStyle(.studioSecondary)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .studioInteractiveGlass(in: RoundedRectangle(cornerRadius: StudioChromeMetrics.cardRadius, style: .continuous),
                                        tint: tint)
                .accessibilityElement(children: .contain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    private func providerStatuses(at date: Date, coveredWriteFailureProviders: Set<ManagedProvider>) -> [ChatProviderStatus] {
        [
            restreamProviderStatus(),
            directProviderStatus(.youtube, at: date, coveredWriteFailureProviders: coveredWriteFailureProviders),
            directProviderStatus(.twitch, at: date, coveredWriteFailureProviders: coveredWriteFailureProviders)
        ]
    }

    private func restreamProviderStatus() -> ChatProviderStatus {
        switch coordinator.restream.status {
        case .connected:
            let channels = coordinator.restreamChannels
            if let detail = channels.warning {
                return ChatProviderStatus(
                    provider: .restream,
                    isConnected: true,
                    severity: .warning,
                    statusLabel: "Chat issue",
                    detail: detail,
                    target: channels.waitingDetail,
                    showsInlineBanner: true,
                    isDismissible: true,
                    signature: "restream|relay-error|\(detail)"
                )
            }
            return ChatProviderStatus(
                provider: .restream,
                isConnected: true,
                severity: channels.allWaiting ? .waiting : .connected,
                statusLabel: channels.allWaiting ? "Waiting for live chat" : "Connected",
                detail: channels.waitingDetail,
                target: nil,
                showsInlineBanner: false,
                isDismissible: false,
                signature: "restream|connected"
            )
        case .connecting:
            return ChatProviderStatus(
                provider: .restream,
                isConnected: false,
                severity: .connecting,
                statusLabel: "Connecting",
                detail: "Connecting to Restream chat…",
                target: nil,
                showsInlineBanner: true,
                isDismissible: false,
                signature: "restream|connecting"
            )
        case .failed(let message):
            return ChatProviderStatus(
                provider: .restream,
                isConnected: false,
                severity: .error,
                statusLabel: "Failed",
                detail: message,
                target: nil,
                showsInlineBanner: true,
                isDismissible: true,
                signature: "restream|failed|\(message)"
            )
        case .signedOut, .needsCredentials:
            return ChatProviderStatus(
                provider: .restream,
                isConnected: false,
                severity: .offline,
                statusLabel: "Offline",
                detail: nil,
                target: nil,
                showsInlineBanner: false,
                isDismissible: false,
                signature: "restream|offline"
            )
        }
    }

    private func directProviderStatus(_ provider: ManagedProvider, at date: Date, coveredWriteFailureProviders: Set<ManagedProvider>) -> ChatProviderStatus {
        guard let snap = coordinator.directChat?.snapshot(provider) else {
            return ChatProviderStatus(
                provider: provider,
                isConnected: false,
                severity: .offline,
                statusLabel: "Offline",
                detail: nil,
                target: nil,
                showsInlineBanner: false,
                isDismissible: false,
                signature: "\(provider.rawValue)|offline"
            )
        }
        let target: String? = snap.target.isEmpty ? nil : (provider == .youtube ? "Broadcast: \(snap.target)" : "Channel: \(snap.target)")
        let cooldownActive = snap.retryUntil.map { $0 > date } == true
        let cooldownNote = cooldownActive ? snap.retryUntil.map { "Cooldown until \($0.formatted(date: .omitted, time: .standard))." } : nil
        let degradedNotice = snap.notice.flatMap { Self.routineDirectChatNotices.contains($0) ? nil : $0 }

        if snap.state == "Failed" {
            let detail = [snap.failure, cooldownNote, degradedNotice].compactMap { $0 }.joined(separator: " ")
            let resolved = detail.isEmpty ? "Connection failed. Check account authorization in Settings." : detail
            return ChatProviderStatus(
                provider: provider,
                isConnected: false,
                severity: .error,
                statusLabel: "Failed",
                detail: resolved,
                target: target,
                showsInlineBanner: true,
                isDismissible: true,
                signature: "\(provider.rawValue)|failed|\(resolved)"
            )
        }

        if snap.isConnected {
            if let failure = snap.failure {
                let detail = [failure, cooldownNote].compactMap { $0 }.joined(separator: " ")
                let coveredByReceipt = !cooldownActive && coveredWriteFailureProviders.contains(provider)
                return ChatProviderStatus(
                    provider: provider,
                    isConnected: true,
                    severity: .warning,
                    statusLabel: cooldownActive ? "Rate limited" : "Action issue",
                    detail: detail,
                    target: target,
                    showsInlineBanner: !coveredByReceipt,
                    isDismissible: !cooldownActive,
                    signature: "\(provider.rawValue)|connected-failure|\(detail)"
                )
            }
            if cooldownActive {
                let detail = [cooldownNote, degradedNotice].compactMap { $0 }.joined(separator: " ")
                return ChatProviderStatus(
                    provider: provider,
                    isConnected: true,
                    severity: .warning,
                    statusLabel: "Rate limited",
                    detail: detail,
                    target: target,
                    showsInlineBanner: true,
                    isDismissible: false,
                    signature: "\(provider.rawValue)|connected-cooldown|\(detail)"
                )
            }
            if let degradedNotice {
                return ChatProviderStatus(
                    provider: provider,
                    isConnected: true,
                    severity: .warning,
                    statusLabel: "Notice",
                    detail: degradedNotice,
                    target: target,
                    showsInlineBanner: true,
                    isDismissible: true,
                    signature: "\(provider.rawValue)|connected-notice|\(degradedNotice)"
                )
            }
            return ChatProviderStatus(
                provider: provider,
                isConnected: true,
                severity: .connected,
                statusLabel: "Connected",
                detail: snap.notice,
                target: target,
                showsInlineBanner: false,
                isDismissible: false,
                signature: "\(provider.rawValue)|connected"
            )
        }

        if snap.state.hasPrefix("Rate limited;") {
            let detail = [cooldownNote, snap.notice].compactMap { $0 }.joined(separator: " ")
            return ChatProviderStatus(
                provider: provider,
                isConnected: false,
                severity: .warning,
                statusLabel: "Rate limited",
                detail: detail.isEmpty ? snap.state : detail,
                target: target,
                showsInlineBanner: true,
                isDismissible: false,
                signature: "\(provider.rawValue)|rate-limited|\(detail)"
            )
        }

        if snap.state == "Reconnecting" {
            let detail = snap.notice ?? "Connection interrupted. Attempting to reconnect…"
            return ChatProviderStatus(
                provider: provider,
                isConnected: false,
                severity: .warning,
                statusLabel: "Reconnecting",
                detail: detail,
                target: target,
                showsInlineBanner: true,
                isDismissible: false,
                signature: "\(provider.rawValue)|reconnecting|\(detail)"
            )
        }

        if snap.publicReaderState == "connecting" {
            return ChatProviderStatus(
                provider: provider,
                isConnected: false,
                severity: .connecting,
                statusLabel: "Connecting",
                detail: snap.state,
                target: target,
                showsInlineBanner: true,
                isDismissible: false,
                signature: "\(provider.rawValue)|connecting|\(snap.state)"
            )
        }

        if snap.state != "Offline" {
            let fallback: String = switch snap.state {
            case "Choose a live broadcast": "More than one YouTube broadcast is live. Choose a broadcast in Chat Settings."
            case "No live broadcast": "No active YouTube live broadcast was found on this account."
            case "Chat ended": "The live chat session ended."
            default: snap.state
            }
            let detail = [snap.failure, fallback].compactMap { $0 }.joined(separator: " ")
            return ChatProviderStatus(
                provider: provider,
                isConnected: false,
                severity: .warning,
                statusLabel: snap.state,
                detail: detail,
                target: target,
                showsInlineBanner: true,
                isDismissible: true,
                signature: "\(provider.rawValue)|state|\(snap.state)|\(detail)"
            )
        }

        if snap.failure != nil || cooldownActive {
            let detail = [snap.failure, cooldownNote].compactMap { $0 }.joined(separator: " ")
            return ChatProviderStatus(
                provider: provider,
                isConnected: false,
                severity: snap.failure != nil ? .error : .warning,
                statusLabel: snap.failure != nil ? "Failed" : "Rate limited",
                detail: detail,
                target: target,
                showsInlineBanner: true,
                isDismissible: snap.failure != nil && !cooldownActive,
                signature: "\(provider.rawValue)|offline-issue|\(detail)"
            )
        }

        return ChatProviderStatus(
            provider: provider,
            isConnected: false,
            severity: .offline,
            statusLabel: "Offline",
            detail: nil,
            target: target,
            showsInlineBanner: false,
            isDismissible: false,
            signature: "\(provider.rawValue)|offline"
        )
    }

    // MARK: - Per-Destination Viewer Count Pills

    private func viewerCountsStrip(_ items: [StudioChatCoordinator.DestinationViewerSummary], at date: Date) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(items) { item in
                    viewerCountPill(item, at: date)
                }
            }
        }
        .scrollIndicators(.never)
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    private func viewerCountPill(_ item: StudioChatCoordinator.DestinationViewerSummary, at date: Date) -> some View {
        let canManuallyRefresh = coordinator.directChat?.writeTarget(item.provider) != nil
        return HStack(spacing: 5) {
            ChatPlatformIcon(platform: item.provider.name, size: 11)
            Text(item.provider.name)
                .studioTextStyle(.caption, weight: .semibold)
                .foregroundStyle(.primary)
                .lineLimit(1)
            viewerReadout(item)
            if canManuallyRefresh {
                Button {
                    coordinator.directChat?.refreshAudience(item.provider)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .studioTextStyle(.caption2, weight: .semibold)
                        .foregroundStyle(item.canRefresh ? AnyShapeStyle(.primary) : AnyShapeStyle(.studioSecondary))
                }
                .buttonStyle(.plain)
                .disabled(!item.canRefresh)
                .accessibilityLabel("Refresh \(item.provider.name) viewer count")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.06), in: Capsule())
        .overlay(Capsule().strokeBorder(viewerPillBorder(item.state), lineWidth: 0.75))
        .help(viewerHelpText(item, at: date))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func viewerReadout(_ item: StudioChatCoordinator.DestinationViewerSummary) -> some View {
        switch item.state {
        case .fresh:
            if let count = item.count {
                HStack(spacing: 3) {
                    Image(systemName: "eye.fill")
                        .studioTextStyle(.caption2)
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                    Text(count.formatted())
                        .studioTextStyle(.caption, weight: .semibold)
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(item.provider.name): \(count.formatted()) concurrent viewers, current")
            }
        case .stale:
            HStack(spacing: 3) {
                Image(systemName: "clock.badge.exclamationmark")
                    .studioTextStyle(.caption2)
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                if let count = item.count {
                    Text("\(count.formatted()) · Stale")
                        .studioTextStyle(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.studioSecondary)
                } else {
                    Text("Expired")
                        .studioTextStyle(.caption)
                        .foregroundStyle(.studioSecondary)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(item.count.map { "\(item.provider.name): \($0.formatted()) viewers, out of date" }
                                ?? "\(item.provider.name): viewer count expired")
        case .clockChanged:
            HStack(spacing: 3) {
                Image(systemName: "clock.badge.exclamationmark")
                    .studioTextStyle(.caption2)
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text("Clock changed")
                    .studioTextStyle(.caption)
                    .foregroundStyle(.studioSecondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(item.provider.name): viewer count invalidated by system clock change")
        case .unavailable:
            HStack(spacing: 3) {
                Image(systemName: "eye.slash")
                    .studioTextStyle(.caption2)
                    .foregroundStyle(.studioSecondary)
                    .accessibilityHidden(true)
                Text("Unavailable")
                    .studioTextStyle(.caption)
                    .foregroundStyle(.studioSecondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(item.provider.name): viewer count unavailable")
        case .offline:
            HStack(spacing: 3) {
                Image(systemName: "slash.circle")
                    .studioTextStyle(.caption2)
                    .foregroundStyle(.studioSecondary)
                    .accessibilityHidden(true)
                Text("Offline")
                    .studioTextStyle(.caption)
                    .foregroundStyle(.studioSecondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(item.provider.name): broadcast offline")
        case .failed:
            HStack(spacing: 3) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .studioTextStyle(.caption2)
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text("Failed")
                    .studioTextStyle(.caption)
                    .foregroundStyle(.studioSecondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(item.provider.name): viewer count refresh failed")
        case .refreshing:
            HStack(spacing: 3) {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityHidden(true)
                Text("Refreshing…")
                    .studioTextStyle(.caption)
                    .foregroundStyle(.studioSecondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Refreshing \(item.provider.name) viewer count")
        case .notChecked:
            HStack(spacing: 3) {
                Image(systemName: "eye")
                    .studioTextStyle(.caption2)
                    .foregroundStyle(.studioSecondary)
                    .accessibilityHidden(true)
                Text("Not checked")
                    .studioTextStyle(.caption)
                    .foregroundStyle(.studioSecondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(item.provider.name): viewer count not checked yet")
        }
    }

    private func viewerPillBorder(_ state: StudioChatCoordinator.DestinationViewerSummary.State) -> Color {
        switch state {
        case .stale, .clockChanged, .failed: Color.orange.opacity(0.45)
        case .fresh: Color.green.opacity(0.35)
        default: Color.primary.opacity(0.12)
        }
    }

    private func viewerHelpText(_ item: StudioChatCoordinator.DestinationViewerSummary, at date: Date) -> String {
        let checked = item.observedAt.map { $0.formatted(date: .omitted, time: .standard) }
        var parts: [String] = []
        switch item.state {
        case .fresh:
            if let count = item.count {
                parts.append("\(item.provider.name): \(count.formatted()) concurrent viewers\(checked.map { " as of \($0)" } ?? "").")
            }
        case .stale:
            if let count = item.count {
                parts.append("\(item.provider.name): last known count \(count.formatted())\(checked.map { " from \($0)" } ?? ""). Out of date.")
            } else {
                parts.append("\(item.provider.name): viewer reading\(checked.map { " from \($0)" } ?? "") expired.")
            }
        case .clockChanged:
            parts.append("\(item.provider.name): previous reading invalidated after system clock change.")
        case .unavailable:
            parts.append("\(item.provider.name) did not report a viewer count\(checked.map { " at \($0)" } ?? "").")
        case .offline:
            parts.append("\(item.provider.name) broadcast is offline\(checked.map { " as of \($0)" } ?? "").")
        case .failed(let reason):
            parts.append("\(item.provider.name) viewer refresh failed: \(reason)")
            if let count = item.count {
                parts.append("Last known count: \(count.formatted())\(checked.map { " at \($0)" } ?? "").")
            }
        case .refreshing:
            parts.append("Refreshing \(item.provider.name) concurrent viewers…")
        case .notChecked:
            parts.append("\(item.provider.name) viewer count has not been checked yet. Click refresh to read it.")
        }
        if let retryUntil = item.retryUntil, retryUntil > date {
            parts.append("Refresh available again at \(retryUntil.formatted(date: .omitted, time: .standard)).")
        }
        parts.append("Each service reports its own count; counts are never summed across services.")
        return parts.joined(separator: " ")
    }

    private func toggleSearchFilters() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
            if showingFilters || isFiltering {
                showingFilters = false
                searchText = ""
                filterScope = .all
                alertEventFilter = nil
            } else {
                showingFilters = true
            }
        }
    }

    private var searchFilterToggleButton: some View {
        let active = showingFilters || isFiltering
        return Button(action: toggleSearchFilters) {
            Image(systemName: "magnifyingglass")
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($searchToggleFocused)
        .focusEffectDisabled(true)
        .studioKeyboardFocusRing(isFocused: searchToggleFocused, cornerRadius: 6)
        .foregroundStyle(active ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.studioSecondary))
        .accessibilityLabel(active ? "Hide Search and Filters" : "Search and Filter Messages")
        .accessibilityValue(active ? "Shown" : "Hidden")
        .help(active ? "Hide search and filters" : "Search and filter messages")
    }

    /// Everything about the conversation that is not a message: search,
    /// posting, where a pinned comment appears, and the chat settings.
    private var moreMenu: some View {
        Menu {
            Button(showingFilters || isFiltering ? "Hide Search and Filters" : "Search and Filter Messages",
                   systemImage: "magnifyingglass",
                   action: toggleSearchFilters)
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
        .foregroundStyle(isFiltering ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.studioSecondary))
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
        let eventCounts = audienceEventCounts
        let totalAlertCount = eventCounts.values.reduce(0, +)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.studioSecondary)
                    .studioTextStyle(.caption)
                    .accessibilityHidden(true)
                TextField("Filter messages…", text: $searchText)
                    .textFieldStyle(.plain)
                    .studioTextStyle(.callout)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.studioSecondary)
                            .studioTextStyle(.caption)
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
                    filterPill(.alerts, badge: totalAlertCount > 0 ? totalAlertCount : nil)
                    ForEach(activePlatforms, id: \.self) { platform in
                        filterPill(.platform(platform))
                    }
                }
            }
            .scrollIndicators(.never)

            if filterScope == .alerts {
                ScrollView(.horizontal) {
                    HStack(spacing: 5) {
                        alertEventSubFilterPill(nil, label: "All Alerts", symbol: "bell",
                                                badge: totalAlertCount > 0 ? totalAlertCount : nil)
                        ForEach(StudioAudienceEventKind.alertKinds, id: \.self) { kind in
                            let count = eventCounts[kind] ?? 0
                            alertEventSubFilterPill(kind, label: kind.rawValue, symbol: kind.symbol,
                                                    badge: count > 0 ? count : nil)
                        }
                    }
                }
                .scrollIndicators(.never)
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }

    private func filterPill(_ scope: ChatFilterScope, badge: Int? = nil) -> some View {
        let selected = filterScope == scope
        return Button {
            filterScope = scope
            if scope != .alerts { alertEventFilter = nil }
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
            .foregroundStyle(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func alertEventSubFilterPill(_ kind: StudioAudienceEventKind?, label: String, symbol: String, badge: Int?) -> some View {
        let selected = alertEventFilter == kind
        let iconStyle: AnyShapeStyle = if selected {
            AnyShapeStyle(Color.accentColor)
        } else if let kind {
            AnyShapeStyle(audienceColor(coordinator.audienceStyle(for: kind)))
        } else {
            AnyShapeStyle(.studioSecondary)
        }
        return Button {
            alertEventFilter = kind
        } label: {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .studioTextStyle(.caption2)
                    .foregroundStyle(iconStyle)
                    .accessibilityHidden(true)
                Text(badge.map { "\($0) \(label)" } ?? label)
                    .studioTextStyle(.caption, weight: selected ? .semibold : .regular)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(selected ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.05), in: Capsule())
            .foregroundStyle(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - Pinned On-Air / Queue Card

    private func onAirCard(_ message: StudioChatMessage) -> some View {
        let layout = coordinator.selectedCommentPresentation
        let pageCount = layout?.pages.count ?? 1
        let hasQueue = !coordinator.queue.queue.isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "pin.fill")
                    .studioTextStyle(.caption2, weight: .bold)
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
                .foregroundStyle(.studioSecondary)
                .studioTextStyle(.caption)
                .accessibilityHidden(true)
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

    // MARK: - Inline Delivery Receipts

    private func deliveryReceiptCard(_ receipts: [DirectChatWriteReceipt], manager: StudioDirectChatManager) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(receipts) { receipt in
                deliveryReceiptRow(receipt, manager: manager)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .studioInteractiveGlass(in: RoundedRectangle(cornerRadius: StudioChromeMetrics.cardRadius, style: .continuous),
                                tint: receiptCardTint(receipts))
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    private func deliveryReceiptRow(_ receipt: DirectChatWriteReceipt, manager: StudioDirectChatManager) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                receiptStateIcon(receipt.state)
                ChatPlatformIcon(platform: receipt.provider.name, size: 11)
                Text("\(receipt.provider.name) · \(receipt.kind.label)")
                    .studioTextStyle(.caption, weight: .semibold)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if receipt.state.isPending {
                    Button("Stop Waiting") {
                        manager.cancelWrite(receiptID: receipt.id)
                    }
                    .controlSize(.mini)
                    .buttonStyle(.bordered)
                    .help("Stops waiting locally; cannot undo an action the provider already received.")
                    .accessibilityLabel("Stop waiting for \(receipt.provider.name) \(receipt.kind.label)")
                } else {
                    Button {
                        dismissedReceiptIDs.insert(receipt.id)
                        observedPendingReceiptIDs.remove(receipt.id)
                    } label: {
                        Image(systemName: "xmark")
                            .studioTextStyle(.caption2)
                            .foregroundStyle(.studioSecondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss \(receipt.provider.name) delivery status")
                }
            }
            if (receipt.kind == .post || receipt.kind == .reply), !receipt.summary.isEmpty {
                Text(receipt.summary)
                    .studioTextStyle(.caption2)
                    .foregroundStyle(.studioSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Text(receipt.state.label)
                .studioTextStyle(.caption)
                .foregroundStyle(receiptStateIsWarningOrError(receipt.state) ? AnyShapeStyle(.primary) : AnyShapeStyle(.studioSecondary))
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func receiptStateIcon(_ state: DirectChatWriteState) -> some View {
        switch state {
        case .sending:
            ProgressView()
                .controlSize(.mini)
                .accessibilityHidden(true)
        case .acknowledged:
            Image(systemName: "checkmark.circle.fill")
                .studioTextStyle(.caption)
                .foregroundStyle(.green)
                .accessibilityHidden(true)
        case .rejected:
            Image(systemName: "xmark.octagon.fill")
                .studioTextStyle(.caption)
                .foregroundStyle(.red)
                .accessibilityHidden(true)
        case .notSent, .unconfirmed, .stopped:
            Image(systemName: "exclamationmark.triangle.fill")
                .studioTextStyle(.caption)
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
        }
    }

    private func receiptStateIsWarningOrError(_ state: DirectChatWriteState) -> Bool {
        switch state {
        case .rejected, .notSent, .unconfirmed, .stopped: true
        case .sending, .acknowledged: false
        }
    }

    private func receiptCardTint(_ receipts: [DirectChatWriteReceipt]) -> Color? {
        if receipts.contains(where: { if case .rejected = $0.state { return true }; return false }) {
            return Color.red.opacity(0.09)
        }
        if receipts.contains(where: {
            switch $0.state {
            case .notSent, .unconfirmed, .stopped: true
            default: false
            }
        }) {
            return Color.orange.opacity(0.08)
        }
        if receipts.allSatisfy({ $0.state == .acknowledged }) {
            return Color.green.opacity(0.07)
        }
        return nil
    }

    private func errorBanner(_ error: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .studioTextStyle(.caption)
                .accessibilityHidden(true)
            Text(error)
                .studioTextStyle(.caption)
                .foregroundStyle(.primary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button { coordinator.error = nil } label: {
                Image(systemName: "xmark")
                    .studioTextStyle(.caption2)
                    .foregroundStyle(.studioSecondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss message")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .studioInteractiveGlass(in: RoundedRectangle(cornerRadius: StudioChromeMetrics.cardRadius, style: .continuous),
                                tint: Color.orange.opacity(0.08))
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    // MARK: - Message Stream

    private func messageStream(waitingDetail: String?) -> some View {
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
                    emptyState(waitingDetail: waitingDetail)
                }
            }
        }
    }

    @ViewBuilder
    private func emptyState(waitingDetail: String?) -> some View {
        VStack(spacing: 8) {
            if isFiltering {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .studioTextStyle(.title3)
                    .foregroundStyle(.studioSecondary)
                    .accessibilityHidden(true)
                Text("No matching messages")
                    .studioTextStyle(.callout, weight: .medium)
                Button("Clear Filters") {
                    searchText = ""
                    filterScope = .all
                    alertEventFilter = nil
                }
                .controlSize(.small)
            } else if let waitingDetail {
                Text("Waiting for live chat")
                    .studioTextStyle(.caption)
                    .foregroundStyle(.studioSecondary)
                Text(waitingDetail)
                    .studioTextStyle(.caption2)
                    .foregroundStyle(.studioSecondary)
                    .multilineTextAlignment(.center)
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
                .studioTextStyle(.caption, weight: .semibold)
                .foregroundStyle(isPinned ? AnyShapeStyle(.red) : AnyShapeStyle(.studioSecondary))
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isPinned ? "Unpin from Program" : "Pin over Program, bottom left")
        .accessibilityLabel(isPinned ? "Unpin \(message.author)’s message from Program"
                                     : "Pin \(message.author)’s message to Program")
    }

    @ViewBuilder
    private var accessories: some View {
        if isHovering {
            HStack(spacing: 4) {
                Button(action: onFavorite) {
                    Image(systemName: isFavorited ? "star.fill" : "star")
                        .foregroundStyle(isFavorited ? AnyShapeStyle(.yellow) : AnyShapeStyle(.studioSecondary))
                }
                .buttonStyle(.borderless)
                .help(isFavorited ? "Remove star" : "Star message")

                Button(action: onToggleQueue) {
                    Image(systemName: isQueued ? "text.badge.checkmark" : "text.badge.plus")
                        .foregroundStyle(isQueued ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.studioSecondary))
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
                .foregroundStyle(.studioSecondary)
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
