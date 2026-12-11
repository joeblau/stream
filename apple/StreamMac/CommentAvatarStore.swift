import CoreGraphics
import Foundation
import ImageIO

/// Self-contained pooled chunk-accumulating HTTP reader for public image assets.
private final class BoundedImageHTTPClient: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let maxBytes: Int
    private let allowRedirect: (@Sendable (URL) -> Bool)?
    private var session: URLSession?
    private final class TaskState {
        var response: HTTPURLResponse?
        var data = Data()
        var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
        var oversized = false
    }
    private final class CancelBox: @unchecked Sendable {
        let lock = NSLock()
        var task: URLSessionDataTask?
        var cancelled = false
        func cancel() { let t: URLSessionDataTask? = lock.withLock { cancelled = true; return task }; t?.cancel() }
        func attach(_ t: URLSessionDataTask) -> Bool { lock.withLock { task = t; return cancelled } }
    }
    private var states: [Int: TaskState] = [:]

    init(maxBytes: Int, allowRedirect: (@Sendable (URL) -> Bool)? = nil) {
        self.maxBytes = maxBytes
        self.allowRedirect = allowRedirect
        super.init()
    }

    private func sharedSession() -> URLSession {
        lock.withLock {
            if let session { return session }
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil; config.urlCredentialStorage = nil
            config.httpCookieStorage = nil; config.httpShouldSetCookies = false
            config.httpCookieAcceptPolicy = .never
            config.timeoutIntervalForRequest = 5; config.timeoutIntervalForResource = 5
            config.httpMaximumConnectionsPerHost = 6
            let created = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            session = created
            return created
        }
    }

    func fetch(_ request: URLRequest, sizeError: String) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let session = sharedSession()
        let box = CancelBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                let state = TaskState()
                state.continuation = continuation
                lock.withLock { states[task.taskIdentifier] = state }
                if box.attach(task) { task.cancel() }
                task.resume()
            }
        } onCancel: {
            box.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        if let allowRedirect, let url = request.url, allowRedirect(url) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, response.expectedContentLength <= Int64(maxBytes) else {
            lock.withLock { states[dataTask.taskIdentifier]?.oversized = true }
            completionHandler(.cancel)
            return
        }
        lock.withLock {
            if let state = states[dataTask.taskIdentifier] {
                state.response = http
                if response.expectedContentLength > 0 {
                    state.data.reserveCapacity(min(maxBytes, Int(response.expectedContentLength)))
                }
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let exceeded: Bool = lock.withLock {
            guard let state = states[dataTask.taskIdentifier] else { return false }
            if state.data.count + data.count > maxBytes { state.oversized = true; return true }
            state.data.append(data)
            return false
        }
        if exceeded { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let state: TaskState? = lock.withLock { states.removeValue(forKey: task.taskIdentifier) }
        guard let state, let continuation = state.continuation else { return }
        state.continuation = nil
        if state.oversized {
            continuation.resume(throwing: RecordingChatError.invalid("Public image exceeds its size limit."))
        } else if let error {
            continuation.resume(throwing: error)
        } else if let response = state.response {
            continuation.resume(returning: (state.data, response))
        } else {
            continuation.resume(throwing: RecordingChatError.invalid("Public image was unavailable."))
        }
    }
}

/// Ephemeral pixels only. Saved scenes carry an opaque key, never the
/// provider URL/query, credentials, cookies, or downloaded image bytes.
final class CommentAvatarStore: @unchecked Sendable {
    static let shared = CommentAvatarStore()
    private let lock = NSLock()
    private var images: [String: CGImage] = [:]
    private var urlToKey: [String: String] = [:]
    private var keyToURL: [String: String] = [:]
    private var order: [String] = []
    // Static emote tiles never evict already-taken artwork. At the session
    // bound, new identities fail visibly; repeated identities reuse pixels.
    private var staticEmotes: [String: (key: String, image: CGImage)] = [:]
    private var staticEmotesByKey: [String: CGImage] = [:]
    func canPublishStaticEmote(_ identity: String) -> Bool {
        lock.lock(); defer { lock.unlock() }; return staticEmotes[identity] != nil || staticEmotes.count < 32
    }
    func staticEmoteKey(_ identity: String) -> String? {
        lock.lock(); defer { lock.unlock() }; return staticEmotes[identity]?.key
    }
    func publishStaticEmote(_ image: CGImage, identity: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        if let value = staticEmotes[identity] { return value.key }
        guard staticEmotes.count < 32, image.width <= 112, image.height <= 112 else { return nil }
        let key = "public-static-emote-" + UUID().uuidString
        staticEmotes[identity] = (key, image)
        staticEmotesByKey[key] = image
        return key
    }
    func cachedAvatarKey(for url: URL) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let key = urlToKey[url.absoluteString], images[key] != nil else { return nil }
        order.removeAll { $0 == key }; order.append(key)
        return key
    }
    func publish(_ image: CGImage, for url: URL? = nil) -> String {
        lock.lock(); defer { lock.unlock() }
        if let url, let existing = urlToKey[url.absoluteString], images[existing] != nil {
            images[existing] = image
            order.removeAll { $0 == existing }; order.append(existing)
            return existing
        }
        let key = "public-avatar-" + UUID().uuidString
        images[key] = image; order.append(key)
        if let url {
            urlToKey[url.absoluteString] = key
            keyToURL[key] = url.absoluteString
        }
        while order.count > 64 {
            let evicted = order.removeFirst()
            images.removeValue(forKey: evicted)
            if let oldURL = keyToURL.removeValue(forKey: evicted) {
                urlToKey.removeValue(forKey: oldURL)
            }
        }
        return key
    }
    func image(_ key: String?) -> CGImage? {
        guard let key else { return nil }
        lock.lock(); defer { lock.unlock() }
        if let image = staticEmotesByKey[key] { return image }
        if let image = images[key] {
            order.removeAll { $0 == key }; order.append(key)
            return image
        }
        return nil
    }
}

enum CommentAvatarLoader {
    private static let client = BoundedImageHTTPClient(maxBytes: 1_048_576, allowRedirect: accepts)
    /// Public provider image hosts only; metadata cannot turn this optional
    /// fetch into an arbitrary authenticated URL or a request to localhost.
    static func accepts(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, url.absoluteString.utf8.count <= 2048,
              let host = url.host?.lowercased() else { return false }
        return ["yt3.ggpht.com", "yt3.googleusercontent.com", "static-cdn.jtvnw.net", "pbs.twimg.com", "cdn.discordapp.com"].contains(host)
    }
    static func load(_ url: URL) async throws -> CGImage {
        try Task.checkCancellation()
        guard accepts(url) else { throw RecordingChatError.invalid("This public avatar image host is unsupported.") }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        let (data, response) = try await client.fetch(request, sizeError: "Public avatar image exceeds its size limit.")
        guard response.statusCode == 200,
              response.mimeType?.hasPrefix("image/") == true,
              response.url.map(accepts) == true else { throw RecordingChatError.invalid("Public avatar image was unavailable.") }
        try Task.checkCancellation()
        return try decode(data)
    }
    static func decode(_ data: Data) throws -> CGImage {
        guard data.count <= 1_048_576, let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 4096, height <= 4096, width * height <= 4_194_304,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 256,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
            throw RecordingChatError.invalid("Public avatar image could not be decoded within its limits.")
        }
        return image
    }
}

