import AppKit
@preconcurrency import ApplicationServices
import os

/// Info-level, so read it soon after the event and pass `--info`:
/// `log show --last 5m --info --predicate 'subsystem == "com.joeblau.StreamMac.WindowSizing"'`
private let log = Logger(subsystem: "com.joeblau.StreamMac.WindowSizing", category: "sizing")

/// macOS decides "is this process trusted for Accessibility?" on the first
/// check and the answer is cached in-process — repeat checks never reach
/// `tccd`. A helper that asked while Stream's switch was off would therefore
/// keep answering "no". Exiting once idle lets launchd start a fresh helper
/// for the next request, which asks macOS again, so turning the switch on
/// takes effect without relaunching Stream. The system's permission alert is
/// owned by `universalAccessAuthWarn`, not this process, so it outlives the
/// exit.
private enum TrustRefresh {
    private static let lastRequest = OSAllocatedUnfairLock(initialState: DispatchTime.now().uptimeNanoseconds)
    private static let idleNanoseconds: UInt64 = 1_500_000_000

    static func noteRequest() {
        lastRequest.withLock { $0 = DispatchTime.now().uptimeNanoseconds }
    }

    static func exitWhenIdle() {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .nanoseconds(Int(idleNanoseconds))) {
            let last = lastRequest.withLock { $0 }
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= last, now - last >= idleNanoseconds {
                log.info("untrusted and idle: exiting so the next request re-checks Accessibility")
                exit(0)
            }
            // A newer request arrived; it schedules its own exit if still untrusted.
        }
    }
}

final class WindowSizer: NSObject, WindowSizingProtocol {
    private var target: AXUIElement?
    private var targetPID: Int32?
    private var constrainedSize: CGSize?
    private var constrainedRequest: CGSize?

    static var permissionNotice: String {
        let pane: String
        if #available(macOS 27, *) { pane = "Device Control and Data Access" } else { pane = "Accessibility" }
        return "Window resizing is off. Turn on Stream in System Settings › Privacy & Security › \(pane), then return to Stream."
    }

