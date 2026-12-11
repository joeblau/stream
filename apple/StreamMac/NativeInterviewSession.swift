import Combine
import Foundation

/// Service control is separate from Program admission. A server "onair" flag
/// never registers a source, opens an audio gate or starts a publisher.
@MainActor final class NativeInterviewSession: ObservableObject {
    @Published private(set) var snapshot = NativeInterviewSnapshot()
    /// Separate from shared control snapshots and recording archives.
    @Published private(set) var privateMessages: [NativeInterviewPrivateMessage] = []
    private var pendingPrivateMessages: [UUID: ContinuousClock.Instant] = [:]
    private var privateMessageExpiry: Task<Void, Never>?
    private var privateSendStart: ContinuousClock.Instant?
    private var privateSendCount = 0
    private let privateMessageTimeout: Duration
    private let service: any NativeInterviewService
    private let factory: (any NativeInterviewMediaHostFactory)?
    private let clock: @Sendable () -> Date
    private let mediaPreparationTimeout: Duration, negotiationTimeout: Duration
    private let nextGeneration: (@MainActor () -> UInt64?)?
    private let slotForGuest: (@MainActor (UUID) -> UUID?)?
    private var room: NativeInterviewCreatedRoom?
    private var socket: (any NativeInterviewSocketTransport)?
    private var epoch = UUID(), hostGeneration: UUID?
    private var receiveTask: Task<Void, Never>?, expiryTask: Task<Void, Never>?
    private var connectionDeadline: Task<Void, Never>?, endingDeadline: Task<Void, Never>?
    private var relayRefreshTask: Task<Void, Never>?
    private var relayRefreshID: UUID?
    private var relayRefreshEpoch: UUID?
    private var relayRequest: Task<NativeInterviewRelayConfiguration, Error>?
    private var relayRequestEpoch: UUID?
    private var relay: NativeInterviewRelayConfiguration?
    private var peers: [UUID: Peer] = [:], slots: [UUID: UUID] = [:], admittedGenerations: [UUID: UUID] = [:]
    private var pendingAdmission: UUID?, revoked: Set<UUID> = []
    private struct MembershipCommand {
        let generation: UUID
        let membership: NativeInterviewMembership
        let revision: UInt64
    }
    private var membershipCommands: [UUID: [MembershipCommand]] = [:]
    private var localGeneration: UInt64 = 0
    private var occupiedMedia: Set<UUID> = []
    private var occupiedRequests: Set<UUID> = []
    private var closed = false

    @MainActor private final class Peer {
        let context: NativeInterviewPeerLease
        let mailbox: NativeInterviewMediaMailbox
        var host: (any NativeInterviewMediaHost)?
        var preparation: Task<Void, Never>?, expiry: Task<Void, Never>?, deadline: Task<Void, Never>?
        var expiryGeneration: UInt64 = 0
        var incoming: [(NativeInterviewSignal, Int)] = []
        var incomingBytes = 0
        var candidates: [NativeInterviewICECandidate] = [], outbound: [NativeInterviewICECandidate] = []
        var candidateBytes = 0, outboundBytes = 0
        var offered = false, answered = false, controlOpen = true
        var media: NativeInterviewMediaMIDs?
        var publicFeed: PublicFeed?
        var publicEnableStart: ContinuousClock.Instant?
        var publicEnables = 0
        init(context: NativeInterviewPeerLease, mailbox: NativeInterviewMediaMailbox) {
            self.context = context; self.mailbox = mailbox
        }
        func retire() {
            publicFeed = nil
            expiryGeneration &+= 1
            mailbox.close(); preparation?.cancel(); expiry?.cancel(); expiry = nil; deadline?.cancel(); deadline = nil
            host?.retire(); host = nil
            incoming.removeAll(); candidates.removeAll(); outbound.removeAll()
        }
    }
    @MainActor private final class PublicFeed {
        let id = UUID()
        var sequence: UInt32 = 0, reset: UInt32 = 0, dropped: UInt32 = 0
        var rateStart = ContinuousClock.now, rateCount = 0
        func maySend(state: Bool = false) -> Bool {
            let now = ContinuousClock.now
            if rateStart.duration(to: now) >= .seconds(1) { rateStart = now; rateCount = 0 }
            // Keep one of four low-priority slots available for freshness.
            guard rateCount < (state ? 4 : 3) else { return false }
            rateCount += 1; return true
        }
        func omit() { if dropped < UInt32.max { dropped += 1 } }
    }

    init(service: any NativeInterviewService, factory: (any NativeInterviewMediaHostFactory)? = nil,
         clock: @escaping @Sendable () -> Date = { Date() },
         mediaPreparationTimeout: Duration = .seconds(15), negotiationTimeout: Duration = .seconds(20),
         nextGeneration: (@MainActor () -> UInt64?)? = nil,
         slotForGuest: (@MainActor (UUID) -> UUID?)? = nil, privateMessageTimeout: Duration = .seconds(10)) {
        self.service = service; self.factory = factory; self.clock = clock
        self.mediaPreparationTimeout = mediaPreparationTimeout; self.negotiationTimeout = negotiationTimeout
        self.nextGeneration = nextGeneration
        self.slotForGuest = slotForGuest; self.privateMessageTimeout = privateMessageTimeout
    }

    func create() async throws {
        guard !closed, room == nil, snapshot.phase == .idle || snapshot.phase == .failed,
              occupiedRequests.isEmpty else { throw NativeInterviewError.busy }
        let attempt = UUID(), current = epoch
        occupiedRequests.insert(attempt); defer { occupiedRequests.remove(attempt) }
        snapshot.phase = .creating; snapshot.failure = nil
        do {
            let created = try await service.createRoom()
            try requireCurrent(current)
            room = created; snapshot.room = created.id; snapshot.expires = created.expires
            snapshot.phase = .disconnected
            scheduleExpiry()
        } catch {
            if current == epoch && !closed { snapshot.phase = .failed; snapshot.failure = safe(error) }
            throw safe(error)
        }
    }

