import Foundation
import StreamCore

/// OAuth and authorized APIs use fixed documented HTTPS hosts. Reject redirects
/// rather than forwarding codes, refresh tokens or a bearer to a new location.
final class ProviderHTTP: @unchecked Sendable {
    static let shared = ProviderHTTP()
    private let client = BoundedHTTPClient(maxBytes: 2_097_152, timeout: 30)
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await client.send(request)
    }
}
