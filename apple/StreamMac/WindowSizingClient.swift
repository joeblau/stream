import CoreGraphics
import Foundation

// NSXPCConnection supports concurrent sends. Its interface is configured once, before resume.
final class WindowSizingClient: @unchecked Sendable {
    private let connection = NSXPCConnection(serviceName: "com.joeblau.StreamMac.WindowSizing")
    init() {
        connection.remoteObjectInterface = NSXPCInterface(with: WindowSizingProtocol.self)
        connection.resume()
    }
    deinit { connection.invalidate() }

    func accessibility(prompt: Bool) async -> Bool {
        await withCheckedContinuation { continuation in
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in continuation.resume(returning: false) } as! WindowSizingProtocol
            proxy.accessibility(prompt) { continuation.resume(returning: $0) }
        }
    }

    func resize(pid: Int32, windowID: UInt32, frame: CGRect, title: String, dimensions: CGSize, fixed: Bool) async -> (CGSize, String?) {
        await withCheckedContinuation { continuation in
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in
                continuation.resume(returning: (.zero, "Window resizing service is unavailable."))
            } as! WindowSizingProtocol
            proxy.resize(pid, windowID: windowID, initialFrame: frame, title: title, dimensions: dimensions, fixedWidth: fixed) {
                continuation.resume(returning: ($0, $1))
            }
        }
    }
}
