import Foundation
import StreamCore
import AuthenticationServices
import Observation
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif
import os

private let chatLog = Logger(subsystem: "com.joeblau.Stream", category: "chat")

// MARK: - Restream API constants

enum RestreamAPI {
    /// Callback for personal apps and for broker completion.
    static let redirectScheme = "streamchat"
    static let redirectURI = "streamchat://oauth"
    static let authorizeURL = "https://api.restream.io/login"
    static let tokenURL = URL(string: "https://api.restream.io/oauth/token")!
    static let chatWebSocketURL = "wss://chat.api.restream.io/ws"
}

// MARK: - A single unified chat message (aggregated across platforms)

struct ChatMessage: Identifiable, Sendable {
    let id = UUID()
    let author: String
    let text: String
    let platform: String?
}

// MARK: - App-only Keychain for broker configuration and device-bound grants

private enum RestreamKeychain {
    #if os(macOS)
    private static let service = "com.joeblau.Stream.mac.restream"
    #else
    private static let service = "com.joeblau.Stream.restream"
    #endif

    @discardableResult static func set(_ value: String?, for account: String) -> Bool {
        return write(value, for: account)
    }
    private static func write(_ value: String?, for account: String) -> Bool {
        #if STREAM_NATIVE_VALIDATION
        return false
        #else
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account]
        guard let value, !value.isEmpty else {
            let result = SecItemDelete(base as CFDictionary)
            return result == errSecSuccess || result == errSecItemNotFound
        }
        let values: [String: Any] = [kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let updated = SecItemUpdate(base as CFDictionary, values as CFDictionary)
        if updated == errSecSuccess { return true }
        guard updated == errSecItemNotFound else { return false }
        var attrs = base
        for (key, value) in values { attrs[key] = value }
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
        #endif
    }
    static func get(_ account: String) -> String? {
        return read(account, service: service)
    }
    private static func read(_ account: String, service: String) -> String? {
        #if STREAM_NATIVE_VALIDATION
        return nil
        #else
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account,
            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
        #endif
    }
}

// MARK: - Restream OAuth2 + unified-chat controller

@MainActor
@Observable
final class RestreamChat: NSObject {
    enum Status: Equatable {
        case needsCredentials   // trusted broker not configured
        case signedOut          // credentials set, no token
        case connecting
        case connected
        case failed(String)
    }

    private(set) var status: Status = .needsCredentials
    private(set) var messages: [ChatMessage] = []

    @ObservationIgnored private var brokerURL = RestreamKeychain.get("brokerOrigin")
        ?? (Bundle.main.object(forInfoDictionaryKey: "StudioRestreamAuthorizationOrigin") as? String)
        ?? ""
    @ObservationIgnored private var brokerSession: RestreamBrokerSession?
    @ObservationIgnored private var authorizationJob: Task<Void, Never>?
    @ObservationIgnored private let brokerStore = RestreamBrokerGrantStore(
        readGrant: { RestreamKeychain.get("brokerGrant") },
        writeGrant: { RestreamKeychain.set($0, for: "brokerGrant") },
        isRetired: { UserDefaults.standard.bool(forKey: "restream.broker.retired.v1") },
        setRetired: { value in
            UserDefaults.standard.set(value, forKey: "restream.broker.retired.v1")
            return true
        })
    private struct PersonalAccount: Codable {
        var clientID: String
        var clientSecret: String
        var access: String?
        var refresh: String?
        var scopes: Set<String>?
        var expiresAt: Date?