enum StudioStaticEmoteLoader {
    private static let client = BoundedImageHTTPClient(maxBytes: 262_144)
    static func accepts(_ url: URL) -> Bool {
        let parts = url.path.split(separator: "/")
        guard parts.count == 6, parts[0] == "emoticons", parts[1] == "v2", parts[3] == "static",
              parts[4] == "light", parts[5] == "3.0", StudioChatStaticEmote.validID(String(parts[2])) else { return false }
        return url.absoluteString == "https://static-cdn.jtvnw.net/emoticons/v2/\(parts[2])/static/light/3.0"
    }
    static func load(_ url: URL) async throws -> CGImage {
        try Task.checkCancellation()
        guard accepts(url) else { throw RecordingChatError.invalid("The static emote resource is unsupported.") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.setValue("image/png", forHTTPHeaderField: "Accept")
        let (data, response) = try await client.fetch(request, sizeError: "The static emote PNG exceeds its size limit.")
        guard response.statusCode == 200,
              response.mimeType?.lowercased() == "image/png",
              response.url == url else { throw RecordingChatError.invalid("The static emote PNG was unavailable.") }
        try Task.checkCancellation()
        return try decode(data)
    }
    static func decode(_ data: Data) throws -> CGImage {
        guard data.count <= 262_144, let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.png", CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 512, height <= 512,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 112,
                kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
              else { throw RecordingChatError.invalid("The static emote PNG could not be decoded within its limits.") }
        return image
    }
}