    func accessibility(_ prompt: Bool, reply: @escaping (Bool) -> Void) {
        TrustRefresh.noteRequest()
        let trusted = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary)
        log.info("accessibility check prompt=\(prompt, privacy: .public) trusted=\(trusted, privacy: .public)")
        reply(trusted)
        if !trusted { TrustRefresh.exitWhenIdle() }
    }

    private func attribute(_ element: AXUIElement, _ name: CFString) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name, &result) == .success ? result : nil
    }

    private func size(of element: AXUIElement) -> CGSize? {
        var size = CGSize.zero
        guard let value = attribute(element, kAXSizeAttribute as CFString),
              CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetValue(value as! AXValue, .cgSize, &size)
        else { return nil }
        return size
    }

    private func position(of element: AXUIElement) -> CGPoint? {
        var point = CGPoint.zero
        guard let value = attribute(element, kAXPositionAttribute as CFString),
              CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetValue(value as! AXValue, .cgPoint, &point)
        else { return nil }
        return point
    }

    @discardableResult
    private func setPosition(_ element: AXUIElement, _ point: CGPoint) -> AXError {
        var point = point
        guard let value = AXValueCreate(.cgPoint, &point) else { return .failure }
        return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value)
    }

    private func setSize(_ element: AXUIElement, _ size: CGSize) -> AXError {
        var size = size
        guard let value = AXValueCreate(.cgSize, &size) else { return .failure }
        return AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
    }

    /// The usable area (minus menu bar and Dock) of the display holding most
    /// of `frame`, in Accessibility coordinates: global, top-left origin at
    /// the primary display. NSScreen is bottom-left origin, so flip it.
    private func visibleBounds(for frame: CGRect) -> CGRect? {
        guard let primary = NSScreen.screens.first else { return nil }
        let flipped = NSScreen.screens.map { screen -> CGRect in
            let visible = screen.visibleFrame
            return CGRect(x: visible.minX, y: primary.frame.maxY - visible.maxY,
                          width: visible.width, height: visible.height)
        }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        return flipped.first { $0.contains(center) }
            ?? flipped.max { $0.intersection(frame).area < $1.intersection(frame).area }
    }

    /// The Accessibility window for a captured window. ScreenCaptureKit and
    /// Accessibility share no window identifier, so match on the live frame;
    /// fall back to the title, then to the app's only window.
    private func findWindow(pid: Int32, frame: CGRect, title: String) -> AXUIElement? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXWindowsAttribute as CFString, &value)
        guard error == .success, let windows = value as? [AXUIElement] else {
            log.error("could not list windows for pid \(pid, privacy: .public): AXError \(error.rawValue, privacy: .public)")
            return nil
        }
        let framed = windows.filter { window in
            guard let point = position(of: window), let size = size(of: window) else { return false }
            return abs(point.x - frame.minX) <= 1 && abs(point.y - frame.minY) <= 1 &&
                abs(size.width - frame.width) <= 1 && abs(size.height - frame.height) <= 1
        }
        func titled(_ candidates: [AXUIElement]) -> [AXUIElement] {
            candidates.filter { attribute($0, kAXTitleAttribute as CFString) as? String == title }
        }
        let match: AXUIElement?
        if framed.count == 1 {
            match = framed[0]
        } else if framed.count > 1 {
            let named = titled(framed)
            match = named.count == 1 ? named[0] : nil
        } else {
            let named = title.isEmpty ? [] : titled(windows)
            match = named.count == 1 ? named[0] : (windows.count == 1 ? windows[0] : nil)
        }
        log.info("window lookup pid=\(pid, privacy: .public) axWindows=\(windows.count, privacy: .public) frameMatches=\(framed.count, privacy: .public) found=\(match != nil, privacy: .public)")
        return match
    }

    func resize(_ pid: Int32, windowID: UInt32, initialFrame: CGRect, title: String, dimensions: CGSize,
                fixedWidth: Bool, reply: @escaping (CGSize, String?) -> Void) {
        TrustRefresh.noteRequest()
        guard AXIsProcessTrusted() else {
            log.info("resize refused: not trusted for Accessibility")
            reply(.zero, Self.permissionNotice)
            TrustRefresh.exitWhenIdle()
            return
        }
        guard dimensions.width.isFinite, dimensions.height.isFinite, dimensions.width > 0, dimensions.height > 0,
              targetPID == nil || targetPID == pid else { reply(.zero, "Invalid window resize request."); return }
        if target == nil {
            // The operator can move the window while the permission sheet is open.
            let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID) as? [[String: Any]]
            guard let row = info?.first, row[kCGWindowOwnerPID as String] as? Int32 == pid else {
                log.error("window \(windowID, privacy: .public) not in the window list (rows=\(info?.count ?? -1, privacy: .public))")
                reply(.zero, "The captured window is no longer available."); return
            }
            let liveBounds = (row[kCGWindowBounds as String] as? NSDictionary).flatMap {
                CGRect(dictionaryRepresentation: $0 as CFDictionary)
            }
            target = findWindow(pid: pid, frame: liveBounds ?? initialFrame, title: title)
            targetPID = pid
        }
        guard let target, let current = size(of: target) else {
            // Forget a window that closed so the next request looks it up again.
            self.target = nil; targetPID = nil
            reply(.zero, "The selected window is unavailable for resizing."); return
        }
        let ratio = dimensions.width / dimensions.height
        let origin = position(of: target)
        let bounds = origin.flatMap { visibleBounds(for: CGRect(origin: $0, size: current)) }
        var requested: CGSize
        if fixedWidth {
            requested = CGSize(width: dimensions.width.rounded(), height: (dimensions.width / ratio).rounded())
        } else {
            // Match the frame's shape by changing the WIDTH and keeping the
            // height the operator chose: too wide → narrower, too tall →
            // wider. Scale down only if that no longer fits the display.
            var width = current.height * ratio
            var height = current.height
            if let bounds {
                let fit = min(1, bounds.width / width, bounds.height / height)
                width *= fit
                height *= fit
            }
            requested = CGSize(width: width.rounded(), height: height.rounded())
        }
        if abs(current.width - requested.width) <= 1 && abs(current.height - requested.height) <= 1 {
            constrainedSize = nil
            log.info("window already fits: \(current.width, privacy: .public)x\(current.height, privacy: .public)")
            reply(current, nil); return
        }
        let limited = "The application limited its window size. Studio will crop the capture to the frame."
        if constrainedSize == current && constrainedRequest == dimensions { reply(current, limited); return }
        // Slide the window back onto its display first, so the new size never
        // pushes an edge off screen (apps commonly clamp a size that would).
        if let origin, let bounds {
            let x = min(max(origin.x, bounds.minX), max(bounds.minX, bounds.maxX - requested.width))
            let y = min(max(origin.y, bounds.minY), max(bounds.minY, bounds.maxY - requested.height))
            if abs(x - origin.x) > 0.5 || abs(y - origin.y) > 0.5 { setPosition(target, CGPoint(x: x, y: y)) }
        }
        let error = setSize(target, requested)
        let actual = size(of: target)
        log.info("resize \(current.width, privacy: .public)x\(current.height, privacy: .public) -> requested \(requested.width, privacy: .public)x\(requested.height, privacy: .public), actual \(actual?.width ?? -1, privacy: .public)x\(actual?.height ?? -1, privacy: .public), AXError \(error.rawValue, privacy: .public)")
        guard error == .success, let actual,
              abs(actual.width - requested.width) <= 1 && abs(actual.height - requested.height) <= 1 else {
            constrainedSize = actual ?? current
            constrainedRequest = dimensions
            reply(constrainedSize ?? current, limited); return
        }
        constrainedSize = nil
        reply(actual, nil)
    }
}

final class Delegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.setCodeSigningRequirement("anchor apple generic and identifier \"com.joeblau.StreamMac\" and certificate leaf[subject.OU] = \"K78G42H4U2\"")
        connection.exportedInterface = NSXPCInterface(with: WindowSizingProtocol.self)
        connection.exportedObject = WindowSizer()
        connection.resume()
        return true
    }
}

private extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
}

// A hung target app must not stall the helper for the 6 s default.
AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 2)
let delegate = Delegate()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