        static func load() -> Self? {
            if let stored = RestreamKeychain.get("personalAccount") {
                return try? JSONDecoder().decode(Self.self, from: Data(stored.utf8))
            }
            guard let id = RestreamKeychain.get("clientID"), !id.isEmpty,
                  let secret = RestreamKeychain.get("clientSecret"), !secret.isEmpty else { return nil }
            let scopes = RestreamKeychain.get("grantedScopes").flatMap {
                try? JSONDecoder().decode(Set<String>.self, from: Data($0.utf8))
            }
            return Self(clientID: id, clientSecret: secret, access: RestreamKeychain.get("accessToken"),
                        refresh: RestreamKeychain.get("refreshToken"), scopes: scopes, expiresAt: nil)
        }
    }
    private var personal: PersonalAccount?
    @ObservationIgnored private var oauthState: String?
    var usesAuthorizationService: Bool { configuredBroker != nil }
    private var accessToken: String? { usesAuthorizationService ? brokerSession?.authorizedGrant?.access : personal?.access }
    private var accessTokenExpiresAt: Date? { usesAuthorizationService ? brokerSession?.authorizedGrant?.expiresAt : personal?.expiresAt }
    private var grantedScopes: Set<String>? { usesAuthorizationService ? brokerSession?.authorizedGrant.map { Set($0.scopes) } : personal?.scopes }
    private func persist(_ account: PersonalAccount) -> Bool {
        guard let data = try? JSONEncoder().encode(account),
              RestreamKeychain.set(String(decoding: data, as: UTF8.self), for: "personalAccount") else {
            status = .failed("Restream credentials could not be saved in Keychain.")
            return false
        }
        personal = account
        #if os(macOS)
        notifyProviderAuthorizationChange()
        #endif
        return true
    }
    func savePersonalCredentials(id: String, secret: String) -> Bool {
        let id = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !usesAuthorizationService, !id.isEmpty, !secret.isEmpty else { return false }
        if personal?.clientID == id, personal?.clientSecret == secret { return true }
        cancelConnection()
        guard persist(PersonalAccount(clientID: id, clientSecret: secret)) else { return false }
        status = .signedOut
        return true
    }
    #if os(macOS)
    var hasProviderAuthorization: Bool { hasCredentials && accessToken != nil }
    var providerAuthorizationGeneration: UUID? { accessToken == nil ? nil : sessionGeneration }
    var providerGrantedScopes: Set<String>? { grantedScopes }

    /// The account boundary exposes documented REST data, never tokens. A GET
    /// may refresh once after 401; mutations are never replayed automatically.
    func authorizedProviderRequest(_ request: URLRequest) async throws -> Data {
        guard request.url?.scheme == "https", request.url?.host == "api.restream.io",
              request.url?.path.hasPrefix("/v2/user/") == true,
              request.url?.user == nil, request.url?.password == nil, request.url?.port == nil, request.url?.fragment == nil else { throw ProviderFailure(.invalidRequest) }
        try Task.checkCancellation()
        let generation = sessionGeneration
        guard hasCredentials, let token = accessToken else { throw ProviderFailure(.authorization) }
        var req = request; req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        var (data, response) = try await ProviderHTTP.shared.send(req)
        guard sessionGeneration == generation, hasProviderAuthorization else { throw CancellationError() }
        try Task.checkCancellation()
        if response.statusCode == 401 && (request.httpMethod ?? "GET") == "GET" {
            guard await refreshAccessToken(), sessionGeneration == generation, let token = accessToken else { throw ProviderFailure(.authorization) }
            try Task.checkCancellation()
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            (data, response) = try await ProviderHTTP.shared.send(req)
        }
        guard sessionGeneration == generation, hasProviderAuthorization else { throw CancellationError() }
        try Task.checkCancellation()
        try ProviderFailure.check(data: data, response: response)
        return data
    }

    @ObservationIgnored var onStudioEnvelope: ((Data) -> Void)?
    @ObservationIgnored var onStudioReset: (() -> Void)?
    @ObservationIgnored var onProviderAuthorizationChange: (@MainActor () -> Void)?

    private func notifyProviderAuthorizationChange() {
        onProviderAuthorizationChange?()
    }

    func disconnectStudioSession() {
        sessionGeneration = UUID()
        oauthState = nil
        authorizationJob?.cancel(); authorizationJob = nil; brokerSession?.cancel()
        tokenRefreshTask?.cancel(); tokenRefreshTask = nil
        closeWebSocket(invalidateSession: true)
        authSession?.cancel(); authSession = nil
        status = hasCredentials ? .signedOut : .needsCredentials
        notifyProviderAuthorizationChange()
    }
    #endif

    @ObservationIgnored private var sessionGeneration = UUID()
    @ObservationIgnored private var reconnectAttempts = 0
    @ObservationIgnored private var tokenRefreshTask: Task<Bool, Never>?
    @ObservationIgnored private var authSession: ASWebAuthenticationSession?
    @ObservationIgnored private var webSocket: URLSessionWebSocketTask?
    @ObservationIgnored private var wsPingTask: Task<Void, Never>?
    @ObservationIgnored private var wsReconnectTask: Task<Void, Never>?
    /// `nonisolated(unsafe)` so `deinit` (nonisolated on a `@MainActor` type)
    /// can invalidate an active `URLSession` and break its delegate retain.
    /// All other reads/writes happen on `@MainActor`.
    @ObservationIgnored private nonisolated(unsafe) var wsSession: URLSession?

