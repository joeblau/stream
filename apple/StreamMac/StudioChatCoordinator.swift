import Combine
import CoreGraphics
import Foundation
import StreamCore

enum StudioGuestPublicChatUpdate {
    case message(StudioChatMessage), removed, closed
}

@MainActor final class StudioChatCoordinator: ObservableObject {
    let restream = RestreamChat()
    let recordingMessages = PassthroughSubject<RecordingChatMessage, Never>()
    let recordingBindings = PassthroughSubject<RecordingChatBinding, Never>()
    let guestPublicUpdates = PassthroughSubject<StudioGuestPublicChatUpdate, Never>()
    private(set) var recentRecordingBindings: [RecordingChatBinding] = []
    @Published private(set) var directChat: StudioDirectChatManager?
    // Not `@Published` so updating `readingID` during scroll does not fire
    // `objectWillChange` on every scrolled row. Visible queue mutations send
    // `objectWillChange` explicitly before mutating `queue`.
    private(set) var queue = StudioChatQueue()
    @Published private(set) var connections: [String: Connection] = [:]
    @Published var error: String?
    @Published var selectedSlot: LayerID?
    @Published var includeAuthor = true
    @Published var includePlatform = true
    @Published var includeAvatar = true
    @Published var staticEmotesEnabled = false { didSet { if !staticEmotesEnabled { cancelStaticEmoteLoads() } } }
    @Published private(set) var staticEmoteLoads = 0
    @Published private(set) var staticEmotePreviewKeys: [String: String] = [:]
    private struct EmoteLoad { let id: UUID; let task: Task<Void, Never> }
    private var emoteTasks: [LayerID: EmoteLoad] = [:]
    private var emotePreviewTasks: [String: EmoteLoad] = [:]
    private var emoteInFlight: Set<UUID> = []
    private var sourceEpochs: [String: UUID] = [:], emoteMessageEpochs: [String: UUID] = [:]
    private let staticEmoteResolve: (@MainActor (StudioChatMessage) async throws -> URL)?
    private let staticEmoteLoad: @Sendable (URL) async throws -> CGImage
    @Published var alertPromotionEnabled = false
    @Published var selectedAlertSlot: LayerID?
    @Published private(set) var audienceStyles: [StudioAudienceEventKind: StudioAudienceEventStyle] = [:]
    private var avatarTasks: [LayerID: Task<Void, Never>] = [:]
    private var commentLayoutCache: [LayerNode: CommentTextLayout] = [:]
    private weak var dispatcher: StudioCommandDispatcher?
    private weak var previewProgram: PreviewProgramModel?
    private weak var accounts: ProviderAccountSession?
    private var directChatObservation: AnyCancellable?
    private var accountsObservation: AnyCancellable?
    private var slots: Set<LayerID> = []
    private var alertSlots: Set<LayerID> = []
    private let slotsURL: URL
    private let audienceStylesURL: URL
    private var closed = false

    struct Connection {
        let uuid: String
        let platform: String
        let state: String
        let restreamIssue: StudioRestreamIssue?
    }

    struct RestreamChannels {
        let allWaiting: Bool
        let waitingDetail: String?
        let warning: String?
    }

    var restreamChannels: RestreamChannels {
        var waiting = Set<String>(), warnings = Set<String>()
        var hasActiveChannel = false
        for (id, channel) in connections where !id.hasPrefix("direct:") {
            guard let issue = channel.restreamIssue else {
                hasActiveChannel = true
                continue
            }
            let detail = issue.detail(for: channel.platform)
            if issue.isWaitingForBroadcast { waiting.insert(detail) }
            else { warnings.insert(detail) }
        }
        return RestreamChannels(
            allWaiting: !waiting.isEmpty && !hasActiveChannel && warnings.isEmpty,
            waitingDetail: waiting.isEmpty ? nil : waiting.sorted().joined(separator: "\n"),
            warning: warnings.isEmpty ? nil : warnings.sorted().joined(separator: "\n")
        )
    }

    struct SlotPreferences: Codable { var version = 1; var slots: [LayerID]; var alertSlots: [LayerID]? = nil }
    private struct AudiencePreferences: Codable { var version = 1; var styles: [String: String] }

    init(dispatcher: StudioCommandDispatcher, previewProgram: PreviewProgramModel,
         staticEmoteResolve: (@MainActor (StudioChatMessage) async throws -> URL)? = nil,
         staticEmoteLoad: @escaping @Sendable (URL) async throws -> CGImage = { try await StudioStaticEmoteLoader.load($0) }) {
        self.staticEmoteResolve = staticEmoteResolve; self.staticEmoteLoad = staticEmoteLoad
        self.dispatcher = dispatcher; self.previewProgram = previewProgram
        slotsURL = DesktopStorage.projectDirectory.appendingPathComponent("comment-slots.json")
        audienceStylesURL = DesktopStorage.projectDirectory.appendingPathComponent("audience-styles.json")
        if let data = Self.preferenceData(at: slotsURL, limit: 65_536),
           let saved = try? JSONDecoder().decode(SlotPreferences.self, from: data), saved.version == 1,
           saved.slots.count + (saved.alertSlots?.count ?? 0) <= 16 {
            slots = Set(saved.slots)
            alertSlots = Set(saved.alertSlots ?? []).subtracting(slots)
        }
        if let data = Self.preferenceData(at: audienceStylesURL, limit: 4_096),
           let saved = try? JSONDecoder().decode(AudiencePreferences.self, from: data), saved.version == 1,
           saved.styles.count <= StudioAudienceEventKind.allCases.count {
            for (kind, style) in saved.styles {
                if let kind = StudioAudienceEventKind(rawValue: kind), let style = StudioAudienceEventStyle(rawValue: style) {
                    audienceStyles[kind] = style
                }
            }
        }
        restream.onStudioEnvelope = { [weak self] data in self?.receive(data) }
        restream.onStudioOwnerChange = { [weak self] in self?.forgetRestreamHistory() }
        // A new socket gets a fresh snapshot of enabled channels. Keep direct
        // readers, their emote loads and the curated message queue intact.
        restream.onStudioReset = { [weak self] in
            guard let self else { return }
            sourceEpochs = sourceEpochs.filter { $0.key.hasPrefix("direct:") }
            connections = connections.filter { $0.key.hasPrefix("direct:") }
        }
    }
    private static func preferenceData(at url: URL, limit: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return data
    }
    func bindAccounts(_ accounts: ProviderAccountSession) {
        cancelStaticEmoteLoads()
        directChatObservation?.cancel(); directChatObservation = nil
        accountsObservation?.cancel(); accountsObservation = nil
        directChat?.shutdown()
        self.accounts = accounts
        sourceEpochs = sourceEpochs.filter { !$0.key.hasPrefix("direct:") }
        connections = connections.filter { !$0.key.hasPrefix("direct:") }
        let manager = StudioDirectChatManager(request: { [weak accounts] provider, request in
            guard let accounts else { throw CancellationError() }; return try await accounts.chatRequest(provider, request)
        }, identity: { [weak accounts] provider in
            guard let accounts else { throw CancellationError() }; return try await accounts.chatIdentity(provider)
        }, presetDirectory: DesktopStorage.projectDirectory, emit: { [weak self] action in self?.receive(action) })
        directChatObservation = manager.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        accountsObservation = accounts.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        directChat = manager; accounts.directChat = manager
    }
    private func forgetRestreamHistory() {
        let ids = queue.relayedIDs
        guard !ids.isEmpty else { return }
        if let featured = queue.featuredID, ids.contains(featured) { hide() }
        for layer in availableSlots + availableAlertSlots {
            guard case .text(let payload) = layer.payload, let id = payload.recordingChatMessageID,
                  ids.contains(id) else { continue }
            avatarTasks.removeValue(forKey: layer.id)?.cancel()
            cancelStaticEmoteLoad(in: layer.id)
            if layer.isVisible {
                if isOverlaySlot(layer.id) { _ = run(.setOverlayVisibility(layer.id, visible: false)) }
                else if let scene = previewProgram?.stagedScene { _ = run(.setLayerVisibility(layer.id, visible: false, in: scene.id)) }
            }
        }
        recentRecordingBindings.removeAll { ids.contains($0.message.id) }
        objectWillChange.send()
        queue.forgetRestream()
        guestPublicUpdates.send(.removed)
    }

