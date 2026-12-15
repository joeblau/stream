import Foundation
import CryptoKit

enum StudioChatMessageIdentity {
    private static let lock = NSLock()
    private static let encoder = JSONEncoder()

    static func make(provider: String, messageID: String) -> String {
        let data: Data = lock.withLock {
            try! encoder.encode([provider.lowercased(), messageID])
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// These labels come only from the existing allowlisted public decoders.
/// Text preserves Unicode emoji; an emote label requires provider fragments.
/// No remote artwork, price, reaction count or viewer metric is inferred.
enum StudioAudienceEventKind: String, CaseIterable, Codable, Sendable {
    case text = "Text", emotes = "Emotes", superChat = "Super Chat", superSticker = "Super Sticker"
    case membership = "Membership", milestone = "Milestone", gift = "Gift"

    var supportsAlert: Bool { self != .text }
    /// Ordered audience event types exposed under the sidebar Alerts filter.
    static let alertKinds: [StudioAudienceEventKind] = [
        .superChat, .superSticker, .membership, .milestone, .gift, .emotes
    ]
    var symbol: String {
        switch self {
        case .text: "text.bubble"
        case .emotes: "face.smiling"
        case .superChat: "bubble.left.and.text.bubble.right"
        case .superSticker: "star.bubble"
        case .membership: "person.badge.plus"
        case .milestone: "flag"
        case .gift: "gift"
        }
    }
    var defaultStyle: StudioAudienceEventStyle {
        switch self {
        case .text: .neutral
        case .emotes: .teal
        case .superChat, .superSticker: .gold
        case .membership, .milestone, .gift: .violet
        }
    }
}

/// Fixed local text-card palettes keep event styling bounded and portable.
enum StudioAudienceEventStyle: String, CaseIterable, Codable, Sendable {
    case neutral = "Neutral", gold = "Gold", violet = "Violet", teal = "Teal"
    var foreground: String {
        switch self {
        case .neutral: "#FFFFFF"
        case .gold: "#FFE29A"
        case .violet: "#E7D5FF"
        case .teal: "#B7F4E7"
        }
    }
    var background: String {
        switch self {
        case .neutral: "#171717F2"
        case .gold: "#392A10F2"
        case .violet: "#2E1C48F2"
        case .teal: "#103B34F2"
        }
    }
}
/// Exact provider fragment identity only; no URL or image capability is inferred.
struct StudioChatStaticEmote: Equatable, Codable, Sendable {
    let id: String, setID: String, label: String
    static func validID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 && value.unicodeScalars.allSatisfy {
            (48...57).contains($0.value) || (65...90).contains($0.value) || (97...122).contains($0.value) || $0 == "_" || $0 == "-"
        }
    }
    var valid: Bool { Self.validID(id) && Self.validID(setID) && !label.isEmpty && label.utf8.count <= 256
        && !label.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) } }
}

/// Public provider message IDs are independent of adapter/socket identity.
struct StudioChatMessage: Identifiable, Equatable, Codable, Sendable {
    let id: String
    let connectionID: String
    let platform: String
    let author: String
    let roles: [String]
    let text: String
    let timestamp: Date
    let timestampIsReceiptTime: Bool
    let kind: String
    let avatarURL: URL?
    var staticEmote: StudioChatStaticEmote? = nil
    var audienceEvent: StudioAudienceEventKind? { .init(rawValue: kind) }
    var activity: StudioChatActivity { StudioChatActivity(kind: kind) }
}

/// Styling is chosen only from decoded event kinds. Plain public text remains
/// selectable and intact; no remote emote/sticker URL or amount is synthesized.
enum StudioChatActivity: String, Sendable {
    case text, emotes, support, membership, reaction
    init(kind: String) {
        switch kind {
        case "Emotes": self = .emotes
        case "Super Chat", "Super Sticker": self = .support
        case "Membership", "Milestone", "Gift": self = .membership
        case "Reaction": self = .reaction
        default: self = .text
        }
    }
    var symbol: String {
        switch self {
        case .text: "text.bubble"
        case .emotes: "face.smiling"
        case .support: "star.circle.fill"
        case .membership: "person.crop.circle.badge.checkmark"
        case .reaction: "heart.fill"
        }
    }
    var canPromoteAlert: Bool { self == .support || self == .membership || self == .reaction }
}

enum StudioChatAction: Sendable {
    case message(StudioChatMessage)
    case connection(id: String, uuid: String, platform: String, state: String, restreamIssue: StudioRestreamIssue? = nil)
    case closed(uuid: String)
    case heartbeat
    case removed(ids: [String])
}