    /// Only an explicit share action obtains a private invite/link.
    func guestInvite() throws -> NativeInterviewInvite {
        guard !closed, let room, room.expires > clock() else { throw NativeInterviewError.expired }
        return room.guest
    }
    func createGuestInvite() async throws -> NativeInterviewInvite {
        guard !closed, let room, room.expires > clock(), occupiedRequests.count < 2 else { throw NativeInterviewError.busy }
        let attempt = UUID(), current = epoch
        occupiedRequests.insert(attempt); defer { occupiedRequests.remove(attempt) }
        let invite = try await service.createInvite(room: room.id)
        try requireCurrent(current)
        guard invite.expires == room.expires else { throw NativeInterviewError.malformed }
        return invite
    }

    /// Rejoin is deliberate. No disconnect automatically reconnects or
    /// replays admission, screen approval, status, offers or room mutations.
    func connect() async throws {
        guard !closed, let room, room.expires > clock(), snapshot.phase != .ending else { throw NativeInterviewError.expired }
        retireConnection(wipe: false)
        let current = epoch
        snapshot.phase = .connecting; snapshot.failure = nil
        do {
            let next = try await service.connect(room: room.id, host: room.host)
            guard current == epoch && !closed else { next.close(); throw NativeInterviewError.changed }
            socket = next
            receiveTask = Task { [weak self] in
                while !Task.isCancelled {
                    do {
                        let message = try await next.receive()
                        guard !Task.isCancelled, let self, self.epoch == current else { return }
                        try self.receive(message, epoch: current)
                    } catch {
                        guard !Task.isCancelled, let self, self.epoch == current else { return }
                        self.disconnected(code: next.closeCode, failure: self.safe(error))
                        return
                    }
                }
            }
            guard send(["type": "hello", "name": "Stream native host"], connecting: true) else {
                throw NativeInterviewError.transport
            }
            connectionDeadline = Task { [weak self] in
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled, let self, self.epoch == current, self.snapshot.phase == .connecting else { return }
                self.disconnected(code: nil, failure: .timeout)
            }
            scheduleExpiry()
        } catch {
            if epoch == current { disconnected(code: nil, failure: safe(error)) }
            throw safe(error)
        }
    }
    func disconnectForRejoin() {
        guard !closed else { return }
        retireConnection(wipe: false); snapshot.phase = .disconnected; scheduleExpiry()
    }
    func leave() {
        guard !closed else { return }
        retireConnection(wipe: true); snapshot.phase = .ended
    }
    func shutdown() {
        guard !closed else { return }
        closed = true; retireConnection(wipe: true); snapshot.phase = .closed
        Task { [service] in await service.shutdown() }
    }