    func receive(_ data: Data) {
        guard let action = StudioRestreamDecoder.decode(data) else { return }
        receive(action, viaRestream: true)
    }
    func receive(_ action: StudioChatAction, viaRestream: Bool = false) {
        guard !closed else { return }
        switch action {
        case .message(let message):
            if queue.wouldAccept(message.id) {
                objectWillChange.send()
                _ = queue.receive(message, viaRestream: viaRestream)
                if !staticEmotePreviewKeys.isEmpty {
                    staticEmotePreviewKeys = staticEmotePreviewKeys.filter { queue.containsMessage($0.key) }
                }
                if message.staticEmote != nil, let source = sourceEpochs[message.connectionID], connections[message.connectionID]?.state == "Connected" {
                    emoteMessageEpochs[message.id] = source
                    if emoteMessageEpochs.count > 1_000 {
                        emoteMessageEpochs = emoteMessageEpochs.filter { queue.containsMessage($0.key) }
                    }
                }
                recordingMessages.send(Self.recordingMessage(message))
                guestPublicUpdates.send(.message(message))
            }
        case .heartbeat: break
        case .connection(let id, let uuid, let platform, let state, let restreamIssue):
            if connections[id] != nil || connections.count < 64 {
                if connections[id]?.uuid != uuid || connections[id]?.state != state {
                    if id.hasPrefix("direct:") { cancelStaticEmoteLoads() }
                    sourceEpochs[id] = UUID()
                }
                connections[id] = .init(uuid: uuid, platform: platform, state: state, restreamIssue: restreamIssue)
            }
        case .closed(let uuid):
            for id in connections.keys where connections[id]?.uuid == uuid {
                if id.hasPrefix("direct:") { cancelStaticEmoteLoads() }
                sourceEpochs[id] = nil
            }
            connections = connections.filter { $0.value.uuid != uuid }
        case .removed(let ids):
            cancelStaticEmoteLoads(); for id in ids { emoteMessageEpochs[id] = nil }
            if let featured = queue.featuredID, ids.contains(featured) { hide() }
            objectWillChange.send()
            queue.discard(ids)
            guestPublicUpdates.send(.removed)
            if availableAlertSlots.contains(where: { layer in
                guard case .text(let text) = layer.payload, let id = text.recordingChatMessageID else { return false }
                return ids.contains(id)
            }) { error = "An alert's source message was removed. Hide its staged card and Take to remove it from Program." }
        }
    }
    var guestPublicAvailable: Bool { !closed }
    var guestPublicAdapters: [String: String] {
        let restreamState: String
        switch restream.status {
        case .connected: restreamState = "connected"
        case .connecting: restreamState = "connecting"
        case .failed: restreamState = "failed"
        default: restreamState = "offline"
        }
        var result = ["restream": restreamState]
        for provider in [ManagedProvider.youtube, .twitch] {
            if let directChat {
                let value = directChat.snapshot(provider)
                result[provider.rawValue] = value.publicReaderState
            } else { result[provider.rawValue] = "unavailable" }
        }
        return result
    }
    var guestPublicSources: [GuestPublicChatSource] {
        connections.keys.sorted().prefix(4).compactMap { id in
            guard let value = connections[id] else { return nil }
            return .init(id: Self.guestSourceID(id), platform: GuestPublicChatEnvelope.prefix(value.platform, bytes: 32),
                state: GuestPublicChatEnvelope.prefix(value.state, bytes: 64))
        }
    }
    var guestPublicSourcesTruncated: Bool {
        connections.count > 4 || connections.values.contains { $0.platform.utf8.count > 32 || $0.state.utf8.count > 64 }
    }
    static func guestSourceID(_ connection: String) -> String {
        String(StudioChatMessageIdentity.make(provider: "guest-public-source", messageID: connection).prefix(12))
    }
    static func guestPublicEntry(_ message: StudioChatMessage) -> GuestPublicChatEntry? {
        guard message.text.utf8.count <= 16_384, message.author.utf8.count <= 512,
              let kind = message.audienceEvent else { return nil }
        let body = GuestPublicChatEnvelope.prefix(message.text, bytes: 512)
        let author = GuestPublicChatEnvelope.prefix(message.author, bytes: 64)
        let platform = GuestPublicChatEnvelope.prefix(message.platform, bytes: 32)
        let roles = Array(message.roles.filter { ["Owner", "Moderator", "Member", "Verified", "VIP", "Bot"].contains($0) }.prefix(6))
        return .init(id: message.id, source: guestSourceID(message.connectionID), platform: platform, author: author,
            roles: roles, text: body, timestamp: message.timestamp.timeIntervalSince1970,
            receiptTime: message.timestampIsReceiptTime, kind: kind.rawValue,
            truncated: body != message.text || author != message.author || platform != message.platform || roles != message.roles)
    }
    private var isDirectLive: Bool { previewProgram?.directLiveEditing == true }
    var availableSceneSlots: [LayerNode] {
        previewProgram?.stagedScene?.layers.filter { slots.contains($0.id) && $0.payload.isText } ?? []
    }
    var availableOverlaySlots: [LayerNode] {
        guard isDirectLive else { return [] }
        return (dispatcher?.controllerOverlays() ?? []).filter { slots.contains($0.id) && $0.payload.isText }
    }
    var availableSlots: [LayerNode] {
        availableSceneSlots + availableOverlaySlots
    }
    func isOverlaySlot(_ id: LayerID) -> Bool {
        availableOverlaySlots.contains { $0.id == id }
    }
    var activeSlotTargetLabel: String {
        guard let slot = slotForShowingComment else {
            return isDirectLive ? "All Scenes" : (previewProgram?.stagedScene?.name ?? "Scene")
        }
        if isOverlaySlot(slot) { return "All Scenes" }
        return previewProgram?.stagedScene?.name ?? "This Scene"
    }
    var isFeaturedVisibleOnAir: Bool {
        guard queue.featuredID != nil, let slot = slotForShowingComment,
              let layer = availableSlots.first(where: { $0.id == slot }), layer.isVisible else { return false }
        if isOverlaySlot(slot) {
            return previewProgram?.stagedScene?.hiddenOverlayIDs.contains(slot) != true
        }
        return true
    }
    var availableAlertSlots: [LayerNode] {
        previewProgram?.stagedScene?.layers.filter { alertSlots.contains($0.id) && $0.payload.isText } ?? []
    }
    private func pruneOrphanedSlots() {
        guard let existing = dispatcher?.controllerExistingLayerIDs() else { return }
        let prunedSlots = slots.intersection(existing)
        let prunedAlerts = alertSlots.intersection(existing)
        if prunedSlots.count != slots.count || prunedAlerts.count != alertSlots.count {
            slots = prunedSlots
            alertSlots = prunedAlerts
            if let selectedSlot, !slots.contains(selectedSlot) { self.selectedSlot = nil }
            if let selectedAlertSlot, !alertSlots.contains(selectedAlertSlot) { self.selectedAlertSlot = nil }
            persistSlots()
        }
    }
    private func persistSlots() {
        do {
            try JSONEncoder().encode(SlotPreferences(
                slots: slots.sorted { $0.description < $1.description },
                alertSlots: alertSlots.sorted { $0.description < $1.description }
            )).write(to: slotsURL, options: .atomic)
        } catch { self.error = "The comment slot could not be saved." }
    }
    func audienceStyle(for kind: StudioAudienceEventKind) -> StudioAudienceEventStyle {
        audienceStyles[kind] ?? kind.defaultStyle
    }
    func setAudienceStyle(_ style: StudioAudienceEventStyle, for kind: StudioAudienceEventKind) {
        guard !closed else { return }
        audienceStyles[kind] = style
        do {
            let values = Dictionary(uniqueKeysWithValues: audienceStyles.map { ($0.key.rawValue, $0.value.rawValue) })
            try JSONEncoder().encode(AudiencePreferences(styles: values)).write(to: audienceStylesURL, options: .atomic)
        } catch { self.error = "The audience event style could not be saved." }
    }
    var audienceStagingError: String? {
        guard !closed else { return "This chat session has ended." }
        // Staging itself is the deliberate step. With direct-live editing
        // the staged card publishes at once; otherwise Take publishes it.
        guard previewProgram?.stagedScene != nil else { return "Choose a staged scene first." }
        return nil
    }
    var alertSlotCreationError: String? {
        if let reason = audienceStagingError { return reason }
        return slots.count + alertSlots.count >= 16 ? "Comment and alert slots share a sixteen-slot limit." : nil
    }
    func audienceAlertError(for id: String) -> String? {
        guard alertPromotionEnabled else { return "Enable manual audience alerts first." }
        guard queue.message(id)?.audienceEvent?.supportsAlert == true else { return "This message has no supported audience alert type." }
        if let reason = audienceStagingError { return reason }
        guard availableAlertSlots.contains(where: { $0.id == selectedAlertSlot }) else { return "Create or select a separate staged alert slot first." }
        return nil
    }
    func retainReadingPosition(_ id: String?) { queue.retainReadingPosition(id) }
    func favorite(_ id: String) {
        guard queue.containsMessage(id) else { return }
        objectWillChange.send()
        queue.favorite(id)
    }
    func enqueue(_ id: String) {
        guard queue.queue.count < 100, queue.containsMessage(id), !queue.isQueued(id) else { return }
        objectWillChange.send()
        queue.enqueue(id)
    }
    func dequeue(_ id: String) {
        guard queue.isQueued(id) else { return }
        objectWillChange.send()
        queue.remove(id)
    }
    func select(_ id: String) {
        guard queue.isQueued(id), queue.selectedID != id else { return }
        objectWillChange.send()
        queue.select(id)
    }
    func advance(_ direction: Int) {
        objectWillChange.send()
        queue.advance(direction)
    }
    func toggleShow(_ id: String) {
        if queue.featuredID == id && isFeaturedVisibleOnAir {
            hide()
        } else {
            show(id)
        }
    }
    func showNextQueued() {
        guard !queue.queue.isEmpty else { return }
        if queue.featuredID != nil && queue.selectedID == queue.featuredID {
            advance(1)
        }
        if let target = queue.current { show(target.id) }
    }
    func createSlot() {
        if isDirectLive { createOverlaySlot() }
        else { createSlot(alert: false) }
    }
    func createSceneSlot() { createSlot(alert: false) }
    func createOverlaySlot() {
        guard !closed else { return }
        pruneOrphanedSlots()
        guard slots.count + alertSlots.count < 16, let dispatcher else { return }
        let before = Set(dispatcher.controllerOverlays().map(\.id))
        var payload = TextSourcePayload(text: "")
        payload.fontSize = 32; payload.backgroundColorHex = "#101010CC"
        payload.padding = 20; payload.overflow = .scaleDown
        guard run(.addOverlay(.text(payload))),
              let layer = dispatcher.controllerOverlays().first(where: { !before.contains($0.id) }) else { return }
        guard run(.renameOverlay(layer.id, to: "Comment Overlay")),
              run(.setOverlayTransform(layer.id, Self.chipFrame)),
              run(.setOverlayVisibility(layer.id, visible: false)) else { return }
        slots.insert(layer.id)
        selectedSlot = layer.id
        persistSlots()
    }
    func createAlertSlot() {
        pruneOrphanedSlots()
        if let reason = alertSlotCreationError { error = reason; return }
        createSlot(alert: true)
    }
    private static let originalSlotFrame = LayerTransform(position: .init(x: 0.08, y: 0.65), size: .init(width: 0.84, height: 0.28), anchor: .topLeft)
    /// Keep the chip 2.5% in from Program's left and bottom edges.
    private static let chipFrame = LayerTransform(position: .init(x: 0.025, y: 0.735), size: .init(width: 0.52, height: 0.24), anchor: .topLeft)
    private static let legacyWideFrame = LayerTransform(position: .init(x: 0.025, y: 0.735), size: .init(width: 0.86, height: 0.24), anchor: .topLeft)
    private static let legacyRightFrame = LayerTransform(position: .init(x: 0.455, y: 0.735), size: .init(width: 0.52, height: 0.24), anchor: .topLeft)
    /// Move previous defaults on the next pin, leaving custom placements alone.
    private static func usesLegacyPlacement(_ layer: LayerNode) -> Bool {
        layer.transform == originalSlotFrame || layer.transform == legacyWideFrame || layer.transform == legacyRightFrame
    }

