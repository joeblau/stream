import Foundation
import StreamCore
import Synchronization

@MainActor protocol ProviderRestreamBoundary: AnyObject, Sendable {
    var hasProviderAuthorization: Bool { get }
    var providerAuthorizationGeneration: UUID? { get }
    var providerGrantedScopes: Set<String>? { get }
    func signOut()
    func authorizedProviderRequest(_ request: URLRequest) async throws -> Data
}
private actor BrokerFixture {
    var calls: [URLRequest] = []
    var held: String?, entered = false, gate: CheckedContinuation<Void, Never>?
    var badSecret = false
    let id: String, credential: String, label: String
    private var statuses: [Int] = []
    init(_ label: String = "") {
        self.label = label
        id = String(repeating: label.isEmpty ? "i" : label, count: 43)
        credential = String(repeating: label.isEmpty ? "c" : label.lowercased(), count: 43)
    }
    func respond(_ statuses: [Int]) { self.statuses = statuses }
    func hold(_ suffix: String) { held = suffix; entered = false }
    func release() { held = nil; gate?.resume(); gate = nil }
    func configureSecret() { badSecret = true }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        calls.append(request)
        precondition(request.url?.scheme == "https" && request.url?.host == "broker.example.test" && request.httpMethod == "POST")
        let path = request.url!.path
        if path.hasSuffix(held ?? "NEVER") { entered = true; await withCheckedContinuation { gate = $0 } }
        var result: [String: Any]
        if path == "/v1/attempts" {
            let object = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: String]
            precondition(object["challenge"]!.count == 43 && object["state"]!.count == 43 && object["verifier"] == nil)
            var url = URLComponents(string: "https://api.restream.io/login")!
            url.queryItems = ["response_type":"code", "client_id":"public-fixture", "redirect_uri":"https://broker.example.test/oauth/callback", "state":id + "." + String(repeating: "s", count:43)].map { .init(name:$0.key,value:$0.value) }
            result = ["attempt": id, "authorization_url": url.url!.absoluteString]
        } else if path.hasSuffix("forget") { result = ["disconnected":true] }
        else {
            precondition(path.hasPrefix("/v1/sessions/" + id + "/"))
            if path.hasSuffix("refresh"), !statuses.isEmpty {
                let status = statuses.removeFirst()
                let headers = status == 429 ? ["Retry-After": "7"] : status == 503 ? ["Retry-After": "13"] : [:]
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!)
            }
            result = ["access_token": label + (path.hasSuffix("refresh") ? "rotated-access" : "accepted-access"), "scope":["chat.read", "channels.read", "stream.read"], "expires_in":3600]
            if path.hasSuffix("complete") { result["session"] = id; result["credential"] = credential }
            if path.hasSuffix("refresh") { precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + credential) }
            if badSecret { result["refresh_token"] = "FORBIDDEN_PROVIDER_REFRESH" }
        }
        return (try JSONSerialization.data(withJSONObject: result), HTTPURLResponse(url: request.url!, statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    func count(_ suffix: String) -> Int { calls.filter { $0.url!.path.hasSuffix(suffix) }.count }
}
@main struct RestreamBrokerHarness {
    static func check(_ value: Bool) { precondition(value) }
    static func until(_ predicate: @Sendable () async -> Bool) async throws {
        for _ in 0..<500 { if await predicate() { return }; try await Task.sleep(for: .milliseconds(2)) }
        preconditionFailure("Owned broker boundary did not enter")
    }
    static func callback(_ attempt: RestreamBrokerAttempt) -> URL {
        var c = URLComponents(string:"streamchat://oauth")!; c.queryItems = [.init(name:"attempt",value:attempt.id),.init(name:"state",value:attempt.state)]; return c.url!
    }
    @MainActor static func main() async throws {
        try await twoDevices()
        try await personalAndLegacy()
        let chat = RestreamChat(); precondition(!chat.hasCredentials && !chat.hasProviderAuthorization)
        chat.connect(); precondition(chat.status == .needsCredentials, "Unconfigured service cannot use legacy direct-native OAuth")
        for raw in ["http://broker.example.test", "https://user:secret@broker.example.test", "https://broker.example.test/path", "https://broker.example.test?key=secret"] {
            do { _ = try RestreamAuthBroker(origin:URL(string:raw)!); preconditionFailure("Unsafe broker origin accepted") } catch {}
        }
        let fixture = BrokerFixture(), client = try RestreamAuthBroker(origin:URL(string:"https://broker.example.test")!,send:{ try await fixture.send($0) })
        var persisted: [RestreamBrokerGrant?] = []
        let session = RestreamBrokerSession(client:client) { persisted.append($0); return true }
        let attempt = try await session.begin()
        precondition(!attempt.authorizationURL.absoluteString.contains(attempt.verifier))
        var wrong = URLComponents(url:callback(attempt),resolvingAgainstBaseURL:false)!; wrong.queryItems!.append(.init(name:"state",value:attempt.state))
        do { _ = try await client.complete(attempt,callback:wrong.url!); preconditionFailure("Duplicate state accepted") } catch {}
        check(await fixture.count("complete") == 0)
        let grant = try await session.complete(attempt,callback:callback(attempt))
        precondition(grant.access == "accepted-access" && persisted.count == 1 && grant.scopes.contains("stream.read"))
        let archive = String(decoding:try JSONEncoder().encode(grant),as:UTF8.self)
        precondition(!archive.contains("refresh_token") && !archive.contains("client_secret"))
        do { _ = try await session.complete(attempt,callback:callback(attempt)); preconditionFailure("Native attempt replay dispatched") } catch {}
        check(await fixture.count("complete") == 1)
        await fixture.hold("refresh")
        let first = Task { try await session.refresh() }
        try await until { await fixture.entered }
        let second = Task { try await session.refresh() }
        try await Task.sleep(for:.milliseconds(10)); check(await fixture.count("refresh") == 1)
        await fixture.release(); _ = try await first.value; _ = try await second.value
        precondition(session.grant?.access == "rotated-access" && persisted.count == 2)
        // A canceled identity/attempt cannot accept a noncooperative late reply.
        for phase in ["attempts", "complete", "refresh"] {
            if phase == "refresh" {
                let ready = try await session.begin(); _ = try await session.complete(ready,callback:callback(ready))
            }
            await fixture.hold(phase)
            let job = Task {
                if phase == "attempts" { _ = try await session.begin() }
                else if phase == "complete" {
                    let a = try await session.begin(); _ = try await session.complete(a,callback:callback(a))
                } else { _ = try await session.refresh() }
            }
            try await until { await fixture.entered }
            let count = persisted.count; session.cancel(); await fixture.release()
            do { try await job.value; preconditionFailure("Retired broker reply accepted") } catch is CancellationError {}
            precondition(persisted.count == count)
        }
        // Two workspaces share one machine credential authority. A new
        // authorization intent retires old future requests and held refreshes.
        let authority = RestreamBrokerAuthority()
        var machine: RestreamBrokerGrant? = grant
        let old = RestreamBrokerSession(client:client,grant:grant,authority:authority) { machine = $0; return true }
        let replacement = RestreamBrokerSession(client:client,grant:grant,authority:authority) { machine = $0; return true }
        await fixture.hold("refresh")
        let oldRefresh = Task { try await old.refresh() }
        try await until { await fixture.entered }
        let replacementAttempt = try await replacement.begin()
        _ = try await replacement.complete(replacementAttempt,callback:callback(replacementAttempt))
        let accepted = machine
        await fixture.release()
        do { _ = try await oldRefresh.value; preconditionFailure("Old workspace refresh replaced machine grant") } catch is CancellationError {}
        precondition(machine == accepted && old.authorizedGrant == nil && replacement.authorizedGrant != nil)
        let before = await fixture.count("refresh")
        do { _ = try await old.refresh(); preconditionFailure("Retired workspace dispatched future refresh") } catch {}
        check(await fixture.count("refresh") == before)
        old.forget(); precondition(machine == accepted, "Retired workspace sign-out erased the replacement grant")
        let badFixture = BrokerFixture(); await badFixture.configureSecret()
        let badClient = try RestreamAuthBroker(origin:client.origin,send:{ try await badFixture.send($0) })
        let bad = RestreamBrokerSession(client:badClient) { _ in preconditionFailure("Confidential provider token reached native persistence") }
        let a = try await bad.begin()
        do { _ = try await bad.complete(a,callback:callback(a)); preconditionFailure("Confidential token response accepted") } catch {}
        // Actual store retirement is independent of a failed Keychain delete.
        // A fresh process authority must not adopt that unchanged grant.
        var raw: String? = archive, retired = false
        let owner = RestreamOwner(user: UUID(), device: UUID())
        let store = RestreamBrokerGrantStore(owner: owner, readGrant: { raw }, writeGrant: { value in
            guard let value else { return false }
            raw = value
            return true
        },
            isRetired: { retired }, setRetired: { retired = $0; return true })
        precondition(store.load() == nil, "Ownerless grants must require a fresh authorization")
        precondition(store.save(grant))
        let tagged = raw
        for other in [RestreamOwner(user: UUID(), device: owner.device), RestreamOwner(user: owner.user, device: UUID())] {
            let foreign = RestreamBrokerGrantStore(owner: other, readGrant: { tagged }, writeGrant: { _ in false },
                isRetired: { false }, setRetired: { _ in false })
            precondition(foreign.load() == nil)
        }
        let signoutAuthority = RestreamBrokerAuthority()
        let signout = RestreamBrokerSession(client:client,grant:store.load(),authority:signoutAuthority,persist:store.save)
        precondition(signout.authorizedGrant != nil && !signout.forget())
        precondition(retired && raw == tagged && store.load() == nil)
        let relaunched = RestreamBrokerSession(client:client,grant:store.load(),authority:RestreamBrokerAuthority(),persist:store.save)
        precondition(relaunched.authorizedGrant == nil)
        // Pure cancellation preserves another workspace's healthy credential.
        let healthy = RestreamBrokerSession(client:client,grant:accepted,authority:authority) { _ in true }
        replacement.cancel(); precondition(healthy.authorizedGrant != nil && machine == accepted)
        chat.cancelConnection(); precondition(chat.status == .needsCredentials)
        // Failed persistence cannot create usable memory-only authority.
        let refused = RestreamBrokerSession(client:client) { _ in false }, r = try await refused.begin()
        do { _ = try await refused.complete(r,callback:callback(r)); preconditionFailure("Unpersisted grant became usable") } catch {}
        precondition(refused.grant == nil)
        print("PASS: actual native broker client/session + shipping Restream gate; S256/state/duplicate/replay, exact origin/callback, opaque-only persistence, coalesced refresh, retired begin/complete/refresh and write-failure fences; no real service, consent or Keychain")
    }
}

/// No network or application Keychain. The transport deliberately allows
/// callbacks after cancellation to exercise the production socket identity check.
private final class FixtureSocket: RestreamChatSocket {
    typealias Frame = Result<URLSessionWebSocketTask.Message, Error>
    private struct State: Sendable {
        var receiver: (@Sendable (Frame) -> Void)?
        var cancelled = false
    }
    private let state = Mutex(State())
    var cancelled: Bool { state.withLock { $0.cancelled } }
    var ready: Bool { state.withLock { $0.receiver != nil } }
    func resume() {}
    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) { pongReceiveHandler(nil) }
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) { state.withLock { $0.cancelled = true } }
    func receive(completionHandler: @escaping @Sendable (Frame) -> Void) { state.withLock { $0.receiver = completionHandler } }
    func deliver(_ result: Frame) {
        let receive = state.withLock { value in
            let callback = value.receiver
            value.receiver = nil
            return callback
        }
        precondition(receive != nil, "No outstanding receive")
        receive?(result)
    }
    func drop() { deliver(.failure(URLError(.networkConnectionLost))) }
    func comment(_ user: Int, _ type: Int, _ id: String) throws {
        let key = type == 4 ? "twitchMessageId" : "liveChatMessageId"
        let payload: [String: Any] = ["userId": user, "connectionIdentifier": "shared", "eventTypeId": type,
            "eventIdentifier": "non-unique", "eventPayload": [key: id, "text": "fixture-\(user)-\(type)-\(id)"]]
        deliver(.success(.data(try JSONSerialization.data(withJSONObject: ["action": "event", "payload": payload]))))
    }
}