/// Restream reports both inactive broadcasts and channel failures as "error".
/// Only documented reasons enter the model. Never display arbitrary server text.
/// https://developers.restream.io/chat/connections
enum StudioRestreamIssue: String, Sendable {
    case eventNotStarted = "event_not_started"
    case youtubeChatEnded = "youtube_livechat_ended"
    case youtubeBroadcastCompleted = "youtube_broadcast_completed"
    case facebookNotLive = "facebook_event_not_live"
    case expired = "restream_channel_connection_expired"
    case discordToken = "discord_invalid_refresh_token"
    case manualChannel = "channel_added_manually"
    case serviceError = "internal"
    case unknown

    var isWaitingForBroadcast: Bool {
        switch self {
        case .eventNotStarted, .youtubeChatEnded, .youtubeBroadcastCompleted, .facebookNotLive: true
        default: false
        }
    }

    func detail(for platform: String) -> String {
        switch self {
        case .eventNotStarted, .facebookNotLive:
            "\(platform) chat is waiting for a live broadcast through Restream."
        case .youtubeChatEnded, .youtubeBroadcastCompleted:
            "\(platform) chat ended. Waiting for the next live broadcast."
        case .expired:
            "\(platform) access expired. Reconnect the channel in Restream."
        case .discordToken:
            "Reconnect Discord in Restream Chat settings."
        case .manualChannel:
            "Restream can’t read chat for the manually added \(platform) channel."
        case .serviceError:
            "Restream had trouble connecting to \(platform) chat. Retry in Restream."
        case .unknown:
            "Restream can’t read \(platform) chat. Check the channel in Restream."
        }
    }
}

/// Documented public Restream events only. Unknown events and private whispers
/// are excluded. Raw envelopes, tokens and private messages never enter logs.
enum StudioRestreamDecoder {
    static func decode(_ data: Data, receivedAt: Date = Date()) -> StudioChatAction? {
        guard data.count <= 262_144,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let action = object["action"] as? String else { return nil }
        if action == "heartbeat" { return .heartbeat }
        guard let payload = object["payload"] as? [String: Any] else { return nil }
        if action == "connection_closed", let uuid = bounded(payload["connectionUuid"], limit: 256) {
            return .closed(uuid: uuid)
        }
        if action == "connection_info",
           let id = bounded(payload["connectionIdentifier"], limit: 256),
           let uuid = bounded(payload["connectionUuid"], limit: 256),
           let state = payload["status"] as? String,
           ["connecting", "connected", "error"].contains(state) {
            let issue: StudioRestreamIssue? = state == "error"
                ? bounded(payload["reason"], limit: 128).flatMap(StudioRestreamIssue.init(rawValue:)) ?? .unknown
                : nil
            return .connection(id: id, uuid: uuid, platform: platform(payload["eventSourceId"] as? Int),
                               state: state, restreamIssue: issue)
        }
        let seconds = object["timestamp"] as? Double
        let validTime = seconds.flatMap { $0.isFinite && $0 > 0 && $0 < 253_402_300_800 ? Date(timeIntervalSince1970: $0) : nil }
        if action == "reply_created" {
            guard let replyID = bounded(payload["replyUuid"], limit: 256), !replyID.isEmpty,
                  let text = bounded(payload["text"], limit: 16_384), !text.isEmpty,
                  let source = payload["eventSourceId"] as? Int,
                  let targets = payload["connectionIdentifiers"] as? [String] else { return nil }
            let connection = targets.count == 1 ? bounded(targets[0], limit: 256) : nil
            return .message(.init(id: StudioChatMessageIdentity.make(provider: "Restream reply", messageID: replyID),
                connectionID: connection ?? "restream", platform: "Restream", author: source == 1 ? "Restream.io" : "You",
                roles: ["Owner"], text: text, timestamp: validTime ?? receivedAt,
                timestampIsReceiptTime: validTime == nil, kind: "Text", avatarURL: nil))
        }
        guard action == "event", let event = payload["eventPayload"] as? [String: Any],
              let connection = bounded(payload["connectionIdentifier"], limit: 256),
              let type = payload["eventTypeId"] as? Int,
              let name = eventNames[type],
              let text = bounded(event["text"], limit: 16_384), !text.isEmpty,
              (event["contentModifiers"] as? [String: Any])?["whisper"] as? Bool != true else { return nil }
        let author = event["author"] as? [String: Any] ?? [:]
        let displayName = bounded(author["displayName"], limit: 512)
            ?? bounded(author["name"], limit: 512) ?? bounded(author["username"], limit: 512) ?? "Unknown author"
        // Restream eventIdentifier is explicitly not unique. When the provider
        // has no message identity, retain distinct deliveries instead of
        // conflating repeated messages by hashing their content.
        let providerID = bounded(event["liveChatMessageId"], limit: 512)
            ?? bounded(event["twitchMessageId"], limit: 512)
            ?? bounded(event["id"], limit: 512)
        let identity: String
        if let providerID, !providerID.isEmpty {
            identity = StudioChatMessageIdentity.make(provider: name.0, messageID: providerID)
        } else { identity = UUID().uuidString }
        var roles: [String] = []
        for (key, label) in [("isChatOwner", "Owner"), ("isChatModerator", "Moderator"), ("isChatSponsor", "Member"), ("isVerified", "Verified")] {
            if author[key] as? Bool == true { roles.append(label) }
        }
        if event["bot"] as? Bool == true { roles.append("Bot") }
        let avatar = bounded(author["avatar"] ?? author["picture"] ?? author["avatarUrl"], limit: 2048)
            .flatMap(URL.init(string:)).flatMap { $0.scheme == "https" && $0.user == nil && $0.password == nil ? $0 : nil }
        return .message(.init(id: identity, connectionID: connection, platform: name.0, author: displayName,
            roles: roles, text: text, timestamp: validTime ?? receivedAt, timestampIsReceiptTime: validTime == nil,
            kind: name.1, avatarURL: avatar))
    }