    func canAdmit(_ id: UUID) -> Bool {
        snapshot.phase == .connected && !revoked.contains(id) && pendingAdmission == nil
            && snapshot.members.contains(where: { $0.id == id && $0.membership == .waiting && $0.connectionGeneration != nil })
            && peers.isEmpty
    }
    @discardableResult func admit(_ id: UUID) -> Bool {
        guard canAdmit(id), let generation = snapshot.members.first(where: { $0.id == id })?.connectionGeneration else { return false }
        guard send(["type": "admit", "id": id.uuidString.lowercased(), "targetGeneration": generation.uuidString.lowercased()]) else { return false }
        pendingAdmission = id; return true
    }
    @discardableResult func setMembership(_ membership: NativeInterviewMembership, guest id: UUID) -> Bool {
        guard membership != .waiting, snapshot.phase == .connected,
              let generation = admittedGenerations[id], !revoked.contains(id),
              let revision = nextMembershipReceiptRevision(for: id) else { return false }
        guard send(["type": membership == .onair ? "stage" : "backstage", "id": id.uuidString.lowercased(), "targetGeneration": generation.uuidString.lowercased()]) else { return false }
        membershipCommands[id, default: []].append(.init(generation: generation, membership: membership, revision: revision))
        return true
    }
    /// The Worker emits one ordered admitted receipt for each stage/backstage
    /// request. Include requests already in flight so an earlier stage receipt
    /// cannot acknowledge a later intent after a Backstage reversal.
    func nextMembershipReceiptRevision(for id: UUID) -> UInt64? {
        guard snapshot.phase == .connected, admittedGenerations[id] != nil, !revoked.contains(id),
              let member = snapshot.members.first(where: { $0.id == id }),
              membershipCommands.values.reduce(0, { $0 + $1.count }) < 32 else { return nil }
        let previous = membershipCommands[id]?.last?.revision ?? member.membershipRevision
        return previous < UInt64.max ? previous + 1 : nil
    }
    @discardableResult func remove(_ id: UUID) -> Bool {
        guard snapshot.phase == .connected, let generation = snapshot.members.first(where: { $0.id == id })?.connectionGeneration else { return false }
        // Authority closes synchronously even if the server acknowledgment is
        // late or absent. An old admitted/SDP response cannot resurrect it.
        revoked.insert(id); admittedGenerations[id] = nil; membershipCommands[id] = nil
        if pendingAdmission == id { pendingAdmission = nil }
        dropPeer(id)
        return send(["type": "revoke", "id": id.uuidString.lowercased(), "targetGeneration": generation.uuidString.lowercased()])
    }
    @discardableResult func setLocked(_ value: Bool) -> Bool { send(["type": "lock", "locked": value]) }
    @discardableResult func reportStatus(program: Bool, recording: Bool) -> Bool {
        send(["type": "status", "program": program, "recording": recording])
    }
    @discardableResult func approveScreen(_ approved: Bool, guest id: UUID) -> Bool {
        guard let peer = peers[id], let host = peer.host else { return false }
        if approved {
            guard snapshot.phase == .connected,
                  snapshot.members.first(where: { $0.id == id })?.media == .ready else { return false }
        }
        let sent = host.approveScreen(approved)
        updateMember(id) { $0.screenApproved = sent && approved; if !$0.screenApproved { $0.screenSharing = false } }
        return sent
    }
    /// The UI/manager must compare the entire returned context immediately
    /// before granting local routing. Service membership alone grants nothing.
    func readyPeerLease(for guest: UUID) -> NativeInterviewPeerLease? {
        guard snapshot.phase == .connected, let peer = peers[guest], peer.host != nil,
              snapshot.members.first(where: { $0.id == guest })?.media == .ready else { return nil }
        return peer.context
    }
    func privateMessageConnectionOpen(context: NativeInterviewPeerLease) -> Bool {
        guard readyPeerLease(for: context.receive.peerID) == context,
              let peer = peers[context.receive.peerID], peer.controlOpen,
              peer.host?.supportsPrivateMessages == true else { return false }
        return true
    }
    func canSendPrivateMessage(context: NativeInterviewPeerLease) -> Bool {
        privateMessageConnectionOpen(context: context) && pendingPrivateMessages.count < 8
    }
    func canSetProgramReturn(context: NativeInterviewPeerLease) -> Bool {
        readyPeerLease(for: context.receive.peerID) == context && peers[context.receive.peerID]?.host?.supportsProgramReturn == true
    }
    func canSetPublicChatReturn(_ enabled: Bool, context: NativeInterviewPeerLease) -> Bool {
        guard let peer = peers[context.receive.peerID], peer.context == context else { return false }
        if !enabled { return true }
        guard readyPeerLease(for: context.receive.peerID) == context, peer.controlOpen,
              peer.host?.supportsPublicChat == true else { return false }
        if peer.publicFeed != nil { return true }
        if let began = peer.publicEnableStart, began.duration(to: .now) < .seconds(1) { return peer.publicEnables < 2 }
        return true
    }
    @discardableResult func setPublicChatReturn(_ enabled: Bool, context: NativeInterviewPeerLease,
        adapters: [String: String] = [:], sources: [GuestPublicChatSource] = [], sourcesTruncated: Bool = false) -> Bool {
        guard canSetPublicChatReturn(enabled, context: context), let peer = peers[context.receive.peerID] else { return false }
        if !enabled {
            guard let feed = peer.publicFeed else { return true }
            peer.publicFeed = nil
            let sent = peer.host?.sendPublicChat(.state(feed: feed.id, enabled: false, reset: feed.reset,
                sequence: feed.sequence, dropped: feed.dropped, adapters: [:], sources: [], sourcesTruncated: false), lowPriority: false) == true
            updateMember(context.receive.peerID) { $0.publicChat = sent ? .off : .offUnconfirmed }
            return true
        }
        if peer.publicFeed != nil { return true }
        let now = ContinuousClock.now
        if peer.publicEnableStart.map({ $0.duration(to: now) >= .seconds(1) }) ?? true {
            peer.publicEnableStart = now; peer.publicEnables = 0
        }
        guard peer.publicEnables < 2 else { return false }; peer.publicEnables += 1
        let feed = PublicFeed()
        guard peer.host?.sendPublicChat(.state(feed: feed.id, enabled: true, reset: 0, sequence: 0, dropped: 0,
            adapters: adapters, sources: sources, sourcesTruncated: sourcesTruncated), lowPriority: false) == true else { return false }
        peer.publicFeed = feed
        updateMember(context.receive.peerID) { $0.publicChat = .sharing; $0.publicChatDropped = 0 }
        return true
    }
    func sendPublicChat(_ entry: GuestPublicChatEntry?, context: NativeInterviewPeerLease) {
        guard let peer = peers[context.receive.peerID], peer.context == context, let feed = peer.publicFeed else { return }
        guard feed.sequence < UInt32.max else { _ = setPublicChatReturn(false, context: context); return }
        feed.sequence += 1
        if let entry, feed.maySend(), readyPeerLease(for: context.receive.peerID) == context, peer.controlOpen,
           peer.host?.sendPublicChat(.message(feed: feed.id, reset: feed.reset, sequence: feed.sequence,
                dropped: feed.dropped, entry: entry), lowPriority: true) == true {} else { feed.omit() }
        updateMember(context.receive.peerID) { $0.publicChatDropped = feed.dropped }
    }
    func refreshPublicChat(context: NativeInterviewPeerLease, adapters: [String: String],
        sources: [GuestPublicChatSource], sourcesTruncated: Bool) {
        guard let peer = peers[context.receive.peerID], peer.context == context, peer.controlOpen,
              let feed = peer.publicFeed, feed.maySend(state: true) else { return }
        _ = peer.host?.sendPublicChat(.state(feed: feed.id, enabled: true, reset: feed.reset,
            sequence: feed.sequence, dropped: feed.dropped, adapters: adapters, sources: sources,
            sourcesTruncated: sourcesTruncated), lowPriority: true)
    }
    func clearPublicChat(context: NativeInterviewPeerLease) {
        guard let peer = peers[context.receive.peerID], peer.context == context, let feed = peer.publicFeed else { return }
        guard feed.reset < UInt32.max else { _ = setPublicChatReturn(false, context: context); return }
        feed.reset += 1 // Carried by every later frame; content is never retried.
    }
    @discardableResult func setProgramReturn(_ enabled: Bool, context: NativeInterviewPeerLease) -> Bool {
        guard canSetProgramReturn(context: context) else { return false }
        return peers[context.receive.peerID]?.host?.setProgramReturnEnabled(enabled) == true
    }
    @discardableResult func selectReturnVideoSource(_ source: NativeInterviewReturnVideoSource, context: NativeInterviewPeerLease) -> Bool {
        guard canSetProgramReturn(context: context) else { return false }
        return peers[context.receive.peerID]?.host?.selectReturnVideoSource(source) == true
    }
    @discardableResult func sendPrivateMessage(_ text: String, context: NativeInterviewPeerLease) -> Bool {
        guard NativeInterviewPrivateEnvelope.validText(text), canSendPrivateMessage(context: context),
              let host = peers[context.receive.peerID]?.host else { return false }
        let now = ContinuousClock.now
        if privateSendStart.map({ $0.duration(to: now) >= .seconds(1) }) ?? true { privateSendStart = now; privateSendCount = 0 }
        guard privateSendCount < 8 else { return false }; privateSendCount += 1
        let id = UUID()
        guard host.sendPrivateControl(.message(id: id, text: text)) else { return false }
        appendPrivateMessage(.init(id: id, fromGuest: false, text: text, delivery: .pending))
        pendingPrivateMessages[id] = now.advanced(by: min(.seconds(10), max(.milliseconds(100), privateMessageTimeout)))
        if privateMessageExpiry == nil {
            privateMessageExpiry = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(100))
                    guard !Task.isCancelled, let self else { return }
                    let expired = self.pendingPrivateMessages.filter { $0.value <= ContinuousClock.now }.map(\.key)
                    for id in expired {
                        self.pendingPrivateMessages[id] = nil
                        if let index = self.privateMessages.firstIndex(where: { $0.id == id && !$0.fromGuest }) {
                            self.privateMessages[index].delivery = .unknown
                        }
                    }
                    if self.pendingPrivateMessages.isEmpty { self.privateMessageExpiry = nil; return }
                }
            }
        }
        return true
    }
    private func appendPrivateMessage(_ message: NativeInterviewPrivateMessage) {
        if privateMessages.count >= 64 {
            guard let index = privateMessages.firstIndex(where: { pendingPrivateMessages[$0.id] == nil }) else { return }
            privateMessages.remove(at: index)
        }
        privateMessages.append(message)
    }
    private func clearPrivateMessages() {
        privateMessageExpiry?.cancel(); privateMessageExpiry = nil
        pendingPrivateMessages.removeAll(); privateMessages.removeAll()
        privateSendStart = nil; privateSendCount = 0
    }
    func controllerRosterLease(for guest: UUID) -> NativeInterviewRosterLease? {
        guard snapshot.phase == .connected, let room = snapshot.room, let hostGeneration,
              let member = snapshot.members.first(where: { $0.id == guest }), let generation = member.connectionGeneration else { return nil }
        return .init(room: room, hostGeneration: hostGeneration, guest: guest, guestGeneration: generation)
    }
    func currentPeerLease(for guest: UUID) -> NativeInterviewPeerLease? {
        guard snapshot.phase == .connected, !revoked.contains(guest) else { return nil }
        return peers[guest]?.context
    }
    @discardableResult func restartMedia(_ id: UUID) -> Bool {
        guard snapshot.phase == .connected, let generation = admittedGenerations[id], !revoked.contains(id),
              occupiedMedia.count < 2 else { return false }
        dropPeer(id)
        _ = send(["type": "signal", "to": id.uuidString.lowercased(),
                  "targetGeneration": generation.uuidString.lowercased(), "kind": "reset", "payload": "{}"])
        return beginPeer(id, generation: generation)
    }

    /// Stop local media first, then observe the service's actual ended receipt.
    func end() {
        guard snapshot.phase == .connected else { return }
        for id in Array(peers.keys) { dropPeer(id) }
        let sent = send(["type": "end"])
        snapshot.phase = .ending
        if !sent { retireConnection(wipe: true); snapshot.phase = .ended; snapshot.failure = .uncertainMutation; return }
        let current = epoch
        endingDeadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self, self.epoch == current, self.snapshot.phase == .ending else { return }
            self.retireConnection(wipe: true); self.snapshot.phase = .ended; self.snapshot.failure = .uncertainMutation
        }
    }
    func endUsingOperatorAuthorization() async throws {
        guard !closed, let id = snapshot.room, occupiedRequests.count < 2 else { throw NativeInterviewError.busy }
        let attempt = UUID(); occupiedRequests.insert(attempt); defer { occupiedRequests.remove(attempt) }
        retireConnection(wipe: true); let current = epoch; snapshot.phase = .ending
        do {
            try await service.endRoom(id); try requireCurrent(current)
            snapshot.phase = .ended; snapshot.failure = nil
        } catch {
            if epoch == current && !closed { snapshot.phase = .ended; snapshot.failure = safe(error) }
            throw safe(error)
        }
    }

    private func receive(_ text: String, epoch current: UUID) throws {
        guard current == epoch, let data = text.data(using: .utf8) else { return }
        let object = try NativeInterviewWire.object(data)
        let delivery = try NativeInterviewWire.number(object["delivery"])
        guard delivery > 0, delivery.rounded() == delivery, delivery <= 9_007_199_254_740_991 else {
            throw NativeInterviewError.malformed
        }
        // ACK before any asynchronous factory, TURN, SDP or candidate work.
        guard send(["type": "ack", "delivery": Int64(delivery)], acknowledgment: true, connecting: true) else {
            throw NativeInterviewError.capacity
        }
        guard let type = object["type"] as? String else { throw NativeInterviewError.malformed }
        if type == "ended" {
            retireConnection(wipe: true); snapshot.phase = .ended; snapshot.failure = nil; return
        }
        if snapshot.phase == .ending { return }
        switch type {
        case "welcome":
            guard snapshot.phase == .connecting, hostGeneration == nil,
                  let room, object["role"] as? String == "host",
                  try NativeInterviewWire.id(object["id"]) == room.host.id,
                  try NativeInterviewWire.number(object["expires"]) / 1_000 == room.expires.timeIntervalSince1970,
                  room.expires > clock() else { throw NativeInterviewError.authorization }
            hostGeneration = try NativeInterviewWire.id(object["generation"])
            snapshot.phase = .connected; connectionDeadline?.cancel(); scheduleExpiry()
        case "roster":
            guard let values = object["peers"] as? [[String: Any]], values.count <= 11 else { throw NativeInterviewError.malformed }
            let locked = try NativeInterviewWire.boolean(object["locked"])
            let program = try NativeInterviewWire.boolean(object["program"])
            let recording = try NativeInterviewWire.boolean(object["recording"])
            var members: [NativeInterviewMember] = [], seen: Set<UUID> = []
            for value in values {
                let id = try NativeInterviewWire.id(value["id"])
                guard seen.insert(id).inserted, let role = value["role"] as? String, ["host", "guest"].contains(role),
                      let name = value["name"] as? String, name.utf16.count <= 80,
                      let text = value["state"] as? String, let state = NativeInterviewMembership(rawValue: text) else {
                    throw NativeInterviewError.malformed
                }
                if role == "guest" {
                    var member = snapshot.members.first { $0.id == id } ?? .init(id: id, name: name, membership: state)
                    member = .init(id: id, name: name, membership: state, connectionGeneration: try value["generation"].map(NativeInterviewWire.id), media: member.media, returnAudio: member.returnAudio, returnVideo: member.returnVideo, returnVideoSource: member.returnVideoSource, returnVideoProfile: member.returnVideoProfile,
                                   publicChat: member.publicChat, publicChatDropped: member.publicChatDropped,
                                   screenApproved: member.screenApproved, screenSharing: member.screenSharing,
                                   membershipRevision: member.membershipRevision)
                    if state == .waiting {
                        member.media = .unavailable; member.returnAudio = .unavailable; member.returnVideo = .unavailable; member.returnVideoSource = .program; member.returnVideoProfile = .low; member.publicChat = .unavailable; member.publicChatDropped = 0; member.screenApproved = false; member.screenSharing = false
                    }
                    members.append(member)
                }
            }
            for id in Array(peers.keys) where !members.contains(where: { $0.id == id && $0.membership != .waiting }) { dropPeer(id) }
            for id in Array(admittedGenerations.keys) where !members.contains(where: { $0.id == id && $0.membership != .waiting }) {
                admittedGenerations[id] = nil
                membershipCommands[id] = nil
            }
            if let pendingAdmission {
                let generation = snapshot.members.first(where: { $0.id == pendingAdmission })?.connectionGeneration
                if !members.contains(where: { $0.id == pendingAdmission && $0.connectionGeneration == generation }) { self.pendingAdmission = nil }
            }
            snapshot.members = members
            snapshot.locked = locked; snapshot.program = program; snapshot.recording = recording
        case "admitted":
            guard snapshot.phase == .connected else { return }
            let id = try NativeInterviewWire.id(object["guest"]), generation = try NativeInterviewWire.id(object["guestGeneration"])
            guard !revoked.contains(id), snapshot.members.contains(where: { $0.id == id && $0.connectionGeneration == generation }),
                  let state = object["state"] as? String, let membership = NativeInterviewMembership(rawValue: state),
                  membership != .waiting else { return }
            let revision: UInt64?
            if pendingAdmission == id {
                pendingAdmission = nil
                let previous = snapshot.members.first(where: { $0.id == id })!.membershipRevision
                revision = previous < UInt64.max ? previous + 1 : nil
            } else if let command = membershipCommands[id]?.first, command.generation == generation {
                guard command.membership == membership else { throw NativeInterviewError.malformed }
                membershipCommands[id]?.removeFirst()
                if membershipCommands[id]?.isEmpty == true { membershipCommands[id] = nil }
                revision = command.revision
            } else {
                // Unsolicited membership metadata is not an acknowledgment of
                // any local command. A changed service generation retires the
                // old request queue along with its media authority.
                if admittedGenerations[id] != generation { membershipCommands[id] = nil }
                revision = nil
            }
            admittedGenerations[id] = generation
            updateMember(id) {
                $0.membership = membership
                if let revision { $0.membershipRevision = revision }
            }
            if peers[id]?.context.guestGeneration != generation {
                dropPeer(id); _ = beginPeer(id, generation: generation)
            }
        case "signal":
            let id = try NativeInterviewWire.id(object["from"])
            guard let peer = peers[id], !revoked.contains(id),
                  try NativeInterviewWire.id(object["generation"]) == peer.context.guestGeneration,
                  try NativeInterviewWire.id(object["targetGeneration"]) == hostGeneration,
                  let kind = object["kind"] as? String, let payload = object["payload"] as? String else { return }
            let signal: NativeInterviewSignal
            do {
                guard let decoded = try NativeInterviewWire.signal(kind: kind, payload: payload,
                    expectedNegotiation: peer.context.receive.negotiation) else { return }
                signal = decoded
            }
            catch { failPeer(id, safe(error)); return }
            if peer.host == nil {
                guard peer.incoming.count < 32, peer.incomingBytes + payload.utf8.count <= 196_608 else {
                    failPeer(id, .capacity); return
                }
                peer.incoming.append((signal, payload.utf8.count)); peer.incomingBytes += payload.utf8.count
            } else { accept(signal, peer: peer) }
        case "error":
            pendingAdmission = nil; snapshot.failure = .authorization
        case "pong": break
        default: throw NativeInterviewError.malformed
        }
    }

    private func beginPeer(_ id: UUID, generation: UUID) -> Bool {
        guard peers.isEmpty, let room, let hostGeneration, snapshot.phase == .connected,
              occupiedMedia.count < 2, slots.count < 128 || slots[id] != nil,
              localGeneration < UInt64.max else { updateMember(id) { $0.media = .failed }; return false }
        let issuedGeneration: UInt64
        if let nextGeneration {
            guard let allocated = nextGeneration(), allocated > localGeneration else {
                updateMember(id) { $0.media = .failed }; snapshot.failure = .capacity; return false
            }
            issuedGeneration = allocated
        } else { issuedGeneration = localGeneration + 1 }
        localGeneration = issuedGeneration
        let slot: UUID
        if let slotForGuest {
            guard let chosen = slotForGuest(id) else {
                updateMember(id) { $0.media = .failed }; snapshot.failure = .capacity; return false
            }
            slot = chosen
        } else { slot = slots[id] ?? UUID() }
        slots[id] = slot
        let context = NativeInterviewPeerLease(room: room.id, hostGeneration: hostGeneration, guestGeneration: generation,
            receive: .init(slot: slot, peerID: id, negotiation: UUID(), generation: localGeneration))
        let current = epoch
        let mailbox = NativeInterviewMediaMailbox { [weak self] events, overflow in
            guard let self, self.epoch == current, self.peers[id]?.context == context else { return }
            if overflow { self.failPeer(id, .capacity); return }
            for event in events { self.media(event, id: id, context: context) }
        }
        let peer = Peer(context: context, mailbox: mailbox); peers[id] = peer
        snapshot.failure = nil
        guard let factory else { updateMember(id) { $0.media = .unavailable }; return true }
        updateMember(id) { $0.media = .preparing }
        let attempt = UUID(); occupiedMedia.insert(attempt)
        setMediaDeadline(peer, after: mediaPreparationTimeout, epoch: current)
        peer.preparation = Task { [weak self] in
            guard let self else { return }
            defer { self.occupiedMedia.remove(attempt) }
            do {
                let relay = try await self.relayConfiguration(epoch: current)
                try self.requireCurrent(current)
                guard self.peers[id] === peer else { throw NativeInterviewError.changed }
                let host = try await factory.makeHost(context: context, relay: relay, events: { mailbox.append($0) })
                guard current == self.epoch, !self.closed, self.peers[id] === peer, !Task.isCancelled else {
                    host.retire(); throw NativeInterviewError.changed
                }
                peer.host = host
                // If a background TURN refresh completed while `makeHost` was
                // suspended, sync both the adapter and session expiry to it now.
                let effectiveRelay = (self.relay.map { $0.expires > relay.expires ? $0 : relay }) ?? relay
                if effectiveRelay.expires > relay.expires {
                    host.updateRelay(effectiveRelay)
                }
                try host.startHost()
                self.updateMember(id) { $0.media = .negotiating }
                self.setMediaDeadline(peer, after: self.negotiationTimeout, epoch: current)
                let queued = peer.incoming; peer.incoming.removeAll(); peer.incomingBytes = 0
                for (signal, _) in queued { self.accept(signal, peer: peer) }
                self.schedulePeerExpiry(peer, id: id, expires: effectiveRelay.expires, epoch: current)
            } catch {
                if self.epoch == current, self.peers[id] === peer { self.failPeer(id, self.safe(error)) }
            }
        }
        return true
    }
    private func schedulePeerExpiry(_ peer: Peer, id: UUID, expires: Date, epoch current: UUID) {
        peer.expiry?.cancel()
        peer.expiryGeneration &+= 1
        let generation = peer.expiryGeneration
        peer.expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, expires.timeIntervalSince(self?.clock() ?? Date())))) }
            catch { return }
            guard !Task.isCancelled, let self, self.epoch == current, self.peers[id] === peer,
                  peer.expiryGeneration == generation else { return }
            // If fresh TURN credentials were already obtained before this deadline,
            // extend both the adapter and session expiry instead of terminating an
            // active guest call.
            if let latest = self.relay, latest.expires > expires {
                peer.host?.updateRelay(latest)
                self.schedulePeerExpiry(peer, id: id, expires: latest.expires, epoch: current)
                return
            }
            self.failPeer(id, .expired)
        }
    }
    private func media(_ event: NativeInterviewMediaEvent, id: UUID, context: NativeInterviewPeerLease) {
        guard let peer = peers[id], peer.context == context, snapshot.phase == .connected else { return }
        switch event {
        case .offer(let sdp, let media):
            guard !peer.offered, NativeInterviewWire.validSDP(sdp) else { failPeer(id, .malformed); return }
            peer.media = media
            guard signal(peer, kind: "offer", payload: ["description": ["type": "offer", "sdp": sdp],
                "media": ["audio": media.audio, "camera": media.camera, "screen": media.screen]]) else { failPeer(id, .capacity); return }
            peer.offered = true
            let candidates = peer.outbound; peer.outbound.removeAll(); peer.outboundBytes = 0
            for candidate in candidates { outbound(candidate, peer: peer) }
        case .candidate(let value, let mid):
            guard let candidate = try? NativeInterviewICECandidate(value: value, mid: mid) else { failPeer(id, .malformed); return }
            if peer.offered { outbound(candidate, peer: peer) }
            else {
                guard peer.outbound.count < 128, peer.outboundBytes + value.utf8.count + mid.utf8.count <= 196_608 else { failPeer(id, .capacity); return }
                peer.outbound.append(candidate); peer.outboundBytes += value.utf8.count + mid.utf8.count
            }
        case .ready:
            guard peer.offered, peer.answered else { failPeer(id, .malformed); return }
            peer.deadline?.cancel(); peer.deadline = nil
            updateMember(id) { $0.media = .ready; $0.publicChat = peer.publicFeed != nil ? .sharing : peer.host?.supportsPublicChat == true ? .off : .unavailable }
            if peer.host?.supportsPrivateMessages == true { _ = peer.host?.sendPrivateControl(.availability(true)) }
        case .returnAudio(let value): updateMember(id) { $0.returnAudio = value }
        case .returnVideo(let value): updateMember(id) { $0.returnVideo = value }
        case .returnVideoProfile(let profile): updateMember(id) { $0.returnVideoProfile = profile }
        case .returnVideoSource(let source): updateMember(id) { $0.returnVideoSource = source; $0.returnVideo = .off }
        case .screenSharing(let value): updateMember(id) { $0.screenSharing = value && $0.screenApproved }
        case .privateControl(let envelope):
            guard readyPeerLease(for: id) == context, peer.controlOpen else { return }
            switch envelope {
            case .availability: return // Browser cannot alter host capability.
            case .message(let messageID, let text):
                guard NativeInterviewPrivateEnvelope.validText(text) else { return }
                guard !privateMessages.contains(where: { $0.id == messageID && !$0.fromGuest }) else { return }
                if !privateMessages.contains(where: { $0.id == messageID && $0.fromGuest }) {
                    appendPrivateMessage(.init(id: messageID, fromGuest: true, text: text, delivery: .received))
                }
                _ = peer.host?.sendPrivateControl(.acknowledgment(id: messageID))
            case .acknowledgment(let messageID):
                // Timeout remains unknown; a stale/unsolicited receipt grants
                // no history or authority and never causes a resend.
                guard let deadline = pendingPrivateMessages.removeValue(forKey: messageID),
                      let index = privateMessages.firstIndex(where: { $0.id == messageID && !$0.fromGuest }) else { return }
                privateMessages[index].delivery = deadline > ContinuousClock.now ? .received : .unknown
            }
        case .controlClosed:
            peer.controlOpen = false; peer.publicFeed = nil; clearPrivateMessages()
            updateMember(id) { $0.screenApproved = false; $0.screenSharing = false; $0.returnAudio = .unavailable; $0.returnVideo = .unavailable; $0.publicChat = .unavailable }
        case .failed(let failure): failPeer(id, failure)
        }
    }
    private func setMediaDeadline(_ peer: Peer, after timeout: Duration, epoch current: UUID) {
        peer.deadline?.cancel()
        peer.deadline = Task { [weak self, weak peer] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard let self, let peer, self.epoch == current,
                  self.peers[peer.context.receive.peerID] === peer else { return }
            self.failPeer(peer.context.receive.peerID, .timeout)
        }
    }
    private func accept(_ signal: NativeInterviewSignal, peer: Peer) {
        guard peers[peer.context.receive.peerID] === peer, let host = peer.host else { return }
        switch signal {
        case .reset: failPeer(peer.context.receive.peerID, .changed)
        case .answer(let negotiation, let sdp):
            guard negotiation == peer.context.receive.negotiation, peer.offered, !peer.answered else { return }
            do {
                try host.acceptAnswer(sdp); peer.answered = true
                let candidates = peer.candidates; peer.candidates.removeAll(); peer.candidateBytes = 0
                for candidate in candidates { apply(candidate, host: host) }
            } catch { failPeer(peer.context.receive.peerID, safe(error)) }
        case .candidate(let negotiation, let candidate):
            guard negotiation == peer.context.receive.negotiation, peer.offered else { return }
            if peer.answered { apply(candidate, host: host) }
            else {
                guard peer.candidates.count < 128, peer.candidateBytes + candidate.value.utf8.count + candidate.mid.utf8.count <= 196_608 else {
                    failPeer(peer.context.receive.peerID, .capacity); return
                }
                peer.candidates.append(candidate); peer.candidateBytes += candidate.value.utf8.count + candidate.mid.utf8.count
            }
        }
    }
    private func apply(_ candidate: NativeInterviewICECandidate, host: any NativeInterviewMediaHost) {
        do { try host.acceptCandidate(candidate.value, mid: candidate.mid) }
        catch { snapshot.failure = safe(error) } // Candidate failure cannot suppress a valid answer.
    }
    private func outbound(_ candidate: NativeInterviewICECandidate, peer: Peer) {
        if !signal(peer, kind: "candidate", payload: ["candidate": ["candidate": candidate.value, "sdpMid": candidate.mid]]) {
            failPeer(peer.context.receive.peerID, .capacity)
        }
    }
    private func signal(_ peer: Peer, kind: String, payload: [String: Any]) -> Bool {
        guard peers[peer.context.receive.peerID] === peer else { return false }
        var payload = payload; payload["negotiation"] = peer.context.receive.negotiation.uuidString.lowercased()
        guard let data = try? JSONSerialization.data(withJSONObject: payload), data.count <= 60_000,
              let text = String(data: data, encoding: .utf8) else { return false }
        return send(["type": "signal", "to": peer.context.receive.peerID.uuidString.lowercased(),
                     "targetGeneration": peer.context.guestGeneration.uuidString.lowercased(), "kind": kind, "payload": text])
    }

    private func relayConfiguration(epoch current: UUID, force: Bool = false) async throws -> NativeInterviewRelayConfiguration {
        if !force, let relay, relay.expires > clock(), relay.refreshAt > clock() {
            if relayRefreshTask == nil || relayRefreshEpoch != current {
                scheduleRelayRefresh(after: relay.refreshAt, expires: relay.expires, epoch: current)
            }
            return relay
        }
        if let relayRequest {
            guard relayRequestEpoch == current else { throw NativeInterviewError.busy }
            let value = try await relayRequest.value; try requireCurrent(current); return value
        }
        guard let room, snapshot.phase == .connected else { throw NativeInterviewError.changed }
        let task = Task { [service] in try await service.relay(room: room.id, host: room.host) }
        relayRequest = task; relayRequestEpoch = current
        defer { relayRequest = nil; relayRequestEpoch = nil }
        let value = try await task.value; try requireCurrent(current)
        guard value.expires > clock(), value.refreshAt > clock() else { throw NativeInterviewError.expired }
        relay = value
        for (peerID, activePeer) in peers where activePeer.host != nil {
            activePeer.host?.updateRelay(value)
            schedulePeerExpiry(activePeer, id: peerID, expires: value.expires, epoch: current)
        }
        scheduleRelayRefresh(after: value.refreshAt, expires: value.expires, epoch: current)
        return value
    }
    private func scheduleRelayRefresh(after refreshAt: Date, expires: Date, epoch current: UUID) {
        relayRefreshTask?.cancel()
        let ticket = UUID()
        relayRefreshID = ticket
        relayRefreshEpoch = current
        relayRefreshTask = Task { [weak self] in
            defer {
                if let self, self.relayRefreshID == ticket {
                    self.relayRefreshTask = nil
                    self.relayRefreshID = nil
                    self.relayRefreshEpoch = nil
                }
            }
            do { try await Task.sleep(for: .seconds(max(0, refreshAt.timeIntervalSince(self?.clock() ?? Date())))) }
            catch { return }
            guard !Task.isCancelled, let self, self.epoch == current, self.snapshot.phase == .connected else { return }
            do { _ = try await self.relayConfiguration(epoch: current, force: true) }
            catch {
                guard !Task.isCancelled, self.epoch == current else { return }
                self.snapshot.failure = self.safe(error)
                // Retry once per 60s TURN rate-limit window while credentials
                // remain unexpired so a single transient blip does not kill the call.
                if self.snapshot.phase == .connected, expires.timeIntervalSince(self.clock()) > 60 {
                    self.scheduleRelayRefresh(after: self.clock().addingTimeInterval(60), expires: expires, epoch: current)
                }
            }
        }
    }
    private func send(_ object: [String: Any], acknowledgment: Bool = false, connecting: Bool = false) -> Bool {
        guard !closed, connecting || snapshot.phase == .connected, let socket,
              let data = try? JSONSerialization.data(withJSONObject: object), data.count <= 60_000,
              let text = String(data: data, encoding: .utf8) else { return false }
        return socket.send(text, acknowledgment: acknowledgment)
    }
    private func scheduleExpiry() {
        expiryTask?.cancel(); guard let room else { return }
        expiryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, room.expires.timeIntervalSince(self?.clock() ?? Date()))))
            guard !Task.isCancelled, let self, self.room?.id == room.id else { return }
            self.retireConnection(wipe: true); self.snapshot.phase = .expired; self.snapshot.failure = .expired
        }
    }
    private func disconnected(code: Int?, failure: NativeInterviewError) {
        let terminal = [4000, 4001, 4003].contains(code ?? 0)
        retireConnection(wipe: terminal); snapshot.phase = terminal ? .ended : .disconnected
        snapshot.failure = failure
        if !terminal { scheduleExpiry() }
    }
    private func retireConnection(wipe: Bool) {
        epoch = UUID(); receiveTask?.cancel(); connectionDeadline?.cancel(); endingDeadline?.cancel()
        expiryTask?.cancel(); relayRefreshTask?.cancel(); relayRefreshTask = nil; relayRefreshID = nil; relayRefreshEpoch = nil; relayRequest?.cancel()
        socket?.close(); socket = nil; hostGeneration = nil; pendingAdmission = nil; admittedGenerations.removeAll()
        membershipCommands.removeAll()
        for id in Array(peers.keys) { dropPeer(id) }
        snapshot.members.removeAll(); snapshot.program = false; snapshot.recording = false; snapshot.locked = false
        if wipe { room = nil; relay = nil; slots.removeAll(); revoked.removeAll() }
        // The actual relay read remains retained until its task returns.
    }
    private func dropPeer(_ id: UUID) {
        clearPrivateMessages()
        peers.removeValue(forKey: id)?.retire()
        updateMember(id) { $0.media = .unavailable; $0.returnAudio = .unavailable; $0.returnVideo = .unavailable; $0.returnVideoSource = .program; $0.returnVideoProfile = .low; $0.publicChat = .unavailable; $0.publicChatDropped = 0; $0.screenApproved = false; $0.screenSharing = false }
    }
    private func failPeer(_ id: UUID, _ failure: NativeInterviewError) {
        dropPeer(id); updateMember(id) { $0.media = .failed }; snapshot.failure = failure
    }
    private func updateMember(_ id: UUID, _ update: (inout NativeInterviewMember) -> Void) {
        if let index = snapshot.members.firstIndex(where: { $0.id == id }) { update(&snapshot.members[index]) }
    }
    private func requireCurrent(_ current: UUID) throws {
        guard current == epoch, !closed, !Task.isCancelled else { throw NativeInterviewError.changed }
    }
    private func safe(_ error: any Error) -> NativeInterviewError {
        if let error = error as? NativeInterviewError { return error }
        return error is CancellationError ? .cancelled : .transport
    }
    var occupiedMediaPreparationCount: Int { occupiedMedia.count }
}

