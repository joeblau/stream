import AppKit
import Combine
import Foundation
import Network
import Security

@MainActor final class StudioLocalControlServer: ObservableObject {
    static let port: UInt16 = 32145
    static let streamDeckClientName = "Stream Deck"
    @Published private(set) var enabled: Bool
    /// Lets the Stream Deck plugin pair itself (see `handlePairing`). On by default.
    @Published private(set) var streamDeckAutomatic: Bool
    @Published private(set) var status = "Disabled"
    @Published private(set) var connectedClients = 0
    @Published private(set) var listeningPort: UInt16?
    private let configuredPort: UInt16
    let pairingStore: StudioControlPairingStore
    private let defaults: UserDefaults
    private var listener: NWListener?
    private var listenerID: UUID?
    private var peers: [UUID: Peer] = [:]
    private var stateObservation: AnyCancellable?
    private var eventTask: Task<Void, Never>?
    private var feedbackClock: Task<Void, Never>?
    private var revision: UInt64 = 0
    private var catalogRevision: UInt64 = 0
    private var lastBroadcastRevision: UInt64 = 0
    private var lastBroadcastAt: TimeInterval = -.infinity
    private var lastSnapshot: StudioControlSnapshot?
    private var lastCapabilities: [StudioControlCapability] = []
    private var capabilitiesDirty = true
    private let requestDecoder = JSONDecoder()
    private var snapshot: () -> StudioControlSnapshot = { .init(projectID: "", stream: "idle", recording: "idle", preview: "idle", pendingStagedEdits: false, layerVisibility: [:], macroProgress: .init()) }
    private var sceneKeyImages: (Set<UUID>) async -> [String: Data] = { _ in [:] }
    private var releaseDeckMonitor: () -> Void = {}
    private var previewProject: String?
    private var capabilities: () -> [StudioControlCapability] = { [] }
    private var execute: (String, Double?, Double?, Int?, String?, String?) -> StudioControlCommandResult = { id, _, _, _, _, _ in .init(commandID: id, succeeded: false, error: .init(code: "unavailable", message: "No studio is bound.")) }
    private var cancelledRemoteRun: (UUID) -> Void = { _ in }
    private var currentRunID: () -> UUID? = { nil }
    private var currentEndingReviewID: () -> UUID? = { nil }
    private var cancelEndingReview: (UUID) -> Void = { _ in }
    var interactionBlocked: () -> Bool = { false }
    /// Hands a one-time pairing code to the Stream Deck plugin out of band.
    /// Returns an error when Stream Deck can't receive it. Replaced by harnesses.
    var deliverPairingCode: @MainActor (String) -> StudioControlProtocolError? = { StreamDeckPairingLink.deliver($0) }
    private var lastPairingDelivery: TimeInterval = -.infinity
    /// Optional external-adapter grants, checked after authentication and
    /// before every command. Returning nil leaves normal paired clients alone.
    var clientAuthorization: (UUID, String?) -> StudioControlProtocolError? = { _, _ in nil }
    var authenticatedClientIDs: Set<UUID> { Set(peers.values.compactMap { $0.session.clientID }) }
    private struct Outbound {
        var frames: [Data]
        var index = 0
        var close: Bool
    }
    private final class Peer {
        let id = UUID()
        let connection: NWConnection
        var session = StudioControlSession()
        var buffer = StudioControlFrameBuffer()
        var subscribed = false
        var previewIDs: Set<UUID> = []
        var previewProject: String?
        var lastImages: [String: Data]?
        var closing = false
        var pendingSends = 0
        var responseChunks = false
        var outbound: [Outbound] = []
        var ownedMacroRun: UUID?
        var ownedEndingReview: UUID?
        var rateWindowStart = ProcessInfo.processInfo.systemUptime
        var requestsInWindow = 0
        var handshakeTimeout: Task<Void, Never>?
        var pairingCode: String?
        var pairingExpiresAt: TimeInterval = 0
        init(_ connection: NWConnection) { self.connection = connection }
    }
    init(defaults: UserDefaults = .standard, pairingStore: StudioControlPairingStore? = nil, port: UInt16 = 32145) {
        self.defaults = defaults
        self.configuredPort = port
        self.pairingStore = pairingStore ?? StudioControlPairingStore()
        // On unless turned off: the Stream Deck plugin finds Stream on its own.
        enabled = defaults.object(forKey: "studio.localControl.enabled") as? Bool ?? true
        streamDeckAutomatic = defaults.object(forKey: "studio.localControl.streamDeckAutomatic") as? Bool ?? true
    }
    func bind(to dispatcher: StudioCommandDispatcher) {
        let boundProjectDirectory = DesktopStorage.projectDirectory
        releaseDeckMonitor()
        releaseDeckMonitor = { [weak dispatcher] in dispatcher?.releaseDeckMonitor() }
        previewProject = boundProjectDirectory.lastPathComponent
        sceneKeyImages = { [weak dispatcher] ids in
            guard DesktopStorage.projectDirectory == boundProjectDirectory else { return [:] }
            return await dispatcher?.sceneKeyImages(for: ids) ?? [:]
        }
        capabilities = { [weak dispatcher] in
            var result: [StudioControlCapability] = dispatcher?.catalogueActions().map { .init(id: $0.id, title: $0.title, category: $0.category,
                                                      available: ($0.kind == "feedback" || $0.command != nil) && dispatcher?.controllerUnavailableReason(for: $0) == nil,
                                                      unavailableReason: dispatcher?.controllerUnavailableReason(for: $0), kind: $0.kind ?? "command",
                                                      argument: $0.id.hasSuffix(".source.select") ? "source" : $0.id == "output.record.marker" ? "text" : $0.id.hasPrefix("pdf.") && $0.id.hasSuffix(".goto") ? "page" : nil, sourceKind: $0.sourceKind, sourceAvailable: $0.sourceAvailable,
                                                      requiresConfirmation: $0.requiresConfirmation, target: $0.target,
                                                      authority: dispatcher?.controllerAuthority(for: $0.command), scope: $0.scope, bindingIntent: $0.bindingIntent) } ?? []
            for target in dispatcher?.controllerTargets() ?? [] where target.kind == .value {
                result.append(.init(id: target.id, title: target.title, category: "Audio Levels", available: target.unavailableReason == nil, unavailableReason: target.unavailableReason, kind: "value"))
            }
            return result
        }
        snapshot = { [weak dispatcher] in
            guard let dispatcher else { return .init(projectID: "", stream: "idle", recording: "idle", preview: "idle", pendingStagedEdits: false, layerVisibility: [:], macroProgress: .init()) }
            let state = dispatcher.state
            return .init(projectID: boundProjectDirectory.lastPathComponent,
                         stream: Self.streamLabel(state.stream), recording: Self.recordingLabel(state.recording),
                         preview: state.preview == .active ? "active" : "idle", stagedSceneID: state.stagedSceneID?.rawValue,
                         programSceneID: state.programSceneID?.rawValue, pendingStagedEdits: state.hasPendingStagedEdits,
                         layerVisibility: Dictionary(uniqueKeysWithValues: state.layerVisibility.map { ($0.key.rawValue.uuidString, $0.value) }),
                         macroProgress: dispatcher.macros.progress, values: dispatcher.controllerValueSnapshot(), mutes: dispatcher.controllerMuteSnapshot(),
                         playback: dispatcher.controllerPlaybackSnapshot(), programLayerVisibility: dispatcher.controllerProgramVisibility(),
                         groupVisibility: dispatcher.controllerGroupVisibility(),
                         overlayVisibility: Dictionary(uniqueKeysWithValues: dispatcher.controllerOverlays().map { ($0.id.rawValue.uuidString, $0.isVisible) }),
                         directLiveEditing: state.directLiveEditing, chat: dispatcher.controllerChatSnapshot(),
                         interview: .init(phase: state.interview.snapshot.phase.rawValue, room: state.interview.snapshot.room,
                            locked: state.interview.snapshot.locked, members: state.interview.snapshot.members.map { member in
                                let route = state.interview.routes[member.id]
                                return .init(id: member.id, name: member.name, membership: member.membership.rawValue,
                                    media: member.media.rawValue, slot: route?.slot, programAllowed: route?.programAllowed ?? false,
                                    monitorAllowed: route?.monitorAllowed ?? false, screenApproved: member.screenApproved, screenSharing: member.screenSharing)
                            }),
                         recordingCountdown: dispatcher.controllerRecordingCountdown(), loops: dispatcher.controllerLoopSnapshot(),
                         effectsBypassed: dispatcher.controllerEffectsBypassedSnapshot(), pdfPages: dispatcher.controllerPDFPagesSnapshot(), transport: dispatcher.controllerTransportSnapshot(), visuals: dispatcher.controllerVisualSnapshot(), guestSlots: dispatcher.interactions.guestSlotsSnapshot(),
                         audience: dispatcher.interactions.audienceSnapshot())
        }
        execute = { [weak self, weak dispatcher] id, value, delta, page, text, authority in
            guard let self, let dispatcher else { return .init(commandID: id, succeeded: false, error: .init(code: "unavailable", message: "The studio is unavailable.")) }
            guard DesktopStorage.projectDirectory == boundProjectDirectory, !self.interactionBlocked() else { return .init(commandID: id, succeeded: false, error: .init(code: "unavailable", message: "Complete the studio's setup or permission choice before running remote commands.")) }
            if let target = dispatcher.controllerTargets().first(where: { $0.id == id && $0.kind == .value }) {
                guard value != nil || delta != nil else { return .init(commandID: id, succeeded: false, error: .init(code: "invalidValue", message: "This numeric target needs a normalized value or delta.")) }
                if let error = target.unavailableReason { return .init(commandID: id, succeeded: false, error: .init(code: "unavailable", message: error)) }
                let normalized = value ?? max(0, min(1, target.normalizedValue + delta!))
                let error = target.execute(normalized)
                return .init(commandID: id, succeeded: error == nil, error: error.map { .init(code: "unavailable", message: $0) })
            }
            guard value == nil, delta == nil else {
                let exists = dispatcher.catalogueActions().contains(where: { $0.id == id })
                return .init(commandID: id, succeeded: false, error: .init(code: exists ? "invalidValue" : "invalidTarget", message: "Numeric arguments require an existing typed value target."))
            }
            guard let action = dispatcher.catalogueActions().first(where: { $0.id == id }) else {
                return .init(commandID: id, succeeded: false, error: .init(code: "invalidTarget", message: "The stable command/resource ID no longer exists."))
            }
            guard dispatcher.controllerAuthority(for: action.command) == authority,
                  !dispatcher.controllerAuthorityRequired(for: action.command) || authority != nil else {
                return .init(commandID: id, succeeded: false, error: .init(code: "invalidTarget", message: "The command authority changed. Refresh the current connection and press deliberately again."))
            }
            guard var command = action.command else { return .init(commandID: id, succeeded: false, error: .init(code: "unavailable", message: action.unavailableReason ?? "This action is unavailable.")) }
            if let page {
                guard id.hasPrefix("pdf."), id.hasSuffix(".goto"), case .pdfGoToPage(let sourceID, _) = command else { return .init(commandID: id, succeeded: false, error: .init(code: "invalidValue", message: "A page argument requires a PDF jump target.")) }
                command = .pdfGoToPage(sourceID, page: page)
            }
            if let text {
                if case .bindLayerSource(let layer, _, let scene) = command {
                    guard let uuid = UUID(uuidString: text), text.utf8.count == 36 else { return .init(commandID: id, succeeded: false, error: .init(code: "invalidValue", message: "Choose a registered source UUID.")) }
                    command = .bindLayerSource(layer, to: SourceDefinitionID(uuid), in: scene)
                } else {
                    guard id == "output.record.marker", case .addRecordingMarker = command else { return .init(commandID: id, succeeded: false, error: .init(code: "invalidValue", message: "A text argument requires a marker or source-selection command.")) }
                    command = .addRecordingMarker(text)
                }
            }
            let result = dispatcher.execute(command)
            if case .rejected(let error) = result.outcome {
                let code: String
                switch error { case .unavailable: code = "unavailable"; case .invalidTarget: code = "invalidTarget"; case .invalidValue: code = "invalidValue" }
                return .init(commandID: id, succeeded: false, error: .init(code: code, message: error.description))
            }
            return .init(commandID: id, succeeded: true)
        }
        currentEndingReviewID = { [weak dispatcher] in dispatcher?.controllerEndingReviewID() }
        cancelEndingReview = { [weak dispatcher] id in dispatcher?.cancelControllerEndingReview(id) }
        currentRunID = { [weak dispatcher] in dispatcher?.macros.isRunning == true ? dispatcher?.macros.progress.runID : nil }
        cancelledRemoteRun = { [weak dispatcher] runID in
            if dispatcher?.macros.progress.runID == runID { dispatcher?.macros.cancel() }
        }
        stateObservation = dispatcher.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.capabilitiesDirty = true
                self.scheduleEvent()
            }
        }
        if enabled { start() }
    }
    func setEnabled(_ value: Bool) {
        enabled = value; defaults.set(value, forKey: "studio.localControl.enabled")
        if value { start() } else { stop() }
    }
    func setStreamDeckAutomatic(_ value: Bool) {
        streamDeckAutomatic = value; defaults.set(value, forKey: "studio.localControl.streamDeckAutomatic")
        guard !value, let client = pairingStore.clients.first(where: { $0.name == Self.streamDeckClientName }) else { return }
        revoke(client.id)
    }
    func revoke(_ clientID: UUID) {
        guard pairingStore.revoke(clientID) else { return }
        disconnectClient(clientID)
    }
    func disconnectClient(_ clientID: UUID) {
        for peer in Array(peers.values) where peer.session.clientID == clientID { disconnect(peer) }
    }
    func stop() {
        listener?.cancel(); listener = nil; listenerID = nil; listeningPort = nil
        eventTask?.cancel(); eventTask = nil
        feedbackClock?.cancel(); feedbackClock = nil
        for peer in Array(peers.values) { disconnect(peer) }
        status = enabled ? "Stopped" : "Disabled"
    }
    func shutdown() {
        stop(); stateObservation = nil
        capabilities = { [] }; interactionBlocked = { true }
        currentRunID = { nil }; cancelledRemoteRun = { _ in }
        currentEndingReviewID = { nil }; cancelEndingReview = { _ in }
    }
    private func start() {
        guard listener == nil else { return }
        do {
            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.noDelay = true
            let parameters = NWParameters(tls: nil, tcp: tcpOptions)
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: configuredPort)!)
            parameters.includePeerToPeer = false
            // The required local endpoint already names 127.0.0.1 and the port.
            // Passing the port again (`on:`) makes Network refuse to listen.
            let listener = try NWListener(using: parameters)
            let listenerID = UUID()
            self.listener = listener; self.listenerID = listenerID; status = "Starting"
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self, self.listenerID == listenerID else { return }
                    switch state {
                    case .ready:
                        self.listeningPort = self.listener?.port?.rawValue
                        self.status = "Listening on 127.0.0.1:\(self.listeningPort ?? self.configuredPort)"
                    case .failed(let error): self.stop(); self.status = "Local controller failed: \(error.localizedDescription)"
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor [weak self] in
                    guard let self, self.listenerID == listenerID else { connection.cancel(); return }
                    self.accept(connection)
                }
            }
            listener.start(queue: .main)
        } catch { status = "Could not start local controller: \(error.localizedDescription)" }
    }
    private func accept(_ connection: NWConnection) {
        guard listener != nil, peers.count < 8,
              case .hostPort(let host, _) = connection.endpoint, host == .ipv4(.loopback) else { connection.cancel(); return }
        let peer = Peer(connection); peers[peer.id] = peer; connectedClients = peers.count
        let peerID = peer.id
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, let current = self.peers[peerID] else { return }
                switch state {
                case .ready: self.receive(current)
                case .failed, .cancelled: self.disconnect(current)
                default: break
                }
            }
        }
        peer.handshakeTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            if let self, let current = self.peers[peerID], current.session.clientID == nil { self.disconnect(current) }
        }
        connection.start(queue: .main)
    }
    private func receive(_ peer: Peer) {
        guard !peer.closing else { return }
        let peerID = peer.id
        peer.connection.receive(minimumIncompleteLength: 1, maximumLength: StudioControlFrameBuffer.maximumFrameBytes) { [weak self] data, _, complete, error in
            Task { @MainActor [weak self] in
                guard let self, let peer = self.peers[peerID] else { return }
                if let data {
                    do {
                        for frame in try peer.buffer.append(data) {
                            guard self.peers[peerID] != nil else { return }
                            do { self.handle(try self.requestDecoder.decode(StudioControlRequest.self, from: frame), peer: peer) }
                            catch { self.sendError(.init(code: "malformedMessage", message: "Send one versioned JSON request per line."), peer: peer, close: true); return }
                        }
                    } catch {
                        self.sendError(.init(code: "messageSize", message: "A message exceeded the local IPC size limit."), peer: peer, close: true); return
                    }
                }
                if complete || error != nil { self.disconnect(peer) }
                else { self.receive(peer) }
            }
        }
    }
    private func handle(_ request: StudioControlRequest, peer: Peer) {
        guard !peer.closing else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if now - peer.rateWindowStart >= 1 { peer.rateWindowStart = now; peer.requestsInWindow = 0 }
        peer.requestsInWindow += 1
        guard peer.requestsInWindow <= 60 else {
            sendError(.init(code: "rateLimit", message: "Local controllers may send at most 60 requests per second."), id: request.id, peer: peer, close: true); return
        }
        if peer.session.clientID == nil, request.type == .pair { handlePairing(request, peer: peer); return }
        if peer.session.clientID == nil {
            if let error = peer.session.authorize(request, tokenForClient: pairingStore.token) { sendError(error, id: request.id, peer: peer, close: true); return }
            if let error = clientAuthorization(peer.session.clientID!, nil) { sendError(error, id: request.id, peer: peer, close: true); return }
            peer.responseChunks = request.responseChunks == true
            peer.handshakeTimeout?.cancel(); peer.handshakeTimeout = nil
            objectWillChange.send()
            capabilitiesDirty = true
            let initialSnapshot = currentSnapshot()
            send(.init(type: "authenticated", id: request.id, sessionID: peer.session.sessionID, snapshot: initialSnapshot), peer: peer)
            return
        }
        if let error = peer.session.validate(request, clientStillPaired: { pairingStore.isPaired($0) }) {
            sendError(error, id: request.id, peer: peer, close: error.code == "unauthorized" || error.code == "versionMismatch" || error.code == "sessionLimit"); return
        }
        if let error = clientAuthorization(peer.session.clientID!, request.type == .command ? request.commandID : nil) {
            sendError(error, id: request.id, peer: peer, close: error.code == "adapterDisabled"); return
        }
        switch request.type {
        case .authenticate: return
        case .pair: sendError(.init(code: "invalidRequest", message: "This connection is already paired."), id: request.id, peer: peer)
        case .ping: send(.init(type: "pong", id: request.id, sessionID: peer.session.sessionID), peer: peer)
        case .snapshot: send(.init(type: "snapshot", id: request.id, sessionID: peer.session.sessionID, snapshot: currentSnapshot()), peer: peer)
        case .subscribe:
            if let ids = request.scenePreviewIDs {
                guard ids.count <= 128, peer.responseChunks,
                      pairingStore.clients.contains(where: { $0.id == peer.session.clientID && $0.name == Self.streamDeckClientName }) else {
                    sendError(.init(code: "invalidRequest", message: "Scene previews require a paired Stream Deck."), id: request.id, peer: peer)
                    return
                }
                peer.previewIDs = Set(ids)
                peer.previewProject = request.previewProjectID
                peer.lastImages = nil
            }
            peer.subscribed = true
            if feedbackClock == nil {
                feedbackClock = Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                        guard let self else { return }
                        guard self.peers.values.contains(where: { $0.subscribed }) else { continue }
                        let now = ProcessInfo.processInfo.systemUptime
                        // Refresh audience freshness comfortably within the 5 s window
                        // without spamming 10 Hz snapshots or catalog refreshes.
                        await self.publishScenePreviews()
                        if now - self.lastBroadcastAt >= 2.5 {
                            self.broadcastSnapshot(forceFreshnessTick: true)
                        }
                    }
                }
            }
            let subscribedSnapshot = currentSnapshot()
            lastBroadcastRevision = revision
            lastBroadcastAt = ProcessInfo.processInfo.systemUptime
            send(.init(type: "snapshot", id: request.id, sessionID: peer.session.sessionID, snapshot: subscribedSnapshot), peer: peer)
        case .capabilities:
            let all = capabilities(), cursor = request.cursor ?? 0
            if all != lastCapabilities { lastCapabilities = all; catalogRevision &+= 1 }
            capabilitiesDirty = false
            guard cursor <= all.count else { sendError(.init(code: "invalidRequest", message: "Capability cursor is outside the catalog."), id: request.id, peer: peer); return }
            let pageSize = 100
            let end = min(all.count, cursor + pageSize)
            let page = all[cursor..<end].map { capability in
                guard let error = clientAuthorization(peer.session.clientID!, capability.id) else { return capability }
                var restricted = capability; restricted.available = false; restricted.unavailableReason = error.message
                return restricted
            }
            send(.init(type: "capabilities", id: request.id, sessionID: peer.session.sessionID,
                       commands: page, nextCursor: end < all.count ? end : nil, totalCommands: all.count), peer: peer)
        case .command:
            let commandID = request.commandID!
            let previousReview = currentEndingReviewID()
            let previousRun = currentRunID()
            let result = execute(commandID, request.value, request.delta, request.page, request.text, request.authority)
            if result.succeeded, currentEndingReviewID() != previousReview { peer.ownedEndingReview = currentEndingReviewID() }
            if result.succeeded, commandID.hasPrefix("macro."), commandID.hasSuffix(".run"), currentRunID() != previousRun { peer.ownedMacroRun = currentRunID() }
            capabilitiesDirty = true
            let resultSnapshot = currentSnapshot()
            // Avoid a redundant identical event push 25 ms later for this peer;
            // if other subscribed peers exist, still let scheduleEvent update them.
            if peers.values.filter({ $0.subscribed }).count <= 1 {
                lastBroadcastRevision = revision
                lastBroadcastAt = ProcessInfo.processInfo.systemUptime
            }
            send(.init(type: "result", id: request.id, sessionID: peer.session.sessionID, snapshot: resultSnapshot, result: result), peer: peer)
        }
    }
    /// Stream Deck pairs without copying credentials. The plugin asks over
    /// loopback; Stream sends a one-time code only to the running, Elgato-signed
    /// Stream Deck app, which routes it to the plugin; the plugin returns the
    /// code on this same connection and receives its token. A local process
    /// that asks never sees the code, and the token never appears in a URL.
    private func handlePairing(_ request: StudioControlRequest, peer: Peer) {
        guard request.version == 1 else {
            sendError(.init(code: "versionMismatch", message: "Stream local IPC supports protocol version 1."), id: request.id, peer: peer, close: true); return
        }
        guard streamDeckAutomatic else {
            sendError(.init(code: "pairingDisabled", message: "Stream Deck is turned off in Stream Settings › Controllers."), id: request.id, peer: peer, close: true); return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if let code = request.code {
            guard let expected = peer.pairingCode, now < peer.pairingExpiresAt, code.utf8.count == 64,
                  StudioControlSession.constantTimeEqual(code, expected) else {
                sendError(.init(code: "unauthorized", message: "The Stream Deck pairing code expired."), id: request.id, peer: peer, close: true); return
            }
            peer.pairingCode = nil
            guard let pairing = pairingStore.automaticPairing(name: Self.streamDeckClientName) else {
                sendError(.init(code: "unavailable", message: pairingStore.lastError ?? "Stream couldn't create Stream Deck credentials."), id: request.id, peer: peer, close: true); return
            }
            objectWillChange.send()
            send(.init(type: "paired", id: request.id, credentials: .init(clientID: pairing.client.id, token: pairing.token)), peer: peer)
            return
        }
        guard peer.pairingCode == nil, now - lastPairingDelivery >= 1 else {
            sendError(.init(code: "rateLimit", message: "Stream Deck is already pairing."), id: request.id, peer: peer, close: true); return
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            sendError(.init(code: "unavailable", message: "Stream couldn't generate a pairing code."), id: request.id, peer: peer, close: true); return
        }
        let code = bytes.map { String(format: "%02x", $0) }.joined()
        if let error = deliverPairingCode(code) { sendError(error, id: request.id, peer: peer, close: true); return }
        lastPairingDelivery = now
        peer.pairingCode = code; peer.pairingExpiresAt = now + 8
        send(.init(type: "pairing", id: request.id), peer: peer)
    }
    private func sendError(_ error: StudioControlProtocolError, id: UUID? = nil, peer: Peer, close: Bool = false) {
        send(.init(type: "error", id: id, sessionID: peer.session.sessionID, error: error), peer: peer, close: close)
    }
    private func send(_ response: StudioControlResponse, peer: Peer, close: Bool = false) {
        guard peers[peer.id] != nil, !peer.closing else { return }
        let frames: [Data]
        do { frames = try StudioControlResponseFramer.frames(response, chunking: peer.responseChunks) }
        catch {
            let failure = error as? StudioControlProtocolError ?? .init(code: "encoding", message: "The local response could not be encoded.")
            sendError(failure, id: response.id, peer: peer, close: true); return
        }
        guard peer.outbound.count < 8 else { disconnect(peer); return }
        if close { peer.closing = true }
        peer.outbound.append(.init(frames: frames.map { frame in var data = frame; data.append(10); return data }, close: close))
        sendNextFrame(peer)
    }
    /// One bounded frame in flight per peer. Large complete responses cannot
    /// overflow the old eight-send backpressure budget or interleave bytes.
    private func sendNextFrame(_ peer: Peer) {
        guard peers[peer.id] != nil, peer.pendingSends == 0, !peer.outbound.isEmpty else { return }
        let data = peer.outbound[0].frames[peer.outbound[0].index]
        peer.outbound[0].index += 1; peer.pendingSends = 1
        let peerID = peer.id
        peer.connection.send(content: data, completion: .contentProcessed { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, let current = self.peers[peerID] else { return }
                current.pendingSends = 0
                if error != nil { self.disconnect(current); return }
                if current.outbound[0].index == current.outbound[0].frames.count {
                    let sent = current.outbound.removeFirst()
                    if sent.close { self.disconnect(current); return }
                }
                self.sendNextFrame(current)
            }
        })
    }
    private func publishScenePreviews() async {
        guard let project = previewProject, project == DesktopStorage.projectDirectory.lastPathComponent else { return }
        let viewers = peers.values.filter { !$0.closing && $0.previewProject == project && !$0.previewIDs.isEmpty
            && $0.outbound.isEmpty && $0.session.clientID.map(pairingStore.isPaired) == true }
        guard !viewers.isEmpty else { releaseDeckMonitor(); return }
        let wanted = viewers.reduce(into: Set<UUID>()) { $0.formUnion($1.previewIDs) }
        let images = await sceneKeyImages(wanted)
        guard !Task.isCancelled, previewProject == project, DesktopStorage.projectDirectory.lastPathComponent == project else { return }
        for peer in viewers where !peer.closing && peer.outbound.isEmpty && peer.previewProject == project && !peer.previewIDs.isEmpty {
            guard let client = peer.session.clientID, pairingStore.isPaired(client), clientAuthorization(client, nil) == nil else { continue }
            let selected = images.filter { key, _ in
                guard let uuid = UUID(uuidString: key), peer.previewIDs.contains(uuid) else { return false }
                return clientAuthorization(client, "scene.\(uuid.uuidString).run") == nil
            }
            if peer.lastImages != selected {
                send(.init(type: "scenePreviews", sessionID: peer.session.sessionID,
                           previewProjectID: project, scenePreviews: selected), peer: peer)
                peer.lastImages = selected
            }
        }
    }

    private static func normalizedForEquality(_ snapshot: StudioControlSnapshot) -> StudioControlSnapshot {
        var copy = snapshot
        copy.revision = 0
        copy.catalogRevision = nil
        // `observedAt` is a wall-clock timestamp that changes every microsecond;
        // exclude it from structural equality so idle sessions do not spam events.
        if var audience = copy.audience {
            audience.observedAt = 0
            copy.audience = audience
        }
        return copy
    }
    private func currentSnapshot(includeCapabilities: Bool = true, forceBump: Bool = false) -> StudioControlSnapshot {
        var state = snapshot()
        let normalizedState = Self.normalizedForEquality(state)
        var capabilitiesChanged = false
        if includeCapabilities && (capabilitiesDirty || lastCapabilities.isEmpty) {
            let commands = capabilities()
            capabilitiesDirty = false
            if commands != lastCapabilities {
                lastCapabilities = commands
                catalogRevision &+= 1
                capabilitiesChanged = true
            }
        }
        if normalizedState != lastSnapshot || capabilitiesChanged || forceBump {
            lastSnapshot = normalizedState
            revision &+= 1
        }
        state.revision = revision
        state.catalogRevision = catalogRevision
        return state
    }
    private func broadcastSnapshot(forceFreshnessTick: Bool = false) {
        let state = currentSnapshot(includeCapabilities: !forceFreshnessTick, forceBump: forceFreshnessTick)
        guard revision > lastBroadcastRevision else { return }
        lastBroadcastRevision = revision
        lastBroadcastAt = ProcessInfo.processInfo.systemUptime
        for peer in peers.values where peer.subscribed {
            send(.init(type: "event", sessionID: peer.session.sessionID, snapshot: state), peer: peer)
        }
    }
    private func scheduleEvent() {
        guard listener != nil, eventTask == nil else { return }
        // No subscribed clients and no connected peers: skip coalesced snapshot builds.
        guard peers.values.contains(where: { $0.subscribed }) else { return }
        eventTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
            guard let self else { return }
            self.eventTask = nil
            self.broadcastSnapshot()
        }
    }
    private func disconnect(_ peer: Peer) {
        guard peers.removeValue(forKey: peer.id) != nil else { return }
        peer.handshakeTimeout?.cancel(); peer.connection.cancel()
        if let review = peer.ownedEndingReview { cancelEndingReview(review) }
        if let run = peer.ownedMacroRun { cancelledRemoteRun(run) }
        connectedClients = peers.count
        if !peers.values.contains(where: { !$0.previewIDs.isEmpty }) { releaseDeckMonitor() }
        if !peers.values.contains(where: { $0.subscribed }) { feedbackClock?.cancel(); feedbackClock = nil }
    }
    private static func streamLabel(_ state: StreamSessionState) -> String {
        switch state { case .idle: "idle"; case .connecting: "connecting"; case .live: "live"; case .reconnecting: "reconnecting"; case .stopping: "stopping"; case .failed: "failed" }
    }
    private static func recordingLabel(_ state: RecordingSessionState) -> String {
        switch state { case .idle: "idle"; case .preparing: "preparing"; case .recording: "recording"; case .paused: "paused"; case .stopping: "stopping"; case .failed: "failed" }
    }
}