    private func createSlot(alert: Bool) {
        guard !closed else { return }
        pruneOrphanedSlots()
        guard slots.count + alertSlots.count < 16, let scene = previewProgram?.stagedScene else { return }
        let before = Set(scene.layers.map(\.id))
        var payload = TextSourcePayload(text: "")
        payload.fontSize = alert ? 42 : 32; payload.backgroundColorHex = alert ? "#171717E6" : "#101010CC"
        payload.padding = 20; payload.overflow = .scaleDown
        guard run(.addLayer(.text(payload), in: scene.id)),
              let layer = previewProgram?.stagedScene?.layers.first(where: { !before.contains($0.id) }) else { return }
        let transform = alert ? Self.originalSlotFrame : Self.chipFrame
        guard run(.renameLayer(layer.id, to: alert ? "Audience Alert Slot" : "Comment Slot", in: scene.id)),
              run(.setLayerTransform(layer.id, transform, in: scene.id)),
              run(.setLayerVisibility(layer.id, visible: false, in: scene.id)) else { return }
        if alert { alertSlots.insert(layer.id); selectedAlertSlot = layer.id }
        else { slots.insert(layer.id); selectedSlot = layer.id }
        persistSlots()
    }
    @discardableResult func stageAudienceAlert(_ id: String) -> Bool {
        if let slot = selectedAlertSlot { cancelStaticEmoteLoad(in: slot) }
        return stageAudienceAlert(id, staticEmoteKey: nil)
    }
    private func stageAudienceAlert(_ id: String, staticEmoteKey: String?) -> Bool {
        if let reason = audienceAlertError(for: id) { error = reason; return false }
        guard let message = queue.message(id), let kind = message.audienceEvent,
              let scene = previewProgram?.stagedScene, let slot = selectedAlertSlot,
              let layer = availableAlertSlots.first(where: { $0.id == slot }), case .text(var text) = layer.payload else { return false }
        let header = [kind.rawValue, includeAuthor ? message.author : nil, includePlatform ? message.platform : nil]
            .compactMap { $0 }.joined(separator: " · ") + "\n"
        let style = audienceStyle(for: kind)
        text.text = header + message.text
        text.colorHex = style.foreground; text.backgroundColorHex = style.background
        text.commentHeaderUTF16Length = (header as NSString).length; text.commentPageIndex = 0
        text.commentAvatarKey = staticEmoteKey; text.recordingChatMessageID = message.id
        text.boxSizing = .fixed; text.wraps = true; text.overflow = .scaleDown
        text.timer = nil; text.ticker = nil; text.timing = nil; text.guestBinding = nil
        let commands: [StudioCommand] = [.setLayerText(slot, text, in: scene.id), .setLayerVisibility(slot, visible: true, in: scene.id)]
        guard let dispatcher else { return false }
        for command in commands {
            if let reason = dispatcher.availabilityError(for: command) { error = reason.description; return false }
        }
        for command in commands { if !run(command) { return false } }
        let binding = RecordingChatBinding(paint: .init(slotID: slot.description, messageID: id,
            fingerprint: RecordingChatPaint.fingerprint(text.text)), message: Self.recordingMessage(message))
        recentRecordingBindings.append(binding)
        if recentRecordingBindings.count > 128 { recentRecordingBindings.removeFirst() }
        recordingBindings.send(binding)
        return true
    }
    func hideAudienceAlert() {
        if let reason = audienceStagingError { error = reason; return }
        guard let scene = previewProgram?.stagedScene, let slot = selectedAlertSlot,
              availableAlertSlots.contains(where: { $0.id == slot }) else { return }
        cancelStaticEmoteLoad(in: slot)
        _ = run(.setLayerVisibility(slot, visible: false, in: scene.id))
    }
    /// Compatibility entry point uses the same explicit, guarded staged alert route.
    func promoteAlert(_ id: String) { _ = stageAudienceAlert(id) }
    var slotForShowingComment: LayerID? {
        availableSlots.first(where: { $0.id == selectedSlot })?.id
            ?? availableSceneSlots.first?.id
            ?? availableOverlaySlots.first?.id
    }