    private static func bounded(_ value: Any?, limit: Int) -> String? {
        guard let text = value as? String, text.utf8.count <= limit else { return nil }
        return text
    }
    private static let eventNames: [Int: (String, String)] = [
        1: ("Discord", "Text"), 2: ("DLive", "Text"), 4: ("Twitch", "Text"),
        5: ("YouTube", "Text"), 7: ("YouTube", "Super Chat"), 8: ("YouTube", "Super Sticker"),
        11: ("Facebook", "Text"), 13: ("Facebook", "Text"), 21: ("LinkedIn", "Text"),
        22: ("Trovo", "Text"), 23: ("YouTube", "Milestone"), 24: ("X", "Text"),
        25: ("Kick", "Text"), 28: ("YouTube", "Membership"), 29: ("YouTube", "Gift"), 32: ("Rumble", "Text")
    ]
    // Connection eventSourceId and message eventTypeId use separate tables.
    // https://developers.restream.io/chat/event-sources
    private static func platform(_ id: Int?) -> String {
        switch id {
        case 1: "Restream"
        case 2: "Twitch"
        case 13: "YouTube"
        case 19, 20: "Facebook"
        case 24: "DLive"
        case 25: "Discord"
        case 26: "LinkedIn"
        case 27: "Trovo"
        case 28: "X"
        case 29: "Kick"
        case 33: "Rumble"
        case let id?: "Restream source \(id)"
        case nil: "Unknown channel"
        }
    }
}

struct StudioChatQueue: Sendable {
    private(set) var messages: [StudioChatMessage] = []
    private(set) var favorites: Set<String> = []
    private(set) var queue: [String] = []
    private(set) var selectedID: String?
    private(set) var featuredID: String?
    private(set) var readingID: String?
    private var indexByID: [String: Int] = [:]
    private var queueSet: Set<String> = []
    private var seen: Set<String> = []
    private var seenOrder: [String] = []
    private var seenHead = 0
    // Keep the origin independently of the provider ID: a direct reader
    // may emit exactly the same public message as the relay.
    private var relayed: Set<String> = []

    var relayedIDs: Set<String> { relayed }

    mutating func forgetRestream() {
        let ids = relayed
        guard !ids.isEmpty else { return }
        discard(Array(ids.intersection(indexByID.keys)))
        seen.subtract(ids)
        seenOrder = seenOrder.dropFirst(seenHead).filter { !ids.contains($0) }
        seenHead = 0
        relayed.removeAll()
    }

