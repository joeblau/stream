import AppKit
import Combine
import Foundation
import StreamCore

/// MainActor account intent can change before the vault receives its next
/// actor message. This synchronous lease fences that actor-entry gap too.
private final class ProviderEndingIntentLease: @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true
    func invalidate() { lock.withLock { valid = false } }
    func isCurrent() -> Bool { lock.withLock { valid } }
}

@MainActor protocol ProviderRestreamBoundary: AnyObject, Sendable {
    var hasProviderAuthorization: Bool { get }
    var providerAuthorizationGeneration: UUID? { get }
    var providerGrantedScopes: Set<String>? { get }
    var onProviderAuthorizationChange: (@MainActor () -> Void)? { get set }
    func signOut()
    func authorizedProviderRequest(_ request: URLRequest) async throws -> Data
}
extension ProviderRestreamBoundary {
    // Existing read-only boundaries cannot silently authorize secret discovery.
    var providerAuthorizationGeneration: UUID? { nil }
    var providerGrantedScopes: Set<String>? { nil }
    var onProviderAuthorizationChange: (@MainActor () -> Void)? {
        get { nil }
        set {}
    }
}

struct ProviderAccountSnapshot {
    var clientID = ""
    var hasCredential = false
    var scopes: [String] = []
    var isWorking = false
    var action = ""
    var channels: [ProviderChannel] = []
    var events: [ProviderEvent] = []
    var verifiedAt: Date?
    var failure: ProviderFailure?
    var localCredentialFailure: String?
    var retryUntil: Date?
    var devicePrompt: TwitchDevicePrompt?
}

struct ProviderViewerReading: Equatable, Sendable {
    enum Freshness: String, Sendable { case current, expired, clockChanged = "clock changed", unavailable }
    let count: Int?
    let readAt: Date?
    let freshness: Freshness
}