@MainActor private final class DeviceStorage {
    var records: [String: String] = [:]
    var tombstones = Set<String>()
    func open(_ owner: RestreamOwner) -> RestreamAccountStore {
        RestreamAccountStore(owner: owner, read: { self.records[$0] }, write: { key, value in
            self.records[key] = value
            return true
        }, retired: { self.tombstones.contains($0) }, setRetired: { key, retired in
            if retired { self.tombstones.insert(key) } else { self.tombstones.remove(key) }
        })
    }
}

@MainActor private final class ChatDevice {
    let chat: RestreamChat
    let sockets: SocketList
    final class Delays: Sendable { let values = Mutex<[Double]>([]) }
    let delays = Delays()
    var queue = StudioChatQueue()
    final class SocketList { var all: [FixtureSocket] = [] }

    init(_ store: RestreamAccountStore, _ fixture: BrokerFixture) {
        let sockets = SocketList()
        self.sockets = sockets
        chat = RestreamChat(account: store, send: { try await fixture.send($0) }, makeSocket: { url in
            let token = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value
            precondition(token?.hasPrefix(fixture.label) == true, "Wrong owner at handshake")
            let socket = FixtureSocket()
            sockets.all.append(socket)
            return socket
        }, wait: { [delays] delay in delays.values.withLock { $0.append(delay) } })
        chat.onStudioEnvelope = { [weak self] data in
            if case .message(let message) = StudioRestreamDecoder.decode(data) {
                self?.queue.receive(message, viaRestream: true)
            }
        }
        chat.onStudioOwnerChange = { [weak self] in self?.queue.forgetRestream() }
    }
    func socket(_ count: Int) async throws -> FixtureSocket {
        try await RestreamBrokerHarness.until { @MainActor in
            self.sockets.all.count == count && self.sockets.all.last?.ready == true
        }
        return sockets.all[count - 1]
    }
    func send(_ user: Int, _ type: Int, _ id: String = "same") async throws {
        let socket = sockets.all.last!
        try socket.comment(user, type, id)
        try await RestreamBrokerHarness.until { socket.ready }
    }
}