    func show(_ id: String) {
        guard queue.containsMessage(id) else { return }
        if let slot = slotForShowingComment {
            selectedSlot = slot
        } else {
            pruneOrphanedSlots()
            if !isDirectLive, let reason = alertSlotCreationError { error = reason; return }
            if slots.count + alertSlots.count >= 16 {
                error = "Comment and alert slots share a sixteen-slot limit."; return
            }
            createSlot()
        }
        if let slot = selectedSlot { cancelStaticEmoteLoad(in: slot) }
        show(id, staticEmoteKey: nil)
    }
    private func show(_ id: String, staticEmoteKey: String?) {
        guard let message = queue.message(id),
              let slotID = selectedSlot, let layer = availableSlots.first(where: { $0.id == slotID }),
              case .text(var payload) = layer.payload else { error = "Create or select a comment slot in the staged scene first."; return }
        let isOverlay = isOverlaySlot(slotID)
        guard isOverlay || previewProgram?.stagedScene != nil else {
            error = "Create or select a comment slot in the staged scene first."; return
        }
        let sceneID = previewProgram?.stagedScene?.id
        let header = includeAuthor ? message.author + "\n" : ""
        payload.commentChip = CommentChip(initials: includeAvatar ? String(message.author.prefix(2)) : nil,
                                          platform: includePlatform ? message.platform : nil)
        payload.text = header + message.text
        payload.commentHeaderUTF16Length = (header as NSString).length
        payload.commentPageIndex = 0
        payload.commentAvatarKey = staticEmoteKey
        avatarTasks[slotID]?.cancel(); avatarTasks[slotID] = nil
        var needsAvatarFetchURL: URL?
        if staticEmoteKey == nil, includeAvatar, let url = message.avatarURL {
            if let cachedKey = CommentAvatarStore.shared.cachedAvatarKey(for: url) {
                payload.commentAvatarKey = cachedKey
            } else {
                needsAvatarFetchURL = url
            }
        }
        payload.boxSizing = .fixed; payload.wraps = true; payload.overflow = .scaleDown
        payload.recordingChatMessageID = message.id
        let relocates = Self.usesLegacyPlacement(layer)
        if relocates { payload.alignment = .leading }
        var commands: [StudioCommand] = []
        if isOverlay {
            if relocates {
                commands.append(.setOverlayTransform(slotID, Self.chipFrame))
            }
            commands += [.setOverlayText(slotID, payload), .setOverlayVisibility(slotID, visible: true)]
        } else if let sceneID {
            if relocates {
                commands.append(.setLayerTransform(slotID, Self.chipFrame, in: sceneID))
            }
            commands += [.setLayerText(slotID, payload, in: sceneID), .setLayerVisibility(slotID, visible: true, in: sceneID)]
        }
        guard let dispatcher else { return }
        for command in commands {
            if let reason = dispatcher.availabilityError(for: command) { error = reason.description; return }
        }
        for command in commands { if !run(command) { return } }
        objectWillChange.send()
        queue.show(id)
        let binding = RecordingChatBinding(paint: .init(slotID: slotID.description, messageID: message.id,
            fingerprint: RecordingChatPaint.fingerprint(payload.text)), message: Self.recordingMessage(message))
        recentRecordingBindings.append(binding)
        if recentRecordingBindings.count > 128 { recentRecordingBindings.removeFirst() }
        recordingBindings.send(binding)
        if let url = needsAvatarFetchURL {
            guard CommentAvatarLoader.accepts(url) else { error = "This public avatar image host is unsupported; the comment remains available."; return }
            avatarTasks[slotID] = Task { @MainActor [weak self] in
                do {
                    let image = try await CommentAvatarLoader.load(url)
                    guard let self, !Task.isCancelled, self.includeAvatar else { return }
                    let avatarKey = CommentAvatarStore.shared.publish(image, for: url)
                    if isOverlay {
                        guard let current = self.availableOverlaySlots.first(where: { $0.id == slotID }), current.isVisible,
                              case .text(var content) = current.payload, content.recordingChatMessageID == message.id else { return }
                        content.commentAvatarKey = avatarKey
                        _ = self.run(.setOverlayText(slotID, content))
                    } else if let sceneID {
                        guard let staged = self.previewProgram?.stagedScene, staged.id == sceneID,
                              let current = staged.layers.first(where: { $0.id == slotID }), current.isVisible,
                              case .text(var content) = current.payload, content.recordingChatMessageID == message.id else { return }
                        content.commentAvatarKey = avatarKey
                        _ = self.run(.setLayerText(slotID, content, in: sceneID))
                    }
                    self.avatarTasks[slotID] = nil
                } catch {
                    guard let self, !Task.isCancelled else { return }
                    self.error = "The public avatar could not be loaded; the comment remains available."
                    self.avatarTasks[slotID] = nil
                }
            }
        }
    }
    /// An explicit text-only Show/Hide supersedes pending artwork even when
    /// the resulting layer value is identical to the captured snapshot.
    private func cancelStaticEmoteLoad(in slot: LayerID) {
        emoteTasks.removeValue(forKey: slot)?.task.cancel()
        updateStaticEmoteLoads()
    }
    private func cancelStaticEmoteLoads() {
        emoteTasks.values.forEach { $0.task.cancel() }; emoteTasks.removeAll()
        emotePreviewTasks.values.forEach { $0.task.cancel() }; emotePreviewTasks.removeAll()
        staticEmotePreviewKeys.removeAll(); updateStaticEmoteLoads()
    }
    // Presentation tickets retire immediately; an operation permit lasts until
    // its actual await exits, even if a resolver/loader ignores cancellation.
    private func updateStaticEmoteLoads() { staticEmoteLoads = emoteInFlight.count }
    private func finishStaticEmoteOperation(_ ticket: UUID) {
        emoteInFlight.remove(ticket); updateStaticEmoteLoads()
    }
    private func staticEmoteMessageError(for id: String) -> String? {
        guard !closed else { return "This chat session has ended." }
        guard staticEmotesEnabled else { return "Enable manual static Twitch emote tiles first." }
        guard let message = queue.message(id), message.platform == "Twitch", message.staticEmote?.valid == true,
              message.connectionID.hasPrefix("direct:twitch:"), connections[message.connectionID]?.state == "Connected",
              let epoch = sourceEpochs[message.connectionID], emoteMessageEpochs[id] == epoch else {
            return "This message has no supported static emote from the current authorized Twitch reader. Text remains available."
        }
        guard let metadata = message.staticEmote, CommentAvatarStore.shared.canPublishStaticEmote(metadata.id) else {
            return "This app run's 32 static emote identities are full. Text and existing taken tiles remain available."
        }
        return nil
    }
    func staticEmotePreviewError(for id: String) -> String? {
        if let reason = staticEmoteMessageError(for: id) { return reason }
        guard emotePreviewTasks[id] == nil, staticEmoteLoads < 2 else { return "Wait for the bounded artwork loads to finish." }
        return nil
    }
    /// Only explicit, still-authorized message previews reach the native row.
    /// The cache keeps pixels; this workspace keeps bounded ephemeral keys.
    func staticEmoteImage(for id: String) -> CGImage? {
        guard staticEmoteMessageError(for: id) == nil, let key = staticEmotePreviewKeys[id] else { return nil }
        return CommentAvatarStore.shared.image(key)
    }
    private func staticEmoteResolver() -> (@MainActor (StudioChatMessage) async throws -> URL)? {
        if let supplied = staticEmoteResolve { return supplied }
        guard let manager = directChat else { error = "The authorized Twitch reader is unavailable."; return nil }
        return { [weak manager] value in
            guard let manager else { throw CancellationError() }; return try await manager.staticEmoteURL(for: value)
        }
    }
    /// Display artwork in native chat independently of scene selection or Take.
    /// Metadata, transport, image limits and cache are shared with manual tiles.
    @discardableResult func showStaticEmote(_ id: String) -> Bool {
        if let reason = staticEmotePreviewError(for: id) { error = reason; return false }
        guard let message = queue.message(id), let metadata = message.staticEmote,
              let epoch = sourceEpochs[message.connectionID], let resolve = staticEmoteResolver() else { return false }
        let load = staticEmoteLoad, ticket = UUID()
        emoteInFlight.insert(ticket); error = nil
        let task = Task { @MainActor [weak self] in
            defer { self?.finishStaticEmoteOperation(ticket) }
            do {
                try Task.checkCancellation()
                let cached = CommentAvatarStore.shared.staticEmoteKey(metadata.id)
                var downloaded: CGImage?
                if cached == nil {
                    let url = try await resolve(message)
                    try Task.checkCancellation()
                    guard StudioStaticEmoteLoader.accepts(url) else { throw ProviderFailure(.invalidResponse) }
                    downloaded = try await load(url)
                    try Task.checkCancellation()
                }
                guard let self, !Task.isCancelled, self.emotePreviewTasks[id]?.id == ticket,
                      self.staticEmoteMessageError(for: id) == nil, self.queue.message(id) == message,
                      self.sourceEpochs[message.connectionID] == epoch, self.emoteMessageEpochs[id] == epoch else {
                    self?.finishStaticEmotePreview(id, ticket: ticket); return
                }
                let key: String
                if let cached { key = cached }
                else if let downloaded, let published = CommentAvatarStore.shared.publishStaticEmote(downloaded, identity: metadata.id) { key = published }
                else { throw RecordingChatError.invalid("This app run's 32 static emote identities are full; text remains available.") }
                self.staticEmotePreviewKeys[id] = key
                self.finishStaticEmotePreview(id, ticket: ticket)
            } catch {
                guard let self, !Task.isCancelled, self.emotePreviewTasks[id]?.id == ticket else { return }
                self.error = "Static emote artwork could not be shown; text remains available. \(error.localizedDescription)"
                self.finishStaticEmotePreview(id, ticket: ticket)
            }
        }
        emotePreviewTasks[id] = .init(id: ticket, task: task); updateStaticEmoteLoads()
        return true
    }
    private func finishStaticEmotePreview(_ id: String, ticket: UUID) {
        if emotePreviewTasks[id]?.id == ticket { emotePreviewTasks[id] = nil; updateStaticEmoteLoads() }
    }
    func staticEmoteStagingError(for id: String, alert: Bool) -> String? {
        if let reason = staticEmoteMessageError(for: id) { return reason }
        if let reason = audienceStagingError { return reason }
        if alert, let reason = audienceAlertError(for: id) { return reason }
        let slot = alert ? selectedAlertSlot : selectedSlot
        guard let slot, (alert ? availableAlertSlots : availableSlots).contains(where: { $0.id == slot }) else { return "Choose a staged comment or alert slot first." }
        guard emoteTasks[slot] == nil, staticEmoteLoads < 2 else { return "Wait for the bounded artwork loads to finish." }
        return nil
    }
    /// Deliberate first-static-emote tile, beside the untouched public caption.
    /// Network completion may edit only the exact still-current staged slot.
    @discardableResult func stageStaticEmote(_ id: String, alert: Bool) -> Bool {
        if let reason = staticEmoteStagingError(for: id, alert: alert) { error = reason; return false }
        guard let message = queue.message(id), let metadata = message.staticEmote,
              let slot = alert ? selectedAlertSlot : selectedSlot,
              let layer = (alert ? availableAlertSlots : availableSlots).first(where: { $0.id == slot }),
              let epoch = sourceEpochs[message.connectionID] else { return false }
        let isOverlay = !alert && isOverlaySlot(slot)
        let sceneID = previewProgram?.stagedScene?.id
        guard isOverlay || sceneID != nil else { return false }
        guard let resolve = staticEmoteResolver() else { return false }
        let load = staticEmoteLoad, ticket = UUID()
        let author = includeAuthor, platform = includePlatform
        let style = message.audienceEvent.map { audienceStyle(for: $0) }
        // The explicit Stage click authorizes this editing mode only: late
        // artwork never crosses a switch between staged and direct-live.
        let directLive = previewProgram?.directLiveEditing
        emoteInFlight.insert(ticket)
        let task = Task { @MainActor [weak self] in
            defer { self?.finishStaticEmoteOperation(ticket) }
            do {
                try Task.checkCancellation()
                let cached = CommentAvatarStore.shared.staticEmoteKey(metadata.id)
                var downloaded: CGImage?
                if cached == nil {
                    let url = try await resolve(message)
                    try Task.checkCancellation()
                    guard StudioStaticEmoteLoader.accepts(url) else { throw ProviderFailure(.invalidResponse) }
                    downloaded = try await load(url)
                    try Task.checkCancellation()
                }
                guard let self, !Task.isCancelled, !self.closed, self.staticEmotesEnabled,
                      self.emoteTasks[slot]?.id == ticket, self.audienceStagingError == nil,
                      self.previewProgram?.directLiveEditing == directLive,
                      !alert || self.alertPromotionEnabled, self.queue.message(id) == message,
                      self.includeAuthor == author, self.includePlatform == platform,
                      !alert || message.audienceEvent.map({ self.audienceStyle(for: $0) }) == style,
                      self.sourceEpochs[message.connectionID] == epoch, self.emoteMessageEpochs[id] == epoch,
                      self.connections[message.connectionID]?.state == "Connected",
                      (isOverlay || self.previewProgram?.stagedScene?.id == sceneID),
                      (alert ? self.availableAlertSlots : self.availableSlots).first(where: { $0.id == slot }) == layer,
                      (alert ? self.selectedAlertSlot : self.selectedSlot) == slot else {
                    self?.finishStaticEmote(slot, ticket: ticket); return
                }
                let key: String
                if let cached { key = cached }
                else if let downloaded, let published = CommentAvatarStore.shared.publishStaticEmote(downloaded, identity: metadata.id) { key = published }
                else { throw RecordingChatError.invalid("This app run's 32 static emote identities are full; existing taken artwork is retained. Text remains available.") }
                if alert { _ = self.stageAudienceAlert(id, staticEmoteKey: key) }
                else { self.show(id, staticEmoteKey: key) }
                self.finishStaticEmote(slot, ticket: ticket)
            } catch {
                guard let self, !Task.isCancelled, self.emoteTasks[slot]?.id == ticket else { return }
                self.error = "Static emote artwork could not be staged; text remains available. \(error.localizedDescription)"
                self.finishStaticEmote(slot, ticket: ticket)
            }
        }
        emoteTasks[slot] = .init(id: ticket, task: task); updateStaticEmoteLoads()
        return true
    }
    private func finishStaticEmote(_ slot: LayerID, ticket: UUID) {
        if emoteTasks[slot]?.id == ticket { emoteTasks[slot] = nil; updateStaticEmoteLoads() }
    }
    var selectedCommentPresentation: CommentTextLayout? {
        commentPresentation(for: availableSlots.first(where: { $0.id == selectedSlot }))
    }
    var selectedAlertPresentation: CommentTextLayout? {
        commentPresentation(for: availableAlertSlots.first(where: { $0.id == selectedAlertSlot }))
    }
    private func commentPresentation(for candidate: LayerNode?) -> CommentTextLayout? {
        guard let layer = candidate, case .text(let text) = layer.payload,
              let header = text.commentHeaderUTF16Length else { return nil }
        let canvas = dispatcher?.state.activeProfile.canvasSize ?? CGSize(width: 1920, height: 1080)
        let hasAvatar = text.commentChip?.initials != nil || text.commentChip?.platform != nil || CommentAvatarStore.shared.image(text.commentAvatarKey) != nil
        var key = layer
        if case .text(var canonical) = key.payload {
            canonical.commentPageIndex = 0
            if !hasAvatar { canonical.commentAvatarKey = nil }
            key.payload = .text(canonical)
        }
        if let cached = commentLayoutCache[key], canvas == cachedCanvasSize { return cached }
        if canvas != cachedCanvasSize {
            commentLayoutCache.removeAll(keepingCapacity: true)
            cachedCanvasSize = canvas
        }
        let layout = CommentTextLayout.make(text: text.text, headerLength: header, requestedFontSize: CGFloat(text.fontSize),
            minimumFontSize: 24, fontName: text.fontName,
            box: CGSize(width: max(1, layer.transform.size.width * canvas.width - text.padding * 2
                        - (hasAvatar ? 64 + text.padding : 0)),
                        height: max(1, layer.transform.size.height * canvas.height - text.padding * 2)), alignment: text.alignment)
        if commentLayoutCache.count >= 32 { commentLayoutCache.removeAll() }
        commentLayoutCache[key] = layout
        return layout
    }
    private var cachedCanvasSize: CGSize = CGSize(width: 1920, height: 1080)
    var selectedCommentPage: Int {
        guard let layer = availableSlots.first(where: { $0.id == selectedSlot }), case .text(let text) = layer.payload else { return 0 }
        return text.commentPageIndex
    }
    var selectedAlertPage: Int {
        guard let layer = availableAlertSlots.first(where: { $0.id == selectedAlertSlot }), case .text(let text) = layer.payload else { return 0 }
        return text.commentPageIndex
    }
    func advanceAudienceAlertPage(_ direction: Int) {
        if let reason = audienceStagingError { error = reason; return }
        guard let scene = previewProgram?.stagedScene,
              let layer = availableAlertSlots.first(where: { $0.id == selectedAlertSlot }), case .text(var text) = layer.payload,
              let layout = selectedAlertPresentation, !layout.pages.isEmpty else { return }
        text.commentPageIndex = min(layout.pages.count - 1, max(0, text.commentPageIndex + direction))
        _ = run(.setLayerText(layer.id, text, in: scene.id))
    }
    func advanceCommentPage(_ direction: Int) {
        guard let slot = slotForShowingComment,
              let layer = availableSlots.first(where: { $0.id == slot }), case .text(var text) = layer.payload,
              let layout = commentPresentation(for: layer), !layout.pages.isEmpty else { return }
        text.commentPageIndex = min(layout.pages.count - 1, max(0, text.commentPageIndex + direction))
        if isOverlaySlot(layer.id) {
            _ = run(.setOverlayText(layer.id, text))
        } else if let scene = previewProgram?.stagedScene {
            _ = run(.setLayerText(layer.id, text, in: scene.id))
        }
    }
    func dropMessage(_ id: String, into slotID: LayerID? = nil) -> Bool {
        guard queue.containsMessage(id) else { return false }
        if let slotID { guard availableSlots.contains(where: { $0.id == slotID }) else { return false }; selectedSlot = slotID }
        if selectedSlot == nil && !isDirectLive { error = "Choose a staged comment slot first."; return false }
        show(id)
        return availableSlots.contains { layer in
            guard layer.id == selectedSlot, layer.isVisible, case .text(let text) = layer.payload else { return false }
            return text.recordingChatMessageID == id
        }
    }
    func hide() {
        guard let slot = slotForShowingComment ?? selectedSlot else {
            if queue.featuredID != nil {
                objectWillChange.send()
                queue.hide()
            }
            return
        }
        cancelStaticEmoteLoad(in: slot)
        avatarTasks[slot]?.cancel(); avatarTasks[slot] = nil
        let hidden: Bool
        if isOverlaySlot(slot) {
            hidden = run(.setOverlayVisibility(slot, visible: false))
        } else if let scene = previewProgram?.stagedScene, scene.layers.contains(where: { $0.id == slot }) {
            hidden = run(.setLayerVisibility(slot, visible: false, in: scene.id))
        } else {
            hidden = true
        }
        if hidden {
            objectWillChange.send()
            queue.hide()
        }
    }
    private static func recordingMessage(_ message: StudioChatMessage) -> RecordingChatMessage {
        .init(id: message.id, platform: message.platform, author: message.author, text: message.text,
            providerTimestamp: message.timestamp, timestampIsReceiptTime: message.timestampIsReceiptTime, kind: message.kind)
    }
    func openCommentSettings() {
        _ = run(.openSettings(.chat))
    }
    var isAnyChatConnected: Bool {
        if case .connected = restream.status { return true }
        if connections.values.contains(where: { $0.state.caseInsensitiveCompare("connected") == .orderedSame }) { return true }
        if let directChat,
           directChat.snapshot(.youtube).isConnected || directChat.snapshot(.twitch).isConnected { return true }
        return false
    }
    var isAnyChatConnecting: Bool {
        if case .connecting = restream.status { return true }
        if let directChat,
           directChat.snapshot(.youtube).publicReaderState == "connecting"
            || directChat.snapshot(.twitch).publicReaderState == "connecting" { return true }
        return false
    }
    struct DestinationViewerSummary: Identifiable, Equatable, Sendable {
        enum State: Equatable, Sendable {
            case fresh
            case stale
            case clockChanged
            case unavailable
            case offline
            case failed(String)
            case refreshing
            case notChecked
        }