    deinit {
        wsSession?.invalidateAndCancel()
    }

    private func activeWebSocketSession() -> URLSession {
        if let wsSession { return wsSession }
        let delegate = RestreamWebSocketDelegate()
        delegate.onOpen = { [weak self] task in
            Task { @MainActor [weak self] in
                guard let self, self.webSocket === task else { return }
                self.reconnectAttempts = 0
                self.status = .connected
            }
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.waitsForConnectivity = true
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        wsSession = session
        return session
    }

    private func closeWebSocket(invalidateSession: Bool = false) {
        wsPingTask?.cancel(); wsPingTask = nil
        wsReconnectTask?.cancel(); wsReconnectTask = nil
        webSocket?.cancel(with: .goingAway, reason: nil)
        webSocket = nil
        if invalidateSession {
            wsSession?.invalidateAndCancel()
            wsSession = nil
        }
        #if os(macOS)
        // Channels removed while disconnected won't send connection_closed
        // on the replacement socket. Discard the old snapshot on every retry.
        onStudioReset?()
        #endif
    }

    var hasCredentials: Bool { usesAuthorizationService || personal != nil }
    var configuredBrokerURL: String { brokerURL }
    private var configuredBroker: RestreamAuthBroker? {
        guard let url = URL(string: brokerURL) else { return nil }
        return try? RestreamAuthBroker(origin: url)
    }

    override init() {
        super.init()
        if !usesAuthorizationService { personal = PersonalAccount.load() }
        loadBrokerSession()
        refreshStatus()
    }

    private func refreshStatus() {
        if !hasCredentials { status = .needsCredentials }
        else if accessToken == nil { status = .signedOut }
    }

    /// The server owns Restream application credentials. Legacy native secrets
    /// remain untouched and inactive; no authorization is migrated implicitly.
    @discardableResult func saveBrokerURL(_ value: String) -> Bool {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: value), let broker = try? RestreamAuthBroker(origin: url) else {
            status = .failed("Enter the trusted HTTPS Restream authorization service URL."); return false
        }
        sessionGeneration = UUID(); oauthState = nil; authorizationJob?.cancel(); brokerSession?.retireAuthorization()
        authSession?.cancel(); authSession = nil
        tokenRefreshTask?.cancel(); tokenRefreshTask = nil
        closeWebSocket(invalidateSession: true)
        guard RestreamKeychain.set(broker.origin.absoluteString, for: "brokerOrigin") else {
            status = .failed("The authorization service configuration could not be saved."); return false
        }
        brokerURL = broker.origin.absoluteString; loadBrokerSession(); status = .signedOut
        #if os(macOS)
        notifyProviderAuthorizationChange()
        #endif
        return true
    }
    private func loadBrokerSession() {
        guard let client = configuredBroker else { brokerSession = nil; return }
        brokerSession = RestreamBrokerSession(client: client, grant: brokerStore.load(), persist: brokerStore.save)
    }

    /// Reconnect silently when both credentials and a prior OAuth token are in
    /// Keychain. First-time authorization still requires the explicit Connect
    /// button because it presents Restream's consent UI.
    func autoConnect() {
        guard hasCredentials, accessToken != nil,
              status != .connecting, status != .connected else { return }
        connect()
    }

    /// Begin (or resume) a chat session: connect the WebSocket if we already hold a
    /// token, otherwise run the OAuth authorization-code flow first.
    func connect() {
        guard hasCredentials else { status = .needsCredentials; return }
        reconnectAttempts = 0
        if let token = accessToken {
            openWebSocket(token: token)
        } else {
            startAuthorization()
        }
    }