/// Native account/session UI owns no portable credentials. The machine vault
/// owns tokens; this workspace owns only verified metadata and cancellable work.
@MainActor
final class ProviderAccountSession: ObservableObject {
    @Published private(set) var accounts: [ManagedProvider: ProviderAccountSnapshot] = [:]
    @Published private(set) var lastThumbnailReceipt: (eventID: String, time: Date)?
    @Published private(set) var viewers: [String: Int] = [:]
    @Published private(set) var youtubeStreams: [YouTubeLiveStream] = []
    @Published private(set) var bindingReview: YouTubeBindingReview?
    @Published private(set) var lastSchedulingReceipt: ProviderSchedulingReceipt?
    /// Public receipt invalidation only; contains no credential information.
    @Published private(set) var managedReadRevision = UUID()
    lazy var showScheduling = ProviderShowSchedulingCoordinator(accounts: self)
    let pending: ProviderPendingCatalog
    private var pendingScheduling: (generation: UUID, action: String, id: String, mutating: Bool)?
    private var closed = false
    weak var directChat: StudioDirectChatManager?
    private var viewerDates: [String: Date] = [:]
    private let restream: any ProviderRestreamBoundary
    private let vault: ProviderTokenVault
    private let transport: ProviderTokenVault.Transport
    private let openBrowser: (URL) -> Bool
    private var jobs: [ManagedProvider: Task<Void, Never>] = [:]
    private var generations: [ManagedProvider: UUID] = [:]
    private var cooldowns: [ManagedProvider: Task<Void, Never>] = [:]
    private var receivers: [ManagedProvider: OAuthLoopbackReceiver] = [:]
    private var hourlyValidation: Task<Void, Never>?
    private var boot: Task<Void, Never>?
    private var endingEpochs: [ManagedProvider: UUID] = [:]
    private var endingIntentLeases: [ManagedProvider: ProviderEndingIntentLease] = [:]
    private var managedReadGenerations: [ManagedProvider: (session: UUID, credential: UUID, token: UUID)] = [:]
    private struct ChatAuthorization: Equatable {
        let session: UUID, credential: UUID, identity: UUID
    }
    private var chatAuthorizations: [ManagedProvider: ChatAuthorization] = [:]
    private var chatIdentityAttempts: [ManagedProvider: UUID] = [:]
    private func endingEpoch(_ provider: ManagedProvider) -> UUID {
        if let epoch = endingEpochs[provider] { return epoch }
        let epoch = UUID(); endingEpochs[provider] = epoch; return epoch
    }
    private func invalidateEndingEpoch(_ provider: ManagedProvider) {
        // Authorization intent changes synchronously, before vault actor work.
        // An old account's cached audience count must not remain current.
        if provider == .twitch { lastTwitchValidation = nil }
        viewerDates = viewerDates.filter { !$0.key.hasPrefix(provider.rawValue + ":") }
        viewers = viewers.filter { !$0.key.hasPrefix(provider.rawValue + ":") }
        endingIntentLeases.removeValue(forKey: provider)?.invalidate()
        chatAuthorizations[provider] = nil; chatIdentityAttempts[provider] = nil
        endingEpochs[provider] = UUID()
    }
    private func syncRestreamAuthorization() {
        guard !closed else { return }
        let hadCredential = accounts[.restream]?.hasCredential == true
        let authorized = restream.hasProviderAuthorization
        let scopes = (restream.providerGrantedScopes ?? []).sorted()
        accounts[.restream]?.hasCredential = authorized
        accounts[.restream]?.scopes = authorized ? scopes : []
        if !authorized {
            if hadCredential { invalidateEndingEpoch(.restream) }
            accounts[.restream]?.channels = []
            accounts[.restream]?.events = []
            accounts[.restream]?.verifiedAt = nil
        } else if accounts[.restream]?.failure?.kind == .authorization {
            accounts[.restream]?.failure = nil
        }
    }
    private func endingIntentLease(_ provider: ManagedProvider) -> ProviderEndingIntentLease {
        if let lease = endingIntentLeases[provider] { return lease }
        let lease = ProviderEndingIntentLease(); endingIntentLeases[provider] = lease; return lease
    }
    init(restream: any ProviderRestreamBoundary, vault: ProviderTokenVault = .shared,
         transport: @escaping ProviderTokenVault.Transport = ProviderTokenVault.network,
         openBrowser: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }, pendingDirectory: URL? = nil) {
        self.restream = restream; self.vault = vault; self.transport = transport; self.openBrowser = openBrowser
        self.pending = ProviderPendingCatalog(directory: pendingDirectory)
        for provider in ManagedProvider.allCases { accounts[provider] = .init() }
        accounts[.youtube]?.events = pending.document.records.filter { $0.kind == .event }.map(\.cachedEvent)
        youtubeStreams = pending.document.records.filter { $0.kind == .stream }.map(\.cachedStream)
        syncRestreamAuthorization()
        restream.onProviderAuthorizationChange = { [weak self] in
            self?.syncRestreamAuthorization()
        }
        boot = Task { [weak self] in
            guard let self else { return }
            for provider in [ManagedProvider.youtube, .twitch] {
                let clientID = await vault.clientID(provider), present = await vault.hasToken(provider), scopes = await vault.scopes(provider)
                guard !Task.isCancelled else { return }
                guard generations[provider] == nil else { continue }
                accounts[provider]?.clientID = clientID; accounts[provider]?.hasCredential = present; accounts[provider]?.scopes = scopes
            }
            if generations[.restream] == nil { syncRestreamAuthorization() }
            if accounts[.twitch]?.hasCredential == true {
                do {
                    let expected = await vault.generation(.twitch)
                    try await vault.validateTwitch()
                    let current = await vault.generation(.twitch)
                    let scopes = await vault.scopes(.twitch)
                    guard !Task.isCancelled, !closed, generations[.twitch] == nil else { return }
                    lastTwitchValidation = current == expected ? (current, ProcessInfo.processInfo.systemUptime) : nil
                    accounts[.twitch]?.scopes = scopes
                } catch {
                    lastTwitchValidation = nil
                    let present = await vault.hasToken(.twitch)
                    guard !Task.isCancelled, generations[.twitch] == nil else { return }
                    accounts[.twitch]?.failure = Self.failure(error); accounts[.twitch]?.hasCredential = present
                }
            }
        }
        hourlyValidation = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3_600)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                if await vault.hasToken(.twitch) {
                    do {
                        let expected = await vault.generation(.twitch)
                        try await vault.validateTwitch()
                        let current = await vault.generation(.twitch)
                        guard !Task.isCancelled, !closed else { return }
                        lastTwitchValidation = current == expected ? (current, ProcessInfo.processInfo.systemUptime) : nil
                    } catch {
                        lastTwitchValidation = nil
                        let present = await vault.hasToken(.twitch)
                        guard !Task.isCancelled else { return }
                        accounts[.twitch]?.failure = Self.failure(error)
                        accounts[.twitch]?.hasCredential = present; accounts[.twitch]?.verifiedAt = nil
                        if !present { directChat?.stop(.twitch) }
                    }
                }
            }
        }
    }
    func snapshot(_ provider: ManagedProvider) -> ProviderAccountSnapshot { accounts[provider] ?? .init() }
    private func api() -> ProviderAPI {
        let restream = restream, vault = vault
        return ProviderAPI { provider, request in
            if provider == .restream { return try await restream.authorizedProviderRequest(request) }
            return try await vault.send(provider, request: request)
        }
    }
    private func begin(_ provider: ManagedProvider, action: String) -> UUID {
        cancel(provider)
        let generation = UUID(); generations[provider] = generation
        accounts[provider]?.isWorking = true; accounts[provider]?.action = action
        accounts[provider]?.failure = nil; accounts[provider]?.devicePrompt = nil
        return generation
    }
    private func isCurrent(_ provider: ManagedProvider, _ generation: UUID) -> Bool {
        generations[provider] == generation && !Task.isCancelled
    }
    private func finish(_ provider: ManagedProvider, _ generation: UUID, error: Error? = nil) {
        guard isCurrent(provider, generation) else { return }
        accounts[provider]?.isWorking = false; accounts[provider]?.devicePrompt = nil
        if let error {
            let failure = Self.failure(error)
            if provider == .twitch { lastTwitchValidation = nil }
            if error is ProviderCredentialPersistenceFailure {
                accounts[provider]?.localCredentialFailure = "Local authorization storage could not be updated. Repair local storage, then retry Forget Authorization or deliberately reconnect. Durable cleanup was not confirmed."
                accounts[provider]?.hasCredential = false; accounts[provider]?.scopes = []
                directChat?.stop(provider)
            }
            accounts[provider]?.failure = failure; accounts[provider]?.verifiedAt = nil
            if failure.kind == .authorization { accounts[provider]?.hasCredential = false; directChat?.stop(provider) }
            if failure.kind == .rateLimited {
                let delay = max(1, failure.retryAfter ?? 60)
                accounts[provider]?.retryUntil = Date().addingTimeInterval(delay)
                cooldowns[provider]?.cancel()
                cooldowns[provider] = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    guard let self else { return }; accounts[provider]?.retryUntil = nil; cooldowns[provider] = nil
                }
            }
        }
        jobs[provider] = nil; receivers[provider]?.cancel(); receivers[provider] = nil
    }
    private static func failure(_ error: Error) -> ProviderFailure { error as? ProviderFailure ?? .init(.unavailable) }
    func cancel(_ provider: ManagedProvider) {
        if provider == .youtube {
            bindingReview = nil
            if let operation = pendingScheduling {
                lastSchedulingReceipt = .init(action: operation.action, resourceID: operation.id,
                    state: operation.mutating ? .unconfirmed : .blocked, failure: .init(.unavailable), operationID: operation.generation)
                pendingScheduling = nil
            }
        }
        generations[provider] = UUID(); jobs[provider]?.cancel(); jobs[provider] = nil
        receivers[provider]?.cancel(); receivers[provider] = nil
        accounts[provider]?.isWorking = false; accounts[provider]?.devicePrompt = nil
    }
    func shutdown() {
        closed = true
        restream.onProviderAuthorizationChange = nil
        managedReadRevision = UUID()
        lastThumbnailReceipt = nil
        for provider in ManagedProvider.allCases { invalidateEndingEpoch(provider) }
        directChat?.shutdown()
        boot?.cancel(); boot = nil; hourlyValidation?.cancel(); hourlyValidation = nil
        for provider in ManagedProvider.allCases { cancel(provider); cooldowns[provider]?.cancel(); cooldowns[provider] = nil }
    }
    func forget(_ provider: ManagedProvider) {
        guard !closed else { return }
        if provider == .youtube { lastThumbnailReceipt = nil }
        // Retire this provider's viewer counts/dates synchronously as well.
        invalidateEndingEpoch(provider)
        if provider == .youtube { managedReadRevision = UUID() }
        directChat?.stop(provider)
        let generation = begin(provider, action: "Forgetting local authorization")
        // Forget is an immediate local intent. Canceling the wait must not
        // restore the old verified account while the vault retires its token.
        accounts[provider]?.hasCredential = false; accounts[provider]?.scopes = []
        accounts[provider]?.channels = []; accounts[provider]?.events = []
        accounts[provider]?.verifiedAt = nil
        if provider != .restream {
            accounts[provider]?.localCredentialFailure = "Local authorization cleanup has not been confirmed. Authorization is disabled in this session. Retry Forget Authorization if confirmation is canceled."
        }
        jobs[provider] = Task { [weak self] in
            guard let self else { return }
            let cleaned: Bool
            if provider == .restream { restream.signOut(); cleaned = true }
            else { cleaned = await vault.disconnect(provider) }
            if provider == .twitch { lastTwitchValidation = nil }
            guard isCurrent(provider, generation) else { return }
            accounts[provider]?.hasCredential = false; accounts[provider]?.scopes = []
            accounts[provider]?.channels = []; accounts[provider]?.events = []
            accounts[provider]?.verifiedAt = nil
            accounts[provider]?.localCredentialFailure = cleaned ? nil : "Local authorization cleanup failed. Authorization is disabled in this session, but durable cleanup was not confirmed. Repair local storage and retry Forget Authorization."
            finish(provider, generation)
        }
    }
    func authorize(_ provider: ManagedProvider, clientID: String, additionalScopes: [String] = []) {
        guard !closed else { return }
        guard [.youtube, .twitch].contains(provider) else { return }
        if provider == .youtube { lastThumbnailReceipt = nil }
        invalidateEndingEpoch(provider)
        if provider == .youtube { managedReadRevision = UUID() }
        directChat?.stop(provider)
        let clientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let generation = begin(provider, action: "Waiting for provider authorization")
        accounts[provider]?.clientID = clientID
        jobs[provider] = Task { [weak self] in
            guard let self else { return }
            do {
                let credentialGeneration = try await vault.configure(provider, clientID: clientID)
                let token: ProviderOAuthToken
                if provider == .youtube {
                    let receiver = OAuthLoopbackReceiver(); receivers[provider] = receiver
                    let state = try ProviderOAuth.randomURLSafe(), verifier = try ProviderOAuth.randomURLSafe()
                    let redirect = try await receiver.start(state: state)
                    guard isCurrent(provider, generation) else { receiver.cancel(); return }
                    let url = try ProviderOAuth.googleAuthorization(clientID: clientID, redirect: redirect, state: state, verifier: verifier)
                    guard openBrowser(url) else { throw ProviderFailure(.unavailable) }
                    let code = try ProviderOAuth.googleCode(await receiver.response(), redirect: redirect, state: state)
                    let request = try ProviderOAuth.tokenRequest(.youtube, fields: ["client_id": clientID, "code": code,
                        "code_verifier": verifier, "redirect_uri": redirect.absoluteString, "grant_type": "authorization_code"])
                    let (data, response) = try await transport(request)
                    try ProviderFailure.check(data: data, response: response)
                    token = try ProviderOAuthToken.parse(data)
                } else {
                    token = try await TwitchDeviceAuthorization(send: transport).authorize(clientID: clientID, additionalScopes: additionalScopes) { [weak self] prompt in
                        await MainActor.run {
                            guard let self, self.isCurrent(provider, generation) else { return }
                            self.accounts[provider]?.devicePrompt = prompt
                            _ = self.openBrowser(prompt.verificationURL)
                        }
                    }
                }
                guard isCurrent(provider, generation) else { return }
                try await vault.accept(token, provider: provider, generation: credentialGeneration)
                if provider == .youtube, isCurrent(provider, generation), !closed { managedReadRevision = UUID() }
                if provider == .twitch {
                    lastTwitchValidation = nil
                    let acceptedGeneration = await vault.generation(.twitch)
                    try await vault.validateTwitch()
                    let currentGeneration = await vault.generation(.twitch)
                    if isCurrent(provider, generation), !closed, currentGeneration == acceptedGeneration {
                        lastTwitchValidation = (currentGeneration, ProcessInfo.processInfo.systemUptime)
                    }
                }
                let scopes = await vault.scopes(provider)
                guard isCurrent(provider, generation) else { return }
                accounts[provider]?.hasCredential = true; accounts[provider]?.scopes = scopes
                accounts[provider]?.localCredentialFailure = nil
                finish(provider, generation)
                refresh(provider)
            } catch { finish(provider, generation, error: error) }
        }
    }
    /// Chat shares the machine vault; no bearer credential crosses into views
    /// or a second OAuth session. Readers do not cancel metadata/event jobs.
    func chatRequest(_ provider: ManagedProvider, _ request: URLRequest) async throws -> Data {
        guard !closed, [.youtube, .twitch].contains(provider) else { throw ProviderFailure(.unavailable) }
        if let until = accounts[provider]?.retryUntil, until > Date() {
            throw ProviderFailure(.rateLimited, retryAfter: until.timeIntervalSinceNow)
        }
        guard let authorization = chatAuthorizations[provider], authorization.session == endingEpoch(provider) else {
            throw ProviderFailure(.authorization)
        }
        let epoch = authorization.session, credential = authorization.credential, lease = endingIntentLease(provider)
        let currentCredential = await vault.generation(provider)
        guard !closed, endingEpoch(provider) == epoch, lease.isCurrent(),
              chatAuthorizations[provider] == authorization, !Task.isCancelled else { throw CancellationError() }
        guard currentCredential == credential else {
            // Another workspace may replace this machine-wide credential after
            // our identity was verified. Future calls must not adopt its user.
            if provider == .twitch { lastTwitchValidation = nil }
            chatAuthorizations[provider] = nil
            directChat?.authorizationDidChange(provider)
            throw ProviderFailure(.authorization)
        }
        do {
            let data = try await vault.send(provider, request: request, expectedGeneration: credential,
                                            authorizationIsCurrent: lease.isCurrent)
            let currentCredential = await vault.generation(provider)
            guard !closed, endingEpoch(provider) == epoch, lease.isCurrent(),
                  currentCredential == credential, chatAuthorizations[provider] == authorization,
                  !Task.isCancelled else { throw CancellationError() }
            return data
        }
        catch {
            let revokedGeneration = (error as? ProviderFailure)?.kind == .authorization
                ? await vault.revocationGeneration(provider, previous: credential) : nil
            let currentCredential = await vault.generation(provider)
            guard !closed, endingEpoch(provider) == epoch, lease.isCurrent(),
                  currentCredential == credential || currentCredential == revokedGeneration,
                  chatAuthorizations[provider] == authorization, !Task.isCancelled else { throw CancellationError() }
            if (error as? ProviderFailure)?.kind == .authorization {
                if provider == .twitch { lastTwitchValidation = nil }
                chatAuthorizations[provider] = nil
                accounts[provider]?.hasCredential = false; accounts[provider]?.scopes = []; accounts[provider]?.verifiedAt = nil
                accounts[provider]?.failure = Self.failure(error)
            }
            if let failure = error as? ProviderFailure, failure.kind == .rateLimited {
                let delay = max(1, failure.retryAfter ?? 60)
                accounts[provider]?.failure = failure; accounts[provider]?.retryUntil = Date().addingTimeInterval(delay)
                cooldowns[provider]?.cancel()
                cooldowns[provider] = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    self?.accounts[provider]?.retryUntil = nil; self?.cooldowns[provider] = nil
                }
            }
            throw error
        }
    }
    func chatIdentity(_ provider: ManagedProvider) async throws -> DirectChatIdentity {
        guard !closed, [.youtube, .twitch].contains(provider) else { throw ProviderFailure(.unavailable) }
        guard canRequest(provider) else { throw ProviderFailure(.rateLimited) }
        try Task.checkCancellation()
        let attempt = UUID(), epoch = endingEpoch(provider), lease = endingIntentLease(provider)
        chatIdentityAttempts[provider] = attempt; chatAuthorizations[provider] = nil
        defer { if chatIdentityAttempts[provider] == attempt { chatIdentityAttempts[provider] = nil } }
        let expected = await vault.generation(provider)
        guard !closed, endingEpoch(provider) == epoch, lease.isCurrent(),
              chatIdentityAttempts[provider] == attempt, !Task.isCancelled else { throw CancellationError() }
        if provider == .twitch { try await validateTwitchIfStale() }
        let vault = vault
        let boundary = ProviderAPI { requested, request in
            guard requested == provider else { throw ProviderFailure(.invalidRequest) }
            return try await vault.send(provider, request: request, expectedGeneration: expected,
                                        authorizationIsCurrent: lease.isCurrent)
        }
        let channels = try await boundary.channels(provider), scopes = await vault.scopes(provider)
        let currentCredential = await vault.generation(provider)
        guard !closed, endingEpoch(provider) == epoch, lease.isCurrent(), currentCredential == expected,
              chatIdentityAttempts[provider] == attempt, !Task.isCancelled else { throw CancellationError() }
        guard channels.count == 1 else { throw ProviderFailure(.permission) }
        chatAuthorizations[provider] = .init(session: epoch, credential: expected, identity: attempt)
        accounts[provider]?.hasCredential = true; accounts[provider]?.scopes = scopes
        if accounts[provider]?.failure?.kind == .authorization { accounts[provider]?.failure = nil }
        return .init(channelID: channels[0].id, scopes: scopes)
    }
    private var lastTwitchValidation: (generation: UUID, at: TimeInterval)?
    private func validateTwitchIfStale(maxAge: TimeInterval = 30) async throws {
        let epoch = endingEpoch(.twitch)
        let expected = await vault.generation(.twitch)
        let hasToken = await vault.hasToken(.twitch)
        guard !closed, endingEpoch(.twitch) == epoch, !Task.isCancelled else { throw CancellationError() }
        let now = ProcessInfo.processInfo.systemUptime
        if hasToken, let cached = lastTwitchValidation, cached.generation == expected, now - cached.at < maxAge {
            return
        }
        if !hasToken || lastTwitchValidation?.generation != expected {
            lastTwitchValidation = nil
        }
        do {
            try await vault.validateTwitch()
        } catch {
            if lastTwitchValidation?.generation == expected || endingEpoch(.twitch) == epoch {
                lastTwitchValidation = nil
            }
            throw error
        }
        let current = await vault.generation(.twitch)
        if !closed, endingEpoch(.twitch) == epoch, current == expected {
            lastTwitchValidation = (current, ProcessInfo.processInfo.systemUptime)
        } else if lastTwitchValidation?.generation == expected {
            lastTwitchValidation = nil
        }
    }
    func refresh(_ provider: ManagedProvider) {
        guard canRequest(provider), [.youtube, .twitch, .restream].contains(provider) else { return }
        let generation = begin(provider, action: "Reading authorized channels and events")
        jobs[provider] = Task { [weak self] in
            guard let self else { return }
            do {
                if provider == .twitch { try await validateTwitchIfStale() }
                let api = api()
                let channels = try await api.channels(provider)
                let events = provider == .twitch ? [] : try await api.upcoming(provider)
                let scopes = provider == .restream ? (restream.providerGrantedScopes ?? []).sorted() : await vault.scopes(provider)
                guard isCurrent(provider, generation) else { return }
                accounts[provider]?.channels = channels
                // Eventual consistency or removal from an upcoming list is not
                // evidence of event completion. Retain acknowledged IDs as
                // unknown until an explicit ID read verifies their lifecycle.
                let present = Set(events.map(\.id))
                let retained = (accounts[provider]?.events ?? []).filter { !present.contains($0.id) }.map { event in
                    var cached = event
                    if cached.state != .ended { cached.state = .unknown }
                    return cached
                }
                accounts[provider]?.events = Self.merge(events + retained)
                accounts[provider]?.verifiedAt = Date(); accounts[provider]?.hasCredential = true
                accounts[provider]?.scopes = scopes
                finish(provider, generation)
            } catch { finish(provider, generation, error: error) }
        }
    }
    private static func merge(_ events: [ProviderEvent]) -> [ProviderEvent] {
        Dictionary(events.map { ($0.id, $0) }, uniquingKeysWith: { first, second in first.verifiedAt > second.verifiedAt ? first : second })
            .values.sorted { $0.verifiedAt > $1.verifiedAt }.prefix(2_000).sorted { ($0.scheduledAt ?? .distantFuture) < ($1.scheduledAt ?? .distantFuture) }
    }
    /// A cached public receipt can supply a stale timestamp/link for display.
    /// Call `event` before making a current-state or recovery assertion.
    func eventReceipt(_ binding: ProviderDestinationBinding) -> ProviderEvent? {
        guard !closed, let event = accounts[binding.provider]?.events.first(where: { $0.id == binding.eventID }),
              event.provider == binding.provider, event.channelID == binding.channelID else { return nil }
        return event
    }
    func event(_ binding: ProviderDestinationBinding, at now: Date = Date()) -> ProviderEvent? {
        guard accounts[binding.provider]?.verifiedAt != nil, accounts[binding.provider]?.failure == nil,
              let event = eventReceipt(binding), event.isFresh(at: now) else { return nil }
        return event
    }
    func recoveryEvents(activeIDs: [UUID], destinations: [StreamDestination]) -> [SessionRecoveryRemoteEvent] {
        activeIDs.prefix(10).map { id in
            guard let binding = destinations.first(where: { $0.id == id })?.providerBinding else { return .init(outputID: id) }
            return .init(outputID: id, eventID: binding.eventID, state: event(binding)?.state == .ended ? .ended : .unknown)
        }
    }
    /// An opaque process-local generation incorporates both account replacement
    /// and this workspace's retirement/authorization intent. Never journal it.
    /// Actual vault scopes, not cached UI metadata, authorize the GET boundary.
    func recoveryAuthorizationGeneration(_ provider: ManagedProvider = .youtube) async -> UUID? {
        guard !closed, provider == .youtube, !Task.isCancelled else { return nil }
        let epoch = endingEpoch(provider), credential = await vault.generation(provider)
        let present = await vault.hasToken(provider), scopes = await vault.scopes(provider)
        let finalCredential = await vault.generation(provider)
        guard present, scopes.contains(where: {
            ["https://www.googleapis.com/auth/youtube", "https://www.googleapis.com/auth/youtube.force-ssl",
             "https://www.googleapis.com/auth/youtube.readonly"].contains($0)
        }), !closed, endingEpoch(provider) == epoch, finalCredential == credential,
              !Task.isCancelled else { return nil }
        if let current = managedReadGenerations[provider], current.session == epoch, current.credential == credential { return current.token }
        let token = UUID()
        managedReadGenerations[provider] = (epoch, credential, token)
        return token
    }
    /// Shared by explicit recovery and managed-start reviews. This boundary
    /// accepts only three YouTube read resources; token/mutation endpoints are
    /// unavailable. Callers keep any raw API fields ephemeral and normalize
    /// public metadata before publishing it to views or portable documents.
    func managedReadRequest(_ original: URLRequest, provider: ManagedProvider = .youtube,
                            expectedGeneration: UUID) async throws -> Data {
        guard !closed, provider == .youtube else { throw ProviderFailure(.unavailable) }
        guard canRequest(provider) else { throw ProviderFailure(.rateLimited) }
        guard original.httpMethod == "GET", original.httpBody == nil, original.httpBodyStream == nil,
              let url = original.url, url.scheme == "https", url.host == "www.googleapis.com",
              url.user == nil, url.password == nil, url.fragment == nil, url.port == nil,
              ["/youtube/v3/channels", "/youtube/v3/liveBroadcasts", "/youtube/v3/liveStreams"].contains(url.path) else {
            throw ProviderFailure(.invalidRequest)
        }
        let current = await recoveryAuthorizationGeneration(provider)
        guard current == expectedGeneration, !closed,
              let generation = managedReadGenerations[provider], generation.token == expectedGeneration,
              generation.session == endingEpoch(provider) else { throw ProviderFailure(.authorization) }
        try Task.checkCancellation()
        var request = original
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        guard original.timeoutInterval.isFinite, original.timeoutInterval > 0 else { throw ProviderFailure(.invalidRequest) }
        request.timeoutInterval = min(30, max(0.1, original.timeoutInterval))
        let data = try await vault.send(provider, request: request, expectedGeneration: generation.credential, retryAuthorizedGET: false)
        let final = await recoveryAuthorizationGeneration(provider)
        guard final == expectedGeneration, !closed, generation.session == endingEpoch(provider) else { throw ProviderFailure(.authorization) }
        try Task.checkCancellation()
        return data
    }
    func verifyRecoveryEvent(_ identity: RecoveryEventIdentity) async throws -> RecoveryEventVerification {
        guard identity.provider == .youtube else { throw ProviderFailure(.unavailable) }
        guard let generation = await recoveryAuthorizationGeneration(.youtube) else { throw ProviderFailure(.authorization) }
        let reader = RecoveryEventReader { [weak self] provider, request in
            guard let self else { throw ProviderFailure(.unavailable) }
            return try await self.managedReadRequest(request, provider: provider, expectedGeneration: generation)
        }
        let receipt = try await reader.verify(identity)
        let final = await recoveryAuthorizationGeneration(.youtube)
        guard final == generation, !closed,
              managedReadGenerations[.youtube]?.session == endingEpoch(.youtube), !Task.isCancelled else { throw ProviderFailure(.authorization) }
        return receipt
    }
    func viewerReading(_ binding: ProviderDestinationBinding, now: Date = Date()) -> ProviderViewerReading {
        guard ProviderChannel.validID(binding.channelID),
              binding.provider != .youtube || binding.eventID.map(ProviderChannel.validID) == true else {
            return .init(count: nil, readAt: nil, freshness: .unavailable)
        }
        let key = Self.viewerKey(binding), date = viewerDates[key]
        guard !closed, accounts[binding.provider]?.hasCredential == true,
              accounts[binding.provider]?.failure == nil, let date else {
            return .init(count: nil, readAt: date, freshness: .unavailable)
        }
        let age = now.timeIntervalSince(date)
        guard age.isFinite, age >= 0 else { return .init(count: nil, readAt: date, freshness: .clockChanged) }
        guard age <= 60 else { return .init(count: nil, readAt: date, freshness: .expired) }
        guard let count = viewers[key], count >= 0 else { return .init(count: nil, readAt: date, freshness: .unavailable) }
        return .init(count: count, readAt: date, freshness: .current)
    }
    func viewerCount(_ binding: ProviderDestinationBinding, at now: Date = Date()) -> Int? { viewerReading(binding, now: now).count }
    static func viewerKey(_ binding: ProviderDestinationBinding) -> String {
        // Twitch reports public channel metrics; an imported stray event ID must
        // not alias two broadcasters or split the same broadcaster's reading.
        let resource: String
        if binding.provider == .twitch { resource = binding.channelID }
        else if binding.provider == .youtube { resource = "\(binding.channelID):\(binding.eventID ?? "")" }
        else { resource = binding.eventID ?? binding.channelID }
        return "\(binding.provider.rawValue):\(resource)"
    }
    func refreshLive(_ binding: ProviderDestinationBinding) {
        guard canRequest(binding.provider) else { return }
        let provider = binding.provider, generation = begin(binding.provider, action: "Reading remote broadcast state")
        jobs[provider] = Task { [weak self] in
            guard let self else { return }
            do {
                let api = api()
                var event: ProviderEvent?, count: Int?
                if provider == .youtube, let id = binding.eventID {
                    event = try await api.youtubeEvent(id: id)
                    guard event?.channelID == binding.channelID else { throw ProviderFailure(.permission) }
                    count = try await api.youtubeViewers(eventID: id)
                } else if provider == .twitch { count = try await api.twitchViewers(channelID: binding.channelID) }
                else { throw ProviderFailure(.unavailable) }
                guard isCurrent(provider, generation) else { return }
                if let event { accounts[provider]?.events = Self.merge((accounts[provider]?.events ?? []).filter { $0.id != event.id } + [event]) }
                viewers[Self.viewerKey(binding)] = count; viewerDates[Self.viewerKey(binding)] = Date()
                accounts[provider]?.verifiedAt = Date(); accounts[provider]?.hasCredential = true
                finish(provider, generation)
            } catch {
                guard isCurrent(provider, generation) else { return }
                viewers[Self.viewerKey(binding)] = nil
                finish(provider, generation, error: error)
            }
        }
    }
    /// The UI awaits this before adding a disabled draft. Credentials pass only
    /// from the authorized API into DestinationSession's Keychain-backed editor.
    func importConnection(provider: ManagedProvider, channel: ProviderChannel, event: ProviderEvent?, endpoint: String) async throws -> DestinationCredentials {
        guard canRequest(provider) else { throw ProviderFailure(.rateLimited) }
        guard !closed, channel.provider == provider, !Task.isCancelled else { throw ProviderFailure(.authorization) }
        if provider == .restream {
            // Relay ingest is account-wide, not an event or downstream-channel
            // binding. Reject a selected event rather than guessing its key.
            guard event == nil, restream.hasProviderAuthorization,
                  let credential = restream.providerAuthorizationGeneration,
                  let scopes = restream.providerGrantedScopes,
                  scopes.isSuperset(of: ["channels.read", "stream.read"]) else { throw ProviderFailure(.permission) }
            let lease = endingIntentLease(.restream)
            let api = ProviderAPI { [weak self] requested, request in
                guard let self, requested == .restream else { throw ProviderFailure(.invalidRequest) }
                return try await self.restreamImportRead(request, credential: credential, lease: lease)
            }
            do {
                let connection = try await api.restreamIngest(channelID: channel.id)
                try Task.checkCancellation()
                guard !closed, lease.isCurrent(), restream.hasProviderAuthorization,
                      restream.providerAuthorizationGeneration == credential,
                      restream.providerGrantedScopes?.isSuperset(of: ["channels.read", "stream.read"]) == true else { throw CancellationError() }
                return connection
            }
            catch {
                try Task.checkCancellation()
                guard !closed, lease.isCurrent(), restream.providerAuthorizationGeneration == credential else { throw CancellationError() }
                if let failure = error as? ProviderFailure {
                    accounts[.restream]?.failure = failure
                    if failure.kind == .rateLimited {
                        let delay = max(1, failure.retryAfter ?? 60)
                        accounts[.restream]?.retryUntil = Date().addingTimeInterval(delay)
                        cooldowns[.restream]?.cancel()
                        cooldowns[.restream] = Task { [weak self] in
                            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                            self?.accounts[.restream]?.retryUntil = nil; self?.cooldowns[.restream] = nil
                        }
                    }
                }
                throw error
            }
        }
        if provider == .youtube, let event {
            let api = api(), current = try await api.youtubeEvent(id: event.id)
            guard current.channelID == channel.id, [.upcoming, .live].contains(current.state) else { throw ProviderFailure(.invalidRequest) }
            return try await api.youtubeIngest(eventID: event.id)
        }
        if provider == .twitch {
            guard let url = URL(string: endpoint), ["rtmp", "rtmps"].contains(url.scheme ?? ""), url.host != nil else { throw ProviderFailure(.invalidRequest) }
            let lease = endingIntentLease(.twitch), credential = await vault.generation(.twitch)
            guard !closed, lease.isCurrent(), !Task.isCancelled else { throw CancellationError() }
            let api = ProviderAPI { [weak self] requested, request in
                guard let self, requested == .twitch else { throw ProviderFailure(.invalidRequest) }
                return try await self.twitchImportRead(request, credential: credential, lease: lease)
            }
            do {
                guard try await api.channels(.twitch).contains(where: { $0.id == channel.id }) else { throw ProviderFailure(.permission) }
                let key = try await api.twitchStreamKey(channelID: channel.id)
                let current = await vault.generation(.twitch)
                try Task.checkCancellation()
                guard !closed, lease.isCurrent(), current == credential else { throw CancellationError() }
                return .init(endpoint: endpoint, streamKey: key)
            } catch {
                try Task.checkCancellation()
                let revoked = (error as? ProviderFailure)?.kind == .authorization
                    ? await vault.revocationGeneration(.twitch, previous: credential) : nil
                let current = await vault.generation(.twitch)
                try Task.checkCancellation()
                guard !closed, lease.isCurrent(), current == credential || current == revoked else { throw CancellationError() }
                if let failure = error as? ProviderFailure {
                    accounts[.twitch]?.failure = failure
                    if failure.kind == .authorization {
                        lastTwitchValidation = nil
                        accounts[.twitch]?.hasCredential = false; accounts[.twitch]?.verifiedAt = nil; accounts[.twitch]?.scopes = []
                        chatAuthorizations[.twitch] = nil; directChat?.stop(.twitch)
                    }
                    if failure.kind == .rateLimited {
                        let delay = max(1, failure.retryAfter ?? 60)
                        accounts[.twitch]?.retryUntil = Date().addingTimeInterval(delay)
                        cooldowns[.twitch]?.cancel()
                        cooldowns[.twitch] = Task { [weak self] in
                            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                            self?.accounts[.twitch]?.retryUntil = nil; self?.cooldowns[.twitch] = nil
                        }
                    }
                }
                throw error
            }
        }
        throw ProviderFailure(.unavailable)
    }
    private func twitchImportRead(_ request: URLRequest, credential: UUID, lease: ProviderEndingIntentLease) async throws -> Data {
        guard !closed, lease.isCurrent(), request.httpMethod == "GET",
              ["/helix/users", "/helix/streams/key"].contains(request.url?.path ?? "") else { throw ProviderFailure(.authorization) }
        try Task.checkCancellation()
        let data = try await vault.send(.twitch, request: request, expectedGeneration: credential,
            authorizationIsCurrent: { lease.isCurrent() }, requiredAnyScope: ["channel:read:stream_key"])
        let current = await vault.generation(.twitch)
        guard !closed, lease.isCurrent(), current == credential else { throw CancellationError() }
        try Task.checkCancellation()
        return data
    }
    private func restreamImportRead(_ request: URLRequest, credential: UUID, lease: ProviderEndingIntentLease) async throws -> Data {
        func validate() throws {
            guard !closed, lease.isCurrent(), restream.hasProviderAuthorization,
                  restream.providerAuthorizationGeneration == credential,
                  restream.providerGrantedScopes?.isSuperset(of: ["channels.read", "stream.read"]) == true else { throw ProviderFailure(.authorization) }
            guard canRequest(.restream) else { throw ProviderFailure(.rateLimited) }
            try Task.checkCancellation()
        }
        try validate()
        guard request.httpMethod == "GET", request.httpBody == nil, request.httpBodyStream == nil,
              let url = request.url, url.scheme == "https", url.host == "api.restream.io",
              url.user == nil, url.password == nil, url.port == nil, url.fragment == nil, url.query == nil,
              ["/v2/user/channels", "/v2/user/ingest", "/v2/user/streamKey", "/v2/server/all"].contains(url.path) else { throw ProviderFailure(.invalidRequest) }
        let data: Data
        if url.path == "/v2/server/all" {
            // Public discovery never receives the user's bearer credential.
            var publicRequest = request; publicRequest.setValue(nil, forHTTPHeaderField: "Authorization")
            let (bytes, response) = try await transport(publicRequest)
            try validate()
            try ProviderFailure.check(data: bytes, response: response)
            data = bytes
        } else {
            data = try await restream.authorizedProviderRequest(request)
        }
        try validate()
        return data
    }
    @discardableResult func createYouTube(_ draft: YouTubeEventDraft, channelID: String? = nil) -> UUID? {
        guard pending.canCreate, let channelID = channelID ?? (snapshot(.youtube).channels.count == 1 ? snapshot(.youtube).channels.first?.id : nil) else { return nil }
        return runScheduling(action: "Create event") { api in
            let owned = try await api.channels(.youtube)
            guard owned.contains(where: { $0.id == channelID }) else { throw ProviderFailure(.permission) }
            try Task.checkCancellation()
            let event = try await api.createYouTubeEvent(draft)
            guard event.channelID == channelID else { throw ProviderFailure(.invalidResponse) }
            return .event(event)
        }
    }
    func editYouTube(eventID: String, draft: YouTubeEventDraft) {
        guard let owner = snapshot(.youtube).events.first(where: { $0.id == eventID })?.channelID else { return }
        mutateYouTube { try await $0.editYouTubeEvent(id: eventID, title: draft.title, description: draft.description, scheduledAt: draft.scheduledAt, privacy: draft.privacy, expectedChannelID: owner) }
    }
    func uploadYouTubeThumbnail(eventID: String, channelID: String, image: Data, mimeType: String) {
        guard canRequest(.youtube) else { return }
        lastThumbnailReceipt = nil
        let generation = begin(.youtube, action: "Uploading the selected event thumbnail")
        jobs[.youtube] = Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await api().uploadYouTubeThumbnail(eventID: eventID, expectedChannelID: channelID, image: image, mimeType: mimeType)
                guard isCurrent(.youtube, generation) else { return }
                lastThumbnailReceipt = (eventID, Date())
                finish(.youtube, generation)
            } catch { finish(.youtube, generation, error: error) }
        }
    }
    func completeYouTube(eventID: String) { mutateYouTube { try await $0.completeYouTubeEvent(id: eventID) } }
    func refreshYouTubeStreams() {
        guard canRequest(.youtube), !snapshot(.youtube).isWorking else { return }
        let generation = begin(.youtube, action: "Reading owned YouTube streams"), boundary = api()
        jobs[.youtube] = Task { [weak self] in
            do {
                let streams = try await boundary.youtubeStreams()
                guard let self, self.isCurrent(.youtube, generation) else { return }
                let seen = Set(streams.map(\.id))
                let cached = self.youtubeStreams.filter { !seen.contains($0.id) }.map { stream in
                    var value = stream; value.state = .unknown; value.verifiedAt = .distantPast; return value
                }
                self.youtubeStreams = Array((streams + cached).prefix(2000))
                self.finish(.youtube, generation)
            } catch { self?.finish(.youtube, generation, error: error) }
        }
    }
    func createYouTubeStream(_ draft: YouTubeStreamDraft, channelID: String) {
        guard pending.canCreate else { return }
        runScheduling(action: "Create stream") { api in
            .stream(try await api.createYouTubeStream(draft, expectedChannelID: channelID))
        }
    }
    func reviewYouTubeBinding(eventID: String, streamID: String, channelID: String) {
        runScheduling(action: "Review binding", id: eventID, mutating: false) { api in
            .review(try await api.reviewYouTubeBinding(eventID: eventID, streamID: streamID, expectedChannelID: channelID))
        }
    }
    func clearBindingReview() { bindingReview = nil }
    func bindYouTube(_ review: YouTubeBindingReview, replacingExisting: Bool = false) {
        guard pending.canRetain([.init(review.event), .init(review.stream)]) else { return }
        runScheduling(action: "Bind event to stream", id: review.event.id) { api in
            .bound(try await api.bindYouTube(review, replacingExisting: replacingExisting), review.stream,
                   observed: review.event.boundStreamID == review.stream.id)
        }
    }
    private enum SchedulingOutcome: Sendable {
        case event(ProviderEvent), stream(YouTubeLiveStream), review(YouTubeBindingReview)
        case bound(ProviderEvent, YouTubeLiveStream, observed: Bool)
    }
    @discardableResult private func runScheduling(action: String, id: String = "", mutating: Bool = true,
                               operation: @escaping @Sendable (ProviderAPI) async throws -> SchedulingOutcome) -> UUID? {
        guard canRequest(.youtube), !snapshot(.youtube).isWorking,
              snapshot(.youtube).scopes.contains("https://www.googleapis.com/auth/youtube") ||
              snapshot(.youtube).scopes.contains("https://www.googleapis.com/auth/youtube.force-ssl") else { return nil }
        let generation = begin(.youtube, action: action)
        let lease = endingIntentLease(.youtube), vault = vault
        pendingScheduling = (generation, action, id, mutating)
        jobs[.youtube] = Task { [weak self] in
            do {
                // Ownership reads and their following mutation must use one
                // account, even when another workspace replaces the shared
                // machine credential between requests. Scope checks occur in
                // the vault again after a token refresh, before HTTP admission.
                let credential = await vault.generation(.youtube)
                let boundary = ProviderAPI { provider, request in
                    guard provider == .youtube else { throw ProviderFailure(.invalidRequest) }
                    var scopes: Set<String> = ["https://www.googleapis.com/auth/youtube", "https://www.googleapis.com/auth/youtube.force-ssl"]
                    if (request.httpMethod ?? "GET") == "GET" { scopes.insert("https://www.googleapis.com/auth/youtube.readonly") }
                    return try await vault.send(provider, request: request, expectedGeneration: credential,
                                                authorizationIsCurrent: lease.isCurrent, requiredAnyScope: scopes)
                }
                let result = try await operation(boundary)
                let currentCredential = await vault.generation(.youtube)
                guard lease.isCurrent(), currentCredential == credential else { throw CancellationError() }
                guard let self, self.isCurrent(.youtube, generation) else { return }
                var event: ProviderEvent?, stream: YouTubeLiveStream?, state = ProviderSchedulingReceipt.State.acknowledged
                switch result {
                case .event(let value): event = value
                case .stream(let value): stream = value
                case .review(let value): self.bindingReview = value; state = .observed
                case .bound(let value, let source, let observed): event = value; stream = source; state = observed ? .observed : .acknowledged
                }
                // Synchronously retain acknowledged IDs before any subsequent
                // request; bind failure never replaces the earlier stream ID.
                var retained: [ProviderPendingRecord] = []
                if let event {
                    self.accounts[.youtube]?.events = Self.merge((self.accounts[.youtube]?.events ?? []).filter { $0.id != event.id } + [event])
                    retained.append(.init(event))
                }
                if let stream {
                    self.youtubeStreams.removeAll { $0.id == stream.id }; self.youtubeStreams.insert(stream, at: 0)
                    retained.append(.init(stream))
                }
                if !retained.isEmpty { self.pending.retain(retained) }
                self.lastSchedulingReceipt = .init(action: action, resourceID: event?.id ?? stream?.id ?? id, state: state, failure: nil, operationID: generation)
                self.pendingScheduling = nil
                self.finish(.youtube, generation)
            } catch {
                guard let self, self.isCurrent(.youtube, generation) else { return }
                let failure = Self.failure(error)
                self.lastSchedulingReceipt = .init(action: action, resourceID: id,
                    state: !mutating || [.permission, .authorization, .rateLimited, .invalidRequest].contains(failure.kind) ? .blocked : .unconfirmed, failure: failure, operationID: generation)
                self.pendingScheduling = nil
                self.finish(.youtube, generation, error: error)
            }
        }
        return generation
    }
    func cancelScheduling(_ operationID: UUID) {
        guard pendingScheduling?.generation == operationID else { return }
        cancel(.youtube)
    }
    /// Independent explicit ending operations do not cancel metadata work or
    /// another target's completion. OAuth replacement still invalidates them.
    func endRemote(_ binding: ProviderDestinationBinding, reviewOnly: Bool = false) async -> ProviderCompletionReceipt {
        guard binding.provider == .youtube, let id = binding.eventID else { return .init(.unsupported) }
        guard !closed, !Task.isCancelled else { return .init(.blocked, failure: .init(.authorization)) }
        guard canRequest(.youtube) else { return .init(.blocked, failure: .init(.rateLimited)) }
        let epoch = endingEpoch(.youtube), lease = endingIntentLease(.youtube)
        let credential = await vault.generation(.youtube)
        let scopes = await vault.scopes(.youtube)
        let finalCredential = await vault.generation(.youtube)
        guard !closed, endingEpoch(.youtube) == epoch, lease.isCurrent(), credential == finalCredential, !Task.isCancelled else {
            return .init(.blocked, failure: .init(.authorization))
        }
        let canWrite = scopes.contains("https://www.googleapis.com/auth/youtube") || scopes.contains("https://www.googleapis.com/auth/youtube.force-ssl")
        guard canWrite || (reviewOnly && scopes.contains("https://www.googleapis.com/auth/youtube.readonly")) else {
            return .init(.blocked, failure: .init(.permission))
        }
        let vault = vault
        let boundary = ProviderAPI { provider, original in
            guard provider == .youtube, lease.isCurrent(), !Task.isCancelled,
                  let url = original.url, url.scheme == "https", url.host == "www.googleapis.com",
                  url.user == nil, url.password == nil, url.port == nil, url.fragment == nil,
                  original.httpBody == nil, original.httpBodyStream == nil else { throw ProviderFailure(.authorization) }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let isGet = original.httpMethod == "GET" &&
                ((url.path == "/youtube/v3/channels" && query.filter { $0.name == "mine" }.map(\.value) == ["true"]) ||
                 (url.path == "/youtube/v3/liveBroadcasts" && query.filter { $0.name == "id" }.map(\.value) == [id]))
            let isEnd = !reviewOnly && original.httpMethod == "POST" && url.path == "/youtube/v3/liveBroadcasts/transition" &&
                query.filter { $0.name == "id" }.map(\.value) == [id] &&
                query.filter { $0.name == "broadcastStatus" }.map(\.value) == ["complete"]
            guard isGet || isEnd else { throw ProviderFailure(.invalidRequest) }
            var requiredScopes: Set<String> = ["https://www.googleapis.com/auth/youtube", "https://www.googleapis.com/auth/youtube.force-ssl"]
            if isGet { requiredScopes.insert("https://www.googleapis.com/auth/youtube.readonly") }
            return try await vault.send(provider, request: original, expectedGeneration: credential,
                                        retryAuthorizedGET: false, authorizationIsCurrent: lease.isCurrent, requiredAnyScope: requiredScopes)
        }
        let result = reviewOnly ? await boundary.reviewYouTubeEnd(id: id, expectedChannelID: binding.channelID)
            : await boundary.endYouTubeEvent(id: id, expectedChannelID: binding.channelID)
        let receiptCredential = await vault.generation(.youtube)
        guard !closed, endingEpoch(.youtube) == epoch, lease.isCurrent(), receiptCredential == credential, !Task.isCancelled else {
            return .init(.unconfirmed, failure: .init(.unavailable))
        }
        if let event = result.event {
            accounts[.youtube]?.events = Self.merge((accounts[.youtube]?.events ?? []).filter { $0.id != event.id } + [event])
            accounts[.youtube]?.verifiedAt = result.receivedAt
        } else if let index = accounts[.youtube]?.events.firstIndex(where: { $0.id == id }) {
            accounts[.youtube]?.events[index].state = .unknown
        }
        accounts[.youtube]?.failure = result.failure
        if let failure = result.failure {
            accounts[.youtube]?.verifiedAt = nil
            if failure.kind == .authorization { accounts[.youtube]?.hasCredential = false; directChat?.stop(.youtube) }
            if failure.kind == .rateLimited {
                let delay = max(1, failure.retryAfter ?? 60)
                accounts[.youtube]?.retryUntil = Date().addingTimeInterval(delay)
                cooldowns[.youtube]?.cancel()
                cooldowns[.youtube] = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    self?.accounts[.youtube]?.retryUntil = nil; self?.cooldowns[.youtube] = nil
                }
            }
        }
        return result
    }
    func canRequest(_ provider: ManagedProvider) -> Bool {
        !closed && accounts[provider]?.localCredentialFailure == nil && (accounts[provider]?.retryUntil ?? .distantPast) <= Date()
    }
    private func mutateYouTube(_ operation: @escaping @Sendable (ProviderAPI) async throws -> ProviderEvent) {
        guard canRequest(.youtube) else { return }
        let generation = begin(.youtube, action: "Saving a YouTube event change")
        jobs[.youtube] = Task { [weak self] in
            guard let self else { return }
            do {
                let event = try await operation(api())
                guard isCurrent(.youtube, generation) else { return }
                accounts[.youtube]?.events = Self.merge((accounts[.youtube]?.events ?? []).filter { $0.id != event.id } + [event])
                if pending.document.records.contains(where: { $0.kind == .event && $0.providerID == event.id && $0.channelID == event.channelID }) {
                    pending.retain([.init(event)])
                }
                accounts[.youtube]?.verifiedAt = Date()
                finish(.youtube, generation)
            } catch { finish(.youtube, generation, error: error) }
        }
    }
    func deleteYouTube(eventID: String) {
        guard canRequest(.youtube), let owner = snapshot(.youtube).events.first(where: { $0.id == eventID })?.channelID else { return }
        let generation = begin(.youtube, action: "Deleting the selected upcoming YouTube event")
        jobs[.youtube] = Task { [weak self] in
            guard let self else { return }
            do {
                try await api().deleteYouTubeEvent(id: eventID, expectedChannelID: owner)
                guard isCurrent(.youtube, generation) else { return }
                accounts[.youtube]?.events.removeAll { $0.id == eventID }
                pending.remove("youtube:event:\(eventID)")
                finish(.youtube, generation)
            } catch { finish(.youtube, generation, error: error) }
        }
    }
    func setTwitchTitle(channelID: String, title: String) {
        guard canRequest(.twitch) else { return }
        let generation = begin(.twitch, action: "Updating the Twitch channel title")
        jobs[.twitch] = Task { [weak self] in
            guard let self else { return }
            do { try await api().setTwitchTitle(channelID: channelID, title: title); finish(.twitch, generation) }
            catch { finish(.twitch, generation, error: error) }
        }
    }
}