        let provider: ManagedProvider
        let count: UInt64?
        let observedAt: Date?
        let state: State
        let canRefresh: Bool
        let retryUntil: Date?

        var id: ManagedProvider { provider }
    }

    /// Per-destination concurrent viewer readings from authorized direct-chat
    /// or provider-account observations. Missing counts stay unavailable (never
    /// zero), and services are never summed into a cross-platform total.
    func viewerSummaries(at date: Date = Date()) -> [DestinationViewerSummary] {
        [ManagedProvider.youtube, .twitch].compactMap { viewerSummary(for: $0, at: date) }
    }

    private func viewerSummary(for provider: ManagedProvider, at date: Date) -> DestinationViewerSummary? {
        let directSample = directChat?.audience(provider)
        let directConnected = directChat?.snapshot(provider).isConnected == true
        let directTarget = directChat?.writeTarget(provider)
        let canRefresh = directChat?.canRefreshAudience(provider) == true
        let accountReading = accountViewerReading(for: provider, target: directTarget, at: date)

        let hasDirectAudience = directSample.map { $0.isRefreshing || $0.availability != .notRequested } == true
        let hasAccountReading = accountReading?.readAt != nil
        guard directConnected || hasDirectAudience || hasAccountReading else { return nil }

        if let sample = directSample, sample.isRefreshing {
            return DestinationViewerSummary(
                provider: provider,
                count: sample.count,
                observedAt: sample.observedAt,
                state: .refreshing,
                canRefresh: false,
                retryUntil: sample.retryUntil
            )
        }

        let directDate = hasDirectAudience ? (directSample?.observedAt ?? .distantPast) : nil
        let accountDate = hasAccountReading ? (accountReading?.readAt ?? .distantPast) : nil
        let preferDirect = hasDirectAudience && (
            directSample?.availability == .failed
            || accountDate == nil
            || (directDate ?? .distantPast) >= (accountDate ?? .distantPast)
        )

        if let sample = directSample, preferDirect {
            let state: DestinationViewerSummary.State
            switch sample.availability {
            case .available:
                if sample.count == nil {
                    state = .unavailable
                } else if sample.isFresh(at: date) {
                    state = .fresh
                } else if let observedAt = sample.observedAt, date.timeIntervalSince(observedAt) < 0 {
                    state = .clockChanged
                } else {
                    state = .stale
                }
            case .unavailable:
                state = .unavailable
            case .offline:
                state = .offline
            case .failed:
                state = .failed(sample.failure ?? "Refresh failed.")
            case .notRequested:
                state = .notChecked
            }
            let displayedCount: UInt64? = (state == .clockChanged || state == .offline || state == .unavailable) ? nil : sample.count
            return DestinationViewerSummary(
                provider: provider,
                count: displayedCount,
                observedAt: sample.observedAt,
                state: state,
                canRefresh: canRefresh,
                retryUntil: sample.retryUntil
            )
        }

        if let reading = accountReading, reading.readAt != nil {
            let state: DestinationViewerSummary.State
            switch reading.freshness {
            case .current: state = .fresh
            case .expired: state = .stale
            case .clockChanged: state = .clockChanged
            case .unavailable: state = .unavailable
            }
            return DestinationViewerSummary(
                provider: provider,
                count: reading.count.flatMap { $0 >= 0 ? UInt64($0) : nil },
                observedAt: reading.readAt,
                state: state,
                canRefresh: canRefresh,
                retryUntil: directSample?.retryUntil
            )
        }

        return DestinationViewerSummary(
            provider: provider,
            count: nil,
            observedAt: nil,
            state: .notChecked,
            canRefresh: canRefresh,
            retryUntil: directSample?.retryUntil
        )
    }