    func signOut() {
        sessionGeneration = UUID()
        oauthState = nil
        authorizationJob?.cancel(); authorizationJob = nil
        var saved = true
        if usesAuthorizationService {
            saved = brokerSession?.forget() ?? true
        } else if var account = personal {
            account.access = nil
            account.refresh = nil
            account.scopes = nil
            account.expiresAt = nil
            saved = persist(account)
            _ = RestreamKeychain.set(nil, for: "accessToken")
            _ = RestreamKeychain.set(nil, for: "refreshToken")
            _ = RestreamKeychain.set(nil, for: "grantedScopes")
        }
        tokenRefreshTask?.cancel(); tokenRefreshTask = nil
        authSession?.cancel(); authSession = nil
        closeWebSocket(invalidateSession: true)
        messages.removeAll()
        status = saved ? (hasCredentials ? .signedOut : .needsCredentials)
            : .failed("Connection stopped. Stored authorization removal failed; retry sign-out when local storage is available.")
        #if os(macOS)
        notifyProviderAuthorizationChange()
        #endif
    }
    /// Cancel this connection without revoking another workspace's account.
    func cancelConnection() {
        sessionGeneration = UUID(); oauthState = nil; authorizationJob?.cancel(); authorizationJob = nil
        brokerSession?.cancel(); tokenRefreshTask?.cancel(); tokenRefreshTask = nil
        authSession?.cancel(); authSession = nil
        closeWebSocket(invalidateSession: true)
        status = hasCredentials ? .signedOut : .needsCredentials
        #if os(macOS)
        notifyProviderAuthorizationChange()
        #endif
    }

    // Provider code and confidential tokens stay at the configured broker.
    private func startAuthorization() {
        guard let brokerSession else { startPersonalAuthorization(); return }
        sessionGeneration = UUID(); let generation = sessionGeneration
        oauthState = nil
        authorizationJob?.cancel(); authSession?.cancel(); status = .connecting
        authorizationJob = Task { [weak self] in
            do {
                let attempt = try await brokerSession.begin()
                guard let self, self.sessionGeneration == generation, !Task.isCancelled else { return }
                #if os(macOS)
                self.notifyProviderAuthorizationChange()
                #endif
                let session = ASWebAuthenticationSession(url: attempt.authorizationURL, callbackURLScheme: RestreamAPI.redirectScheme) { @Sendable [weak self] callback, error in
                    Task { @MainActor in
                        guard let self, self.sessionGeneration == generation else { return }
                        if let error {
                            brokerSession.cancel()
                            self.status = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin ? .signedOut : .failed("Authorization is unavailable. Review the service configuration.")
                            #if os(macOS)
                            self.notifyProviderAuthorizationChange()
                            #endif
                            return
                        }
                        guard let callback else { self.status = .failed("Authorization did not return a callback."); return }
                        self.authorizationJob = Task { [weak self] in
                            do {
                                let value = try await brokerSession.complete(attempt, callback: callback)
                                guard let self, self.sessionGeneration == generation, !Task.isCancelled else { return }
                                #if os(macOS)
                                self.notifyProviderAuthorizationChange()
                                #endif
                                self.openWebSocket(token: value.access)
                            } catch {
                                guard let self, self.sessionGeneration == generation, !Task.isCancelled else { return }
                                self.status = .failed("Authorization could not be accepted. Reconnect through the configured service.")
                                #if os(macOS)
                                self.notifyProviderAuthorizationChange()
                                #endif
                            }
                        }
                    }
                }
                session.presentationContextProvider = self; session.prefersEphemeralWebBrowserSession = false
                self.authSession = session
                if !session.start() {
                    brokerSession.cancel()
                    self.status = .failed("Authorization browser could not be opened.")
                    #if os(macOS)
                    self.notifyProviderAuthorizationChange()
                    #endif
                }
            } catch {
                guard let self, self.sessionGeneration == generation, !Task.isCancelled else { return }
                self.status = .failed("The Restream authorization service is unavailable or unconfigured.")
                #if os(macOS)
                self.notifyProviderAuthorizationChange()
                #endif
            }
        }
    }
    private func refreshAccessToken() async -> Bool {
        if let task = tokenRefreshTask { return await task.value }
        let generation = sessionGeneration
        let task = Task { [weak self] in await self?.performTokenRefresh() ?? false }
        tokenRefreshTask = task
        let result = await task.value
        if sessionGeneration == generation { tokenRefreshTask = nil }
        return result
    }
    private func performTokenRefresh() async -> Bool {
        guard let brokerSession else { return await refreshPersonalToken() }
        let generation = sessionGeneration
        do {
            _ = try await brokerSession.refresh()
            #if os(macOS)
            notifyProviderAuthorizationChange()
            #endif
            return sessionGeneration == generation && !Task.isCancelled
        } catch {
            if (error as? ProviderFailure)?.kind == .authorization, sessionGeneration == generation {
                brokerSession.forget()
                #if os(macOS)
                notifyProviderAuthorizationChange()
                #endif
            }
            return false
        }
    }

