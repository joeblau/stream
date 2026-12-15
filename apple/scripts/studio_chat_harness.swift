import Foundation

@main struct StudioChatHarness {
    static func event(_ id: String?, connection: String = "youtube/channel", text: String = "Hello 👩🏽‍🚀 世界", whisper: Bool = false, type: Int = 5) throws -> Data {
        var body: [String: Any] = ["text": text, "author": ["displayName": "Creator", "isChatModerator": true], "contentModifiers": ["whisper": whisper]]
        if let id { body["liveChatMessageId"] = id }
        return try JSONSerialization.data(withJSONObject: ["action": "event", "timestamp": 1_800_000_000,
            "payload": ["connectionIdentifier": connection, "eventIdentifier": "not-unique", "eventTypeId": type, "eventPayload": body]])
    }
    static func message(_ data: Data) -> StudioChatMessage {
        guard case .message(let result) = StudioRestreamDecoder.decode(data) else { fatalError("Expected public message") }
        return result
    }
    static func checkChannelStatus() throws {
        func connection(_ source: Int, _ reason: String?, status: String = "error") throws -> (String, StudioRestreamIssue?) {
            var payload: [String: Any] = ["connectionIdentifier": "channel", "connectionUuid": "uuid",
                                          "eventSourceId": source, "status": status]
            payload["reason"] = reason
            let data = try JSONSerialization.data(withJSONObject: ["action": "connection_info", "payload": payload])
            guard case .connection(_, _, let platform, _, let issue) = StudioRestreamDecoder.decode(data)
            else { fatalError("Missing channel status") }
            return (platform, issue)
        }
        for reason in ["event_not_started", "youtube_livechat_ended", "youtube_broadcast_completed"] {
            let (platform, issue) = try connection(13, reason)
            precondition(platform == "YouTube" && issue?.isWaitingForBroadcast == true)
        }
        let facebook = message(try event("facebook", type: 13))
        precondition(facebook.platform == "Facebook", "A message type is distinct from a channel source")
        let expired = try connection(13, "restream_channel_connection_expired")
        precondition(expired.1 == .expired && expired.1?.isWaitingForBroadcast == false)
        let recovered = try connection(13, "youtube_livechat_ended", status: "connected")
        precondition(recovered.1 == nil)
        for reason in [nil, "unexpected", String(repeating: "x", count: 129)] {
            let (platform, issue) = try connection(999, reason)
            precondition(platform == "Restream source 999" && issue == .unknown && issue?.isWaitingForBroadcast == false)
        }
    }
    static func main() throws {
        try checkChannelStatus()
        let replyPayload: [String: Any] = ["replyUuid": "reply-1", "text": "hello", "eventSourceId": 1, "connectionIdentifiers": [String]()]
        let replyData = try JSONSerialization.data(withJSONObject: ["action": "reply_created", "payload": replyPayload])
        let reply = message(replyData)
        precondition(reply.text == "hello" && reply.platform == "Restream" && reply.roles == ["Owner"])
        var replies = StudioChatQueue()
        replies.receive(reply); replies.receive(message(replyData))
        precondition(replies.messages.count == 1)
        let confirmation = try JSONSerialization.data(withJSONObject: ["action": "reply_confirmed", "payload": replyPayload])
        precondition(StudioRestreamDecoder.decode(confirmation) == nil)
        let first = message(try event("1"))
        precondition(first.roles == ["Moderator"] && first.platform == "YouTube" && first.text.contains("世界"))
        precondition(!first.timestampIsReceiptTime)
        let privateEvent = try event("private", whisper: true)
        precondition(StudioRestreamDecoder.decode(privateEvent) == nil)
        let unknownEvent = try event("unknown", type: 999)
        precondition(StudioRestreamDecoder.decode(unknownEvent) == nil)
        let oversizedEvent = try event("huge", text: String(repeating: "a", count: 16_385))
        precondition(StudioRestreamDecoder.decode(oversizedEvent) == nil)
        precondition(StudioRestreamDecoder.decode(Data(repeating: 32, count: 262_145)) == nil)
        for (type, expected) in [(5, StudioAudienceEventKind.text), (7, .superChat), (8, .superSticker),
                                  (23, .milestone), (28, .membership), (29, .gift)] {
            let supported = message(try event("type-\(type)", type: type))
            precondition(supported.audienceEvent == expected)
            precondition(supported.text == first.text)
            var isolated = StudioChatQueue(); isolated.receive(supported)
            precondition(isolated.filtered(search: "世界", audienceEvent: expected).count == 1)
            precondition(isolated.filtered(search: "", audienceEvent: .emotes).isEmpty)
        }
        precondition(!StudioAudienceEventKind.text.supportsAlert)
        precondition(StudioAudienceEventKind(rawValue: "Reaction") == nil)
        precondition(StudioAudienceEventKind(rawValue: "Paid donation") == nil)
        var queue = StudioChatQueue()
        queue.receive(first); queue.receive(message(try event("1")))
        precondition(queue.messages.count == 1)
        queue.receive(message(try event("1", connection: "another/channel")))
        precondition(queue.messages.count == 1)
        let second = message(try event("2", text: "Next"))
        queue.receive(second); queue.favorite(first.id); queue.enqueue(first.id); queue.enqueue(second.id)
        queue.retainReadingPosition(first.id)
        queue.show(first.id)
        precondition(queue.current?.id == first.id && queue.next?.id == second.id)
        queue.advance(1)
        precondition(queue.current?.id == second.id && queue.next == nil && queue.featured?.id == first.id)
        queue.hide(); precondition(queue.featured == nil && queue.message(first.id) != nil)
        for index in 3..<5_010 { queue.receive(message(try event(String(index), text: "A message"))) }
        precondition(queue.messages.count == 1_000 && queue.current?.id == second.id && queue.message(first.id) != nil)
        queue.receive(first); precondition(queue.messages.count == 1_000)
        precondition(queue.filtered(search: "世界", favoritesOnly: true).count == 1)
        precondition(queue.filtered(search: "", platform: "Twitch").isEmpty)
        // Identical text without a real provider ID remains two distinct
        // deliveries; eventIdentifier must never collapse legitimate messages.
        let unidentified = try event(nil)
        let a = message(unidentified), b = message(unidentified)
        precondition(a.id != b.id)
        queue.receive(a); queue.receive(b)
        precondition(queue.message(a.id) != nil && queue.message(b.id) != nil)
        precondition(queue.readingID == first.id && queue.message(first.id) != nil)
        precondition(queue.filtered(search: "", connectionID: "another/channel").allSatisfy { $0.connectionID == "another/channel" })
        print("PASS: documented Restream public events, provider identity deduplication across adapters, private/unknown/oversize rejection, Unicode, bounded queue/favorites, selection under message churn and reconnect replay, independent featured state")
    }
}