    mutating func retainReadingPosition(_ id: String?) {
        let resolved = id.flatMap { indexByID[$0] != nil ? $0 : nil }
        if readingID != resolved { readingID = resolved }
    }
    var current: StudioChatMessage? { selectedID.flatMap(message) }
    var lastComment: StudioChatMessage? {
        messages.last { $0.activity == .text || $0.activity == .emotes || $0.audienceEvent == .superChat }
    }
    var featured: StudioChatMessage? { featuredID.flatMap(message) }
    var next: StudioChatMessage? {
        guard let selectedID else { return queue.first.flatMap(message) }
        guard let index = queue.firstIndex(of: selectedID), index + 1 < queue.count else { return nil }
        return message(queue[index + 1])
    }
    func containsMessage(_ id: String) -> Bool { indexByID[id] != nil }
    func wouldAccept(_ id: String) -> Bool { indexByID[id] == nil && !seen.contains(id) }
    func isQueued(_ id: String) -> Bool { queueSet.contains(id) }
    func message(_ id: String) -> StudioChatMessage? {
        guard let index = indexByID[id], index < messages.count else { return nil }
        return messages[index]
    }
    private mutating func rebuildIndex() {
        indexByID.removeAll(keepingCapacity: true)
        for (index, item) in messages.enumerated() {
            indexByID[item.id] = index
        }
    }
    private mutating func trimSeenIfNeeded() {
        while seenOrder.count - seenHead > 4_000 {
            let id = seenOrder[seenHead]
            seen.remove(id)
            if indexByID[id] == nil { relayed.remove(id) }
            seenHead += 1
        }
        if seenHead >= 512 {
            seenOrder.removeFirst(seenHead)
            seenHead = 0
        }
    }
    @discardableResult mutating func receive(_ message: StudioChatMessage, viaRestream: Bool = false) -> Bool {
        guard indexByID[message.id] == nil, seen.insert(message.id).inserted else { return false }
        if viaRestream { relayed.insert(message.id) }
        seenOrder.append(message.id)
        trimSeenIfNeeded()
        indexByID[message.id] = messages.count
        messages.append(message)
        var evicted = false
        while messages.count > 1_000 {
            if let index = messages.firstIndex(where: { !favorites.contains($0.id) && !queueSet.contains($0.id) && $0.id != featuredID && $0.id != readingID }) {
                let id = messages.remove(at: index).id
                if !seen.contains(id) { relayed.remove(id) }
                evicted = true
            } else { break }
        }
        if evicted { rebuildIndex() }
        return true
    }
    mutating func favorite(_ id: String) {
        guard indexByID[id] != nil else { return }
        if favorites.contains(id) { favorites.remove(id) }
        else if favorites.count < 200 { favorites.insert(id) }
    }
    mutating func enqueue(_ id: String) {
        guard queue.count < 100, indexByID[id] != nil, queueSet.insert(id).inserted else { return }
        queue.append(id)
        if selectedID == nil { selectedID = id }
    }
    mutating func remove(_ id: String) {
        guard queueSet.remove(id) != nil else { return }
        queue.removeAll { $0 == id }
        if selectedID == id { selectedID = queue.first }
    }
    mutating func select(_ id: String) { if queueSet.contains(id) { selectedID = id } }
    mutating func advance(_ direction: Int) {
        guard !queue.isEmpty else { selectedID = nil; return }
        let index = selectedID.flatMap { queue.firstIndex(of: $0) } ?? 0
        selectedID = queue[max(0, min(queue.count - 1, index + direction))]
    }
    mutating func show(_ id: String) { if indexByID[id] != nil { featuredID = id } }
    mutating func hide() { featuredID = nil }
    /// Keep tombstones in the bounded identity cache, so reconnect replay cannot
    /// resurrect a moderated message. Queue/favorites never retain removed text.
    mutating func discard(_ ids: [String]) {
        let removed = Set(ids.prefix(4_000))
        let previousCount = messages.count
        messages.removeAll { removed.contains($0.id) }
        if messages.count != previousCount { rebuildIndex() }
        favorites.subtract(removed)
        if !queueSet.isDisjoint(with: removed) {
            queueSet.subtract(removed)
            queue.removeAll { removed.contains($0) }
        }
        if let id = selectedID, removed.contains(id) { selectedID = queue.first }
        if let id = featuredID, removed.contains(id) { featuredID = nil }
        if let id = readingID, removed.contains(id) { readingID = nil }
        // A direct moderation tombstone is independent of the Restream login.
        relayed.subtract(removed)
        for id in removed where seen.insert(id).inserted { seenOrder.append(id) }
        trimSeenIfNeeded()
    }
    func filtered(search: String, platform: String? = nil, connectionID: String? = nil, author: String? = nil, kind: String? = nil, audienceEvent: StudioAudienceEventKind? = nil, favoritesOnly: Bool = false) -> [StudioChatMessage] {
        messages.filter {
            (!favoritesOnly || favorites.contains($0.id)) && (platform == nil || $0.platform == platform)
                && (connectionID == nil || $0.connectionID == connectionID) && (author == nil || $0.author == author) && (kind == nil || $0.kind == kind)
                && (audienceEvent == nil || $0.audienceEvent == audienceEvent)
                && (search.isEmpty || $0.author.localizedCaseInsensitiveContains(search) || $0.text.localizedCaseInsensitiveContains(search))
        }
    }
}