    private func startPersonalAuthorization() {
        guard let personal else { status = .needsCredentials; return }
        sessionGeneration = UUID()
        authorizationJob?.cancel(); authorizationJob = nil
        authSession?.cancel(); authSession = nil
        let state = (try? ProviderOAuth.randomURLSafe()) ?? UUID().uuidString
        let generation = sessionGeneration
        oauthState = state
        var comps = URLComponents(string: RestreamAPI.authorizeURL)!
        comps.queryItems = [
            .init(name: "response_type", value: "code"),
            .init(name: "client_id", value: personal.clientID),
            .init(name: "redirect_uri", value: RestreamAPI.redirectURI),
            .init(name: "state", value: state)
        ]
        guard let url = comps.url else { return }

        status = .connecting
        let session = ASWebAuthenticationSession(
            url: url, callbackURLScheme: RestreamAPI.redirectScheme
        ) { @Sendable [weak self] callbackURL, error in
            Task { @MainActor in
                guard let self, self.sessionGeneration == generation else { return }
                self.handleCallback(callbackURL, error: error)
            }
        }
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = false
        authSession = session
        if !session.start() {
            oauthState = nil
            status = .failed("Restream sign-in could not open.")
        }
    }

    private func handleCallback(_ url: URL?, error: Error?) {
        let expectedState = oauthState
        oauthState = nil
        if let error {
            // User-cancelled is not an error worth surfacing.
            if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                status = hasCredentials ? .signedOut : .needsCredentials
            } else {
                status = .failed("Authorization is unavailable. Review the app configuration and reconnect.")
            }
            return
        }
        guard let url, url.scheme == RestreamAPI.redirectScheme, url.host == "oauth",
              url.user == nil, url.password == nil, url.fragment == nil,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              items.filter({ $0.name == "code" }).count == 1,
              items.filter({ $0.name == "state" }).count == 1,
              let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty,
              let expectedState, !expectedState.isEmpty,
              items.first(where: { $0.name == "state" })?.value == expectedState else {
            status = .failed("Authorization failed or was tampered with.")
            return
        }
        let generation = sessionGeneration
        authorizationJob = Task { [weak self] in
            await self?.exchangeCode(code, generation: generation)
        }
    }

    private func exchangeCode(_ code: String, generation: UUID) async {
        do {
            let tokens = try await requestTokens(
                body: ProviderOAuth.form(["grant_type": "authorization_code", "redirect_uri": RestreamAPI.redirectURI, "code": code]))
            guard sessionGeneration == generation, !Task.isCancelled else { return }
            guard storePersonalTokens(tokens) else { return }
            if let token = tokens.access { openWebSocket(token: token) }
        } catch {
            guard sessionGeneration == generation, !Task.isCancelled else { return }
            status = .failed("Token exchange failed — reconnect to retry.")
        }
    }

    private func refreshPersonalToken() async -> Bool {
        guard let refresh = personal?.refresh else { return false }
        let generation = sessionGeneration
        do {
            let tokens = try await requestTokens(
                body: ProviderOAuth.form(["grant_type": "refresh_token", "refresh_token": refresh]))
            guard sessionGeneration == generation, !Task.isCancelled else { return false }
            return storePersonalTokens(tokens)
        } catch let failure as ProviderFailure where failure.kind == .authorization {
            // Definitive OAuth rejection (400/401): clear dead tokens so the user
            // gets a clean sign-in prompt instead of looping on revoked tokens.
            if sessionGeneration == generation, var account = personal {
                account.access = nil; account.refresh = nil; account.scopes = nil; account.expiresAt = nil
                _ = persist(account)
            }
            chatLog.error("Personal Restream token revoked; cleared stored grant")
            return false
        } catch {
            chatLog.error("Token refresh failed transiently with code \((error as NSError).code)")
            return false
        }
    }

    private struct Tokens { let access: String?; let refresh: String?; let scopes: Set<String>?; let expiresAt: Date? }

    private func requestTokens(body: Data) async throws -> Tokens {
        guard let personal else { throw ProviderFailure(.authorization) }
        var req = URLRequest(url: RestreamAPI.tokenURL)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let basic = Data("\(personal.clientID):\(personal.clientSecret)".utf8).base64EncodedString()
        req.setValue("Basic \(basic)", forHTTPHeaderField: "Authorization")
        req.httpBody = body; req.timeoutInterval = 30
        let (data, http) = try await RestreamBrokerHTTP.send(req)
        if http.statusCode == 400 || http.statusCode == 401 || http.statusCode == 403 {
            throw ProviderFailure(.authorization)
        }
        guard http.statusCode == 200 else {
            throw ProviderFailure(http.statusCode == 429 ? .rateLimited : .unavailable)
        }
        guard data.count <= 65_536,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderFailure(.invalidResponse)
        }
        let scopes = (obj["scope"] as? String)?.split(separator: " ").map(String.init)
        guard scopes.map({ $0.count <= 100 && $0.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 256 }) }) ?? true else { throw ProviderFailure(.invalidResponse) }
        let expiresAt: Date? = (obj["expires_in"] as? Double).flatMap {
            $0.isFinite && $0 > 0 ? Date().addingTimeInterval(min($0, 86_400)) : nil
        }
        return Tokens(access: obj["access_token"] as? String,
                      refresh: obj["refresh_token"] as? String, scopes: scopes.map(Set.init), expiresAt: expiresAt)
    }

    private func storePersonalTokens(_ tokens: Tokens) -> Bool {
        guard var account = personal, let access = tokens.access, !access.isEmpty else {
            status = .failed("Restream did not return an access token.")
            return false
        }
        account.access = access
        account.refresh = tokens.refresh ?? account.refresh
        account.scopes = tokens.scopes ?? account.scopes
        account.expiresAt = tokens.expiresAt ?? account.expiresAt
        return persist(account)
    }

    // MARK: Chat WebSocket

    private func openWebSocket(token: String) {
        closeWebSocket()
        var comps = URLComponents(string: RestreamAPI.chatWebSocketURL)!
        comps.queryItems = [.init(name: "accessToken", value: token)]
        guard let url = comps.url else { return }
        let task = activeWebSocketSession().webSocketTask(with: url)
        task.maximumMessageSize = 262_144
        webSocket = task
        status = .connecting
        task.resume()
        startKeepalivePing(for: task)
        receive(from: task)
    }

    private func startKeepalivePing(for socket: URLSessionWebSocketTask) {
        wsPingTask?.cancel()
        wsPingTask = Task { [weak self, weak socket] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(25)) } catch { return }
                guard let self, let socket, self.webSocket === socket else { return }
                let alive = await withCheckedContinuation { continuation in
                    socket.sendPing { error in continuation.resume(returning: error == nil) }
                }
                if !alive, self.webSocket === socket {
                    socket.cancel(with: .abnormalClosure, reason: nil)
                    return
                }
            }
        }
    }

    private func receive(from socket: URLSessionWebSocketTask) {
        socket.receive { [weak self] result in
            Task { @MainActor in
                guard let self, self.webSocket === socket else { return }
                guard self.hasCredentials, self.accessToken != nil else {
                    self.closeWebSocket(invalidateSession: true); self.status = .signedOut
                    return
                }
                switch result {
                case .success(.string(let text)):
                    self.ingest(Data(text.utf8))
                    self.reconnectAttempts = 0
                    self.status = .connected
                    self.receive(from: socket)
                case .success(.data(let data)):
                    self.ingest(data)
                    self.reconnectAttempts = 0
                    self.status = .connected
                    self.receive(from: socket)
                case .success:
                    self.reconnectAttempts = 0
                    self.status = .connected
                    self.receive(from: socket)
                case .failure(let error):
                    self.wsPingTask?.cancel(); self.wsPingTask = nil
                    chatLog.error("Chat socket closed with code \((error as NSError).code)")
                    guard self.reconnectAttempts < 5 else {
                        self.closeWebSocket(invalidateSession: true)
                        self.status = .failed("Chat disconnected — reconnect to retry."); return
                    }
                    self.reconnectAttempts += 1
                    let baseDelay = min(16.0, 0.5 * pow(2.0, Double(self.reconnectAttempts - 1)))
                    let jitter = Double.random(in: 0...0.3)
                    self.status = .connecting
                    let generation = self.sessionGeneration
                    let attempt = self.reconnectAttempts
                    self.wsReconnectTask?.cancel()
                    self.wsReconnectTask = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(baseDelay + jitter)) } catch { return }
                        guard let self, self.sessionGeneration == generation, self.webSocket === socket else { return }
                        // Only rotate/refresh tokens when expired/near-expiry or on
                        // repeated failures — never burn a refresh rotation on a
                        // transient Wi-Fi/NAT drop while the access token is valid.
                        let needsRefresh = self.accessToken == nil
                            || (self.accessTokenExpiresAt.map { $0.timeIntervalSinceNow <= 60 } ?? false)
                            || attempt >= 2
                        if needsRefresh {
                            _ = await self.refreshAccessToken()
                            guard self.sessionGeneration == generation, self.webSocket === socket else { return }
                        }
                        if let token = self.accessToken {
                            self.openWebSocket(token: token)
                        } else {
                            self.closeWebSocket(invalidateSession: true)
                            self.status = .signedOut
                        }
                    }
                @unknown default:
                    self.reconnectAttempts = 0
                    self.status = .connected
                    self.receive(from: socket)
                }
            }
        }
    }

    /// The desktop decoder consumes documented typed events directly without
    /// duplicating JSON parsing on the main thread. Mobile retains its compact feed.
    private func ingest(_ envelope: Data) {
        guard envelope.count <= 262_144 else { return }
        #if os(macOS)
        onStudioEnvelope?(envelope)
        #else
        guard let obj = try? JSONSerialization.jsonObject(with: envelope) as? [String: Any],
              (obj["action"] as? String) == "event" else { return }

        let payload = obj["payload"] as? [String: Any]
        let event = payload?["eventPayload"] as? [String: Any] ?? payload
        let author = (event?["author"] as? [String: Any])?["displayName"] as? String
            ?? (event?["author"] as? [String: Any])?["name"] as? String
            ?? event?["displayName"] as? String
            ?? event?["username"] as? String
            ?? event?["author"] as? String
            ?? "—"
        let text = event?["text"] as? String
            ?? event?["message"] as? String
            ?? (event?["message"] as? [String: Any])?["text"] as? String
            ?? ""
        guard !text.isEmpty else { return }

        let platform = Self.platformName(typeID: payload?["eventTypeId"], sourceID: payload?["eventSourceId"])
        messages.append(ChatMessage(author: author, text: text, platform: platform))
        if messages.count > 500 { messages.removeFirst(messages.count - 500) }
        #endif
    }

    #if !os(macOS)
    private static func platformName(typeID: Any?, sourceID: Any?) -> String? {
        if let name = typeID as? String, !name.isEmpty { return name }
        let code = (typeID as? Int) ?? (sourceID as? Int)
        switch code {
        case 2, 13, 21, 22, 23: return "Facebook"
        case 3, 25: return "Discord"
        case 4: return "Twitch"
        case 5: return "YouTube"
        case 12: return "Trovo"
        case 24: return "Kick"
        case 27: return "X"
        case 28: return "LinkedIn"
        default: return code.map { "Channel \($0)" }
        }
    }
    #endif
}