/// Native callback threads retain bounded work and schedule one actor drain.
/// They never create an unbounded Task for each SDP/ICE/control callback.
private final class NativeInterviewMediaMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [NativeInterviewMediaEvent] = []
    private var bytes = 0, working = false, closed = false, overflow = false
    private let consume: @MainActor @Sendable ([NativeInterviewMediaEvent], Bool) -> Void
    init(consume: @escaping @MainActor @Sendable ([NativeInterviewMediaEvent], Bool) -> Void) { self.consume = consume }
    func append(_ event: NativeInterviewMediaEvent) -> Bool {
        lock.lock()
        guard !closed else { lock.unlock(); return false }
        if case .privateControl = event {
            let privateCount = events.reduce(0) { count, value in
                if case .privateControl = value { return count + 1 }; return count
            }
            // Private traffic is droppable and cannot overflow or retire media.
            guard privateCount < 8, events.count < 32, bytes + event.byteCount <= 196_608 else { lock.unlock(); return true }
        }
        while events.count >= 32 || bytes + event.byteCount > 196_608 {
            guard let index = events.firstIndex(where: { if case .privateControl = $0 { return true }; return false }) else { break }
            bytes -= events.remove(at: index).byteCount
        }
        let accepted = events.count < 32 && bytes + event.byteCount <= 196_608
        if accepted { events.append(event); bytes += event.byteCount } else { overflow = true }
        let start = !working; working = true; lock.unlock()
        if start { Task { @MainActor [weak self] in self?.drain() } }
        return accepted
    }
    @MainActor private func drain() {
        let batch = take()
        consume(batch.0, batch.1)
    }
    private func take() -> ([NativeInterviewMediaEvent], Bool) {
        lock.lock(); defer { lock.unlock() }
        let result = (events, overflow)
        events.removeAll(); bytes = 0; working = false; overflow = false
        return closed ? ([], false) : result
    }
    func close() { lock.lock(); closed = true; events.removeAll(); bytes = 0; lock.unlock() }
}