extension RestreamBrokerHarness {
    @MainActor static func twoDevices() async throws {
        let storage = DeviceStorage()
        let ownerA = RestreamOwner(user: UUID(), device: UUID()), ownerB = RestreamOwner(user: UUID(), device: UUID())
        let a = storage.open(ownerA), b = storage.open(ownerB)
        let fa = BrokerFixture("A"), fb = BrokerFixture("B")
        func session(_ store: RestreamAccountStore, _ fixture: BrokerFixture) throws -> RestreamBrokerSession {
            let origin = URL(string: "https://broker.example.test")!
            precondition(store.set(origin.absoluteString, for: "brokerOrigin"))
            let client = try RestreamAuthBroker(origin: origin, send: { try await fixture.send($0) })
            return RestreamBrokerSession(client: client, authority: store.authority, persist: store.grants.save)
        }
        let sa = try session(a, fa), sb = try session(b, fb)
        let first = try await sa.begin(), next = try await sb.begin()
        _ = try await sb.complete(next, callback: callback(next))
        _ = try await sa.complete(first, callback: callback(first))
        precondition(sa.authorizedGrant != nil && sb.authorizedGrant != nil)
        let deviceA = ChatDevice(a, fa), deviceB = ChatDevice(b, fb)
        deviceA.chat.autoConnect(); deviceB.chat.autoConnect()
        let oldA = try await deviceA.socket(1), oldB = try await deviceB.socket(1)
        for type in [4, 5] {
            try await deviceA.send(101, type)
            try await deviceB.send(202, type)
        }
        try await deviceB.send(101, 4, "foreign")
        try await deviceA.send(202, 5, "foreign")
        oldA.drop(); oldB.drop()
        let secondA = try await deviceA.socket(2), secondB = try await deviceB.socket(2)
        precondition(oldA.cancelled && oldB.cancelled)
        try await deviceA.send(101, 4); try await deviceB.send(202, 5)
        precondition(deviceA.queue.messages.map(\.text) == ["fixture-101-4-same", "fixture-101-5-same"])
        precondition(deviceB.queue.messages.map(\.text) == ["fixture-202-4-same", "fixture-202-5-same"])

        precondition(deviceA.chat.messages.map(\.text) == deviceA.queue.messages.map(\.text))
        precondition(deviceB.chat.messages.map(\.text) == deviceB.queue.messages.map(\.text))

        // Two consecutive disconnects without receiving a frame force rotation.
        await fa.hold("refresh")
        secondA.drop()
        try await deviceA.socket(3).drop()
        try await until { await fa.entered }
        try await deviceB.send(202, 4, "while-held")
        await fb.respond([503, 429, 502])
        secondB.drop()
        try await deviceB.socket(3).drop()
        _ = try await deviceB.socket(4)
        precondition(deviceB.delays.values.withLock { Array($0.suffix(3)) } == [13, 7, 4])
        try await deviceB.send(202, 5, "still-live")
        deviceA.chat.signOut()
        await fa.release()
        try await until { await fa.count("forget") == 1 }
        precondition(a.grants.load() == nil && deviceA.queue.messages.isEmpty)
        precondition(deviceB.queue.messages.count == 4 && deviceB.chat.status == .connected)
        precondition(b.grants.load()?.access == "Brotated-access")

        // Retire the old client while it still has a receive pending.
        let other = storage.open(.init(user: ownerA.user, device: ownerB.device))
        let late = try await deviceB.socket(4)
        deviceB.chat.switchOwner(to: other)
        precondition(late.cancelled && !deviceB.chat.hasProviderAuthorization)
        try late.comment(202, 4, "late")
        await Task.yield()
        precondition(deviceB.queue.messages.isEmpty && deviceB.chat.messages.isEmpty && deviceB.chat.status != .connected)
        let relaunchedA = ChatDevice(storage.open(ownerA), fa), relaunchedB = ChatDevice(storage.open(ownerB), fb)
        relaunchedA.chat.autoConnect(); relaunchedB.chat.autoConnect()
        _ = try await relaunchedB.socket(1)
        try await relaunchedB.send(101, 4, "foreign-on-relaunch")
        try await relaunchedB.send(202, 4)
        precondition(relaunchedB.queue.messages.map(\.text) == ["fixture-202-4-same"])
        precondition(!relaunchedA.chat.hasProviderAuthorization && relaunchedA.sockets.all.isEmpty)
        precondition(deviceA.sockets.all.count == 3 && a.grants.load() == nil)

        // Exhaust explicit retryable responses. A revoked grant, in contrast,
        // must stop immediately and cannot be restored after process restart.
        await fb.respond([503, 503, 503, 503])
        try await relaunchedB.socket(1).drop()
        try await relaunchedB.socket(2).drop()
        try await until { @MainActor in if case .failed = relaunchedB.chat.status { return true }; return false }
        check(await fb.count("refresh") == 8)
        precondition(b.grants.load() != nil)
        await fb.respond([401])
        relaunchedB.chat.connect()
        try await relaunchedB.socket(3).drop()
        try await relaunchedB.socket(4).drop()
        try await until { @MainActor in relaunchedB.chat.status == .signedOut }
        precondition(storage.open(ownerB).grants.load() == nil && relaunchedB.queue.messages.isEmpty)
        print("PASS: two owners, interleaved OAuth, independent sockets, cross-platform IDs, replay, held refresh, retries, disconnect, late delivery, switch, relaunch and revocation")
    }
}