/// Opens `streamdeck://plugins/message/<plugin>/pair?code=…` in the running
/// Stream Deck app, after checking it is Elgato's signed build, without
/// bringing Stream Deck forward.
enum StreamDeckPairingLink {
    static let bundleIdentifier = "com.elgato.StreamDeck"
    static let teamIdentifier = "Y93VXCB8Q5"
    static let pluginUUID = "com.joeblau.stream-studio"
    @MainActor static func deliver(_ code: String) -> StudioControlProtocolError? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first,
              let appURL = app.bundleURL, isElgatoSigned(app, at: appURL),
              let url = URL(string: "streamdeck://plugins/message/\(pluginUUID)/pair?code=\(code)") else {
            return .init(code: "streamDeckUnavailable", message: "Open the Stream Deck app to connect it to Stream.")
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration) { _, _ in }
        return nil
    }
    /// Signature checks are cached per running Stream Deck process.
    @MainActor private static var verifiedProcess: pid_t?
    @MainActor private static func isElgatoSigned(_ app: NSRunningApplication, at url: URL) -> Bool {
        if verifiedProcess == app.processIdentifier { return true }
        guard isElgatoSigned(url) else { return false }
        verifiedProcess = app.processIdentifier
        return true
    }
    private static func isElgatoSigned(_ url: URL) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return false }
        var requirement: SecRequirement?
        let text = "anchor apple generic and certificate leaf[subject.OU] = \"\(teamIdentifier)\" and identifier \"\(bundleIdentifier)\""
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement else { return false }
        // The executable's signature and requirement, without rehashing every resource.
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSDoNotValidateResources), requirement) == errSecSuccess
    }
}