    private func accountViewerReading(for provider: ManagedProvider, target: DirectChatWriteTarget?, at date: Date) -> ProviderViewerReading? {
        guard let accounts else { return nil }
        if let target {
            let binding = ProviderDestinationBinding(
                provider: provider,
                channelID: target.channelID,
                eventID: provider == .youtube ? target.broadcastID : nil
            )
            let reading = accounts.viewerReading(binding, now: date)
            return reading.readAt != nil ? reading : nil
        }
        let snapshot = accounts.snapshot(provider)
        guard snapshot.hasCredential, snapshot.failure == nil else { return nil }
        if provider == .twitch {
            guard snapshot.channels.count == 1 else { return nil }
            let binding = ProviderDestinationBinding(provider: .twitch, channelID: snapshot.channels[0].id)
            let reading = accounts.viewerReading(binding, now: date)
            return reading.readAt != nil ? reading : nil
        }
        if provider == .youtube {
            var best: ProviderViewerReading?
            for event in snapshot.events {
                guard let channelID = event.channelID else { continue }
                let binding = ProviderDestinationBinding(provider: .youtube, channelID: channelID, eventID: event.id)
                let reading = accounts.viewerReading(binding, now: date)
                guard let readAt = reading.readAt else { continue }
                if let previous = best?.readAt, readAt <= previous { continue }
                best = reading
            }
            return best
        }
        return nil
    }

    func shutdown() {
        guard !closed else { return }
        closed = true; alertPromotionEnabled = false; staticEmotesEnabled = false; cancelStaticEmoteLoads()
        guestPublicUpdates.send(.closed)
        directChatObservation?.cancel(); directChatObservation = nil
        accountsObservation?.cancel(); accountsObservation = nil
        accounts = nil
        directChat?.shutdown(); avatarTasks.values.forEach { $0.cancel() }; avatarTasks.removeAll(); restream.disconnectStudioSession()
    }
    private func run(_ command: StudioCommand) -> Bool {
        guard !closed, let dispatcher else { return false }
        if let reason = dispatcher.execute(command).error { error = reason.description; return false }
        error = nil; return true
    }
}