extension RestreamBrokerHarness {
    @MainActor static func personalAndLegacy() async throws {
        let storage = DeviceStorage()
        let owner = RestreamOwner(user: UUID(), device: UUID())
        let store = storage.open(owner)
        // Legacy personal apps retain only the operator's developer configuration.
        let legacy = ["clientID": "fixture", "clientSecret": "fixture", "access": "old", "refresh": "old"]
        storage.records["personalAccount"] = String(decoding: try JSONEncoder().encode(legacy), as: UTF8.self)
        let old = RestreamChat(account: store)
        precondition(old.hasCredentials && !old.hasProviderAuthorization)
        old.autoConnect()
        precondition(old.status == .signedOut)
        let personal: [String: Any] = [
            "owner": ["user": owner.user.uuidString, "device": owner.device.uuidString],
            "clientID": "fixture", "clientSecret": "fixture", "access": "old",
            "refresh": "fixture", "expiresAt": Date.distantPast.timeIntervalSinceReferenceDate
        ]
        let raw = String(decoding: try JSONSerialization.data(withJSONObject: personal), as: UTF8.self)
        let foreign = storage.open(.init(user: UUID(), device: owner.device))
        precondition(foreign.set(raw, for: "personalAccount"))
        precondition(!RestreamChat(account: foreign).hasProviderAuthorization)
        precondition(store.set(raw, for: "personalAccount"))
        let socket = FixtureSocket()
        let statuses = OAuthResponses([503, 200, 401])
        let delays = ChatDevice.Delays()
        let chat = RestreamChat(account: store, send: { request in
            precondition(request.url == RestreamAPI.tokenURL)
            let status = statuses.take()
            let data = try JSONSerialization.data(withJSONObject: ["access_token": "current", "refresh_token": "next", "expires_in": 3600])
            return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                          headerFields: ["Retry-After": "11"])!)
        }, makeSocket: { url in
            precondition(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == "current")
            return socket
        }, wait: { delay in delays.values.withLock { $0.append(delay) } })
        chat.autoConnect()
        try await until { socket.ready }
        precondition(delays.values.withLock { $0 } == [11])
        precondition(RestreamChat(account: storage.open(owner)).hasProviderAuthorization)
        socket.drop()
        try await until { socket.ready }
        socket.drop()
        try await until { @MainActor in chat.status == .signedOut }
        precondition(!RestreamChat(account: storage.open(owner)).hasProviderAuthorization)
        print("PASS: legacy personal reconnect, device-scoped storage, expiry before socket, 503 retry delay and final rejection")
    }
}

private final class OAuthResponses: Sendable {
    private let statuses: Mutex<[Int]>
    init(_ values: [Int]) { statuses = Mutex(values) }
    func take() -> Int { statuses.withLock { $0.removeFirst() } }
}