/// Workspace-local explicit scheduling intent. It never stores credentials,
/// changes destination bindings, starts ingest, or replays a remote mutation.
@MainActor final class ProviderShowSchedulingCoordinator: ObservableObject {
    struct Target: Identifiable {
        enum State: String {
            case queued, creating, acknowledged, existingEvent, manualRequired, blocked, unconfirmed
            var label: String {
                switch self {
                case .queued: "Waiting"
                case .creating: "Creating event"
                case .acknowledged: "Creation acknowledged"
                case .existingEvent: "Existing event selected"
                case .manualRequired: "Manual action required"
                case .blocked: "Blocked"
                case .unconfirmed: "Unconfirmed"
                }
            }
        }
        let id: UUID
        let name: String
        let binding: ProviderDestinationBinding?
        var state: State
        var eventID: String?
        var detail: String
    }
    @Published private(set) var targets: [Target] = []
    @Published private(set) var title = ""
    @Published private(set) var timezone = ""
    @Published private(set) var scheduledAt: Date?
    @Published private(set) var running = false
    private weak var accounts: ProviderAccountSession?
    private var receiptSubscription: AnyCancellable?
    private var draft = YouTubeEventDraft()
    private var epoch = UUID()
    private var operationID: UUID?
    private var activeChannel: String?
    init(accounts: ProviderAccountSession) {
        self.accounts = accounts
        receiptSubscription = accounts.$lastSchedulingReceipt.sink { [weak self] receipt in
            guard let receipt else { return }; self?.receive(receipt)
        }
    }
    /// One explicit submission per plan. Retrying an ambiguous creation requires
    /// reviewing provider state first and deliberately creating a new plan.
    func schedule(_ draft: YouTubeEventDraft, timezone: String, destinations: [StreamDestination]) {
        guard !running, targets.isEmpty, !destinations.isEmpty, destinations.count <= 64,
              Set(destinations.map(\.id)).count == destinations.count,
              TimeZone(identifier: timezone) != nil, (try? draft.validate()) != nil else { return }
        epoch = UUID(); self.draft = draft; title = draft.title
        self.timezone = timezone; scheduledAt = draft.scheduledAt
        targets = destinations.map { destination in
            let binding = destination.providerBinding
            if let eventID = binding?.eventID, binding?.provider == .youtube {
                return Target(id: destination.id, name: destination.name, binding: binding, state: .existingEvent,
                    eventID: eventID, detail: "Existing event selected. Refresh and edit this stable ID in the provider account; no new event was created.")
            }
            if binding?.provider == .youtube {
                return Target(id: destination.id, name: destination.name, binding: binding, state: .queued,
                    detail: "Waiting for an explicit YouTube creation acknowledgment.")
            }
            return Target(id: destination.id, name: destination.name, binding: binding, state: .manualRequired,
                detail: "Schedule and start externally in \(binding?.provider.name ?? "the destination provider"). Stream has no supported event-creation grant for this destination.")
        }
        // A selected existing event is an explicit channel-level choice. Never
        // create a second broadcast for another destination on that channel.
        let channels = Set(targets.filter { $0.binding?.provider == .youtube }.compactMap { $0.binding?.channelID })
        for channel in channels {
            let ids = Set(targets.filter { $0.binding?.provider == .youtube && $0.binding?.channelID == channel }.compactMap(\.eventID))
            if ids.count > 1 {
                for index in targets.indices where targets[index].binding?.provider == .youtube && targets[index].binding?.channelID == channel {
                    targets[index].state = .blocked
                    targets[index].detail = "Conflicting existing event IDs for one YouTube channel. Select one event before scheduling; no request sent."
                }
            } else if let id = ids.first {
                for index in targets.indices where targets[index].binding?.provider == .youtube && targets[index].binding?.channelID == channel && targets[index].state == .queued {
                    targets[index].state = .existingEvent; targets[index].eventID = id
                    targets[index].detail = "This channel already has a selected event. Review the shared existing ID; the destination binding was not changed and no new event was created."
                }
            }
        }
        running = true; advance()
    }
    func cancel() {
        running = false; epoch = UUID()
        for index in targets.indices where targets[index].state == .queued {
            targets[index].state = .blocked; targets[index].detail = "Cancelled before a remote request."
        }
        if let operationID { accounts?.cancelScheduling(operationID) }
        self.operationID = nil; activeChannel = nil
    }
    func newPlan() { guard !running else { return }; epoch = UUID(); targets = []; title = ""; scheduledAt = nil }
    private func advance() {
        guard running else { return }
        guard let index = targets.firstIndex(where: { $0.state == .queued }), let accounts else { running = false; return }
        let channel = targets[index].binding!.channelID
        // Multiple destinations for one channel share one acknowledged event.
        if let prior = targets.first(where: { $0.binding?.channelID == channel && $0.state == .acknowledged }) {
            update(channel, state: .acknowledged, eventID: prior.eventID, detail: "Shared acknowledged event for this channel.")
            advance(); return
        }
        let snapshot = accounts.snapshot(.youtube)
        guard snapshot.verifiedAt != nil, snapshot.channels.contains(where: { $0.id == channel }),
              let id = accounts.createYouTube(draft, channelID: channel) else {
            update(channel, state: .blocked, detail: "Account, owned channel, write scope, cooldown, catalog, or another account operation blocks creation. Review the provider account; this plan does not retry.")
            advance(); return
        }
        activeChannel = channel; operationID = id
        update(channel, state: .creating, detail: "One explicit creation request. Cancelling cannot undo a request already sent.")
    }
    private func receive(_ receipt: ProviderSchedulingReceipt) {
        guard let operationID, receipt.operationID == operationID, let channel = activeChannel else { return }
        self.operationID = nil; activeChannel = nil
        switch receipt.state {
        case .acknowledged, .observed:
            update(channel, state: .acknowledged, eventID: receipt.resourceID,
                   detail: "YouTube acknowledged this stable event ID. Bind/import ingest and upload the thumbnail separately; automatic start/stop remain disabled.")
        case .blocked:
            update(channel, state: .blocked, detail: "Provider rejected or blocked this operation. Review account permissions, cooldown and provider state; no automatic retry.")
        case .unconfirmed:
            update(channel, state: .unconfirmed, detail: "Remote creation is unconfirmed. It may have succeeded. Refresh YouTube and recover the existing ID before considering another creation.")
            running = false
            for index in targets.indices where targets[index].state == .queued {
                targets[index].state = .blocked; targets[index].detail = "Stopped after an unconfirmed operation; no remote request sent."
            }
        }
        let expected = epoch
        Task { [weak self] in guard let self, self.epoch == expected else { return }; self.advance() }
    }
    private func update(_ channel: String, state: Target.State, eventID: String? = nil, detail: String) {
        for index in targets.indices where targets[index].binding?.provider == .youtube &&
            targets[index].binding?.channelID == channel && [.queued, .creating].contains(targets[index].state) {
            targets[index].state = state; targets[index].eventID = eventID; targets[index].detail = detail
        }
    }
}