private final class RestreamWebSocketDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    var onOpen: (@Sendable (URLSessionWebSocketTask) -> Void)?
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        onOpen?(webSocketTask)
    }
}

#if os(macOS)
extension RestreamChat: ProviderRestreamBoundary {}
#endif

// MARK: - OAuth presentation anchor

extension RestreamChat: ASWebAuthenticationPresentationContextProviding {
    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            #if os(macOS)
            return NSApplication.shared.keyWindow
                ?? NSApplication.shared.windows.first
                ?? NSWindow()
            #else
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let windows = scenes.flatMap(\.windows)
            if let key = windows.first(where: \.isKeyWindow) { return key }
            if let first = windows.first { return first }
            // OAuth is only started with visible UI, so a scene is guaranteed here.
            return UIWindow(windowScene: scenes.first!)
            #endif
        }
    }
}

struct RestreamPersonalSignIn: View {
    let chat: RestreamChat
    @State private var clientID = ""
    @State private var secret = ""
    @State private var editing = false

    var body: some View {
        if chat.hasCredentials && !editing {
            Button("Sign in with Restream…") { chat.connect() }
            Button("Change Restream Credentials…") { editing = true }
        } else {
            TextField("Client ID", text: $clientID)
                .autocorrectionDisabled()
            SecureField("Client Secret", text: $secret)
            Text("Register streamchat://oauth as the redirect URI for your Restream application and enable chat.read, channels.read, and stream.read.")
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            Button("Sign in with Restream…") {
                guard chat.savePersonalCredentials(id: clientID, secret: secret) else { return }
                secret = ""
                editing = false
                chat.connect()
            }
            .disabled(clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                      secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if editing { Button("Cancel") { secret = ""; editing = false } }
        }
    }
}
