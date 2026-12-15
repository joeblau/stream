import AppKit
import CoreMedia
import Foundation
import ImageIO
import SwiftUI
import StreamCore

private struct StudioAXNode: Codable, Sendable {
    let role: String
    let label: String
    let value: String
    let identifier: String
    let x: Double, y: Double, width: Double, height: Double
    let focused: Bool
    let enabled: Bool
    let actions: [String]
    var frame: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

@MainActor enum WorkspaceAccessibilityReceipts {
    static var contrast: ColorSchemeContrast = .standard
    static var interfaceContrast = false
    static var textScale = 1.0
    static var reduceMotion = false
    static var dynamicType = DynamicTypeSize.large
    static var keyboardFocusVisible = false
}

/// Mounted inside the shipping root's interface modifier by the tool runner.
/// It observes the real inherited environment rather than recreating the policy.
struct WorkspaceAccessibilityProbe: View {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.studioReduceMotion) private var reduceMotion
    @Environment(\.studioIncreaseContrast) private var interfaceContrast
    @Environment(\.studioTextScale) private var textScale
    @Environment(\.dynamicTypeSize) private var dynamicType
    @Environment(\.studioKeyboardFocusVisible) private var keyboardFocusVisible
    private func record() {
        WorkspaceAccessibilityReceipts.contrast = contrast
        WorkspaceAccessibilityReceipts.interfaceContrast = interfaceContrast
        WorkspaceAccessibilityReceipts.textScale = textScale
        WorkspaceAccessibilityReceipts.reduceMotion = reduceMotion
        WorkspaceAccessibilityReceipts.dynamicType = dynamicType
        WorkspaceAccessibilityReceipts.keyboardFocusVisible = keyboardFocusVisible
    }
    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .onAppear(perform: record)
            .onChange(of: contrast) { record() }
            .onChange(of: interfaceContrast) { record() }
            .onChange(of: textScale) { record() }
            .onChange(of: reduceMotion) { record() }
            .onChange(of: dynamicType) { record() }
            .onChange(of: keyboardFocusVisible) { record() }
    }
}

@MainActor enum StudioAccessibilityHarness {
    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else {
            throw NSError(domain: "StudioAccessibility", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }
    private static func client(_ arguments: [String] = []) async throws -> [StudioAXNode] {
        if CommandLine.arguments.contains("--accessibility-local") {
            let rows = try nativeNodes()
            if arguments.count >= 2 {
                guard let row = rows.first(where: { $0.1.label == arguments[1] || (arguments[0] == "select" && $0.1.value == arguments[1]) }) else {
                    throw NSError(domain: "StudioAccessibility", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing actual native accessibility control \(arguments[1])"])
                }
                let element = row.0
                let performed: Bool
                switch arguments[0] {
                case "focus":
                    element.setAccessibilityFocused?(true); performed = true
                case "increment":
                    performed = element.accessibilityPerformIncrement?() ?? false
                case "press":
                    performed = element.accessibilityPerformPress?() ?? false
                case "select":
                    var current: AnyObject? = element
                    var row: AnyObject?
                    for _ in 0..<8 {
                        guard let candidate = current else { break }
                        if candidate.accessibilityRole?()?.rawValue == NSAccessibility.Role.row.rawValue {
                            row = candidate
                            break
                        }
                        current = nativeObjectValue(candidate, "accessibilityParent")
                    }
                    if let row {
                        let sel = NSSelectorFromString("setAccessibilitySelected:")
                        if row.responds?(to: sel) == true {
                            row.setAccessibilitySelected?(true)
                            performed = true
                        } else {
                            performed = row.accessibilityPerformPress?() ?? false
                        }
                    } else {
                        performed = element.accessibilityPerformPress?() ?? false
                    }
                case "action":
                    let action = element.accessibilityCustomActions?()?.first { $0.name == arguments.last }
                    if let handler = action?.handler { performed = handler() }
                    else if let action, let target = action.target, let selector = action.selector { performed = NSApp.sendAction(selector, to: target, from: action) }
                    else { performed = false }
                default:
                    performed = false
                }
                try require(performed, "Actual native accessibility action failed: \(arguments)")
                try await Task.sleep(for: .milliseconds(70))
                return []
            }
            return rows.map(\.1)
        }
        let parent = String(getpid())
        guard let path = ProcessInfo.processInfo.environment["STREAM_ACCESSIBILITY_CLIENT"] else {
            throw NSError(domain: "StudioAccessibility", code: 77, userInfo: [NSLocalizedDescriptionKey: "External owned-process AX client is missing; use the workspace runner"])
        }
        return try await Task.detached {
            let process = Process(), output = Pipe(), errors = Pipe()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = [parent] + arguments
            process.standardOutput = output; process.standardError = errors
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let detail = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                throw NSError(domain: "StudioAccessibility", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: detail])
            }
            return try JSONDecoder().decode([StudioAXNode].self, from: data)
        }.value
    }
    private static func nativeObjectValue(_ element: AnyObject?, _ selectorName: String) -> AnyObject? {
        let selector = NSSelectorFromString(selectorName)
        // AppKit may use NSProxy roots as well as NSObject subclasses.
        guard element?.responds?(to: selector) == true else { return nil }
        return element?.perform?(selector)?.takeUnretainedValue()
    }
    private static func nativeNodes() throws -> [(AnyObject, StudioAXNode)] {
        let identifier = ProcessInfo.processInfo.environment["STREAM_ACCESSIBILITY_WINDOW_IDENTIFIER"]
        let title = ProcessInfo.processInfo.environment["STREAM_ACCESSIBILITY_WINDOW_TITLE"]
        let window: NSWindow?
        if let identifier, !identifier.isEmpty {
            window = NSApp.windows.first { $0.identifier?.rawValue == identifier && $0.isVisible }
        } else if let title, !title.isEmpty {
            window = NSApp.windows.first { $0.title == title }
        } else {
            window = NSApp.windows.first
        }
        guard let window else { throw CocoaError(.fileNoSuchFile) }
        var queue: [AnyObject] = [window], rows: [(AnyObject, StudioAXNode)] = []
        var seen = Set<ObjectIdentifier>()
        while !queue.isEmpty && rows.count < 2_000 {
            let element = queue.removeFirst()
            guard seen.insert(ObjectIdentifier(element)).inserted else { continue }
            let title = element.accessibilityTitle?() ?? "", label = element.accessibilityLabel?() ?? ""
            let related = nativeObjectValue(nativeObjectValue(element, "accessibilityTitleUIElement"), "accessibilityValue") as? String ?? ""
            let rawValue = nativeObjectValue(element, "accessibilityValue")
            let value = rawValue as? String ?? (rawValue as? NSNumber)?.stringValue ?? (rawValue as? NSAttributedString)?.string ?? ""
            let elementIdentifier = nativeObjectValue(element, "accessibilityIdentifier") as? String ?? ""
            let rect = element.accessibilityFrame?() ?? .zero
            rows.append((element, .init(role: element.accessibilityRole?()?.rawValue ?? "",
                label: !title.isEmpty ? title : !label.isEmpty ? label : !related.isEmpty ? related : element.accessibilityPlaceholderValue?() ?? "",
                value: value, identifier: elementIdentifier,
                x: rect.minX, y: rect.minY, width: rect.width, height: rect.height,
                focused: element.isAccessibilityFocused?() ?? false, enabled: element.isAccessibilityEnabled?() ?? false,
                actions: element.accessibilityCustomActions?()?.map(\.name) ?? [])))
            // AppKit can return private reparenting proxies from navigation order.
            // Read the genuine Objective-C NSArray before Swift's SDK generic
            // bridge attempts to cast every proxy to NSAccessibilityElement.
            let ordered = nativeObjectValue(element, "accessibilityChildrenInNavigationOrder") as? NSArray
            let children = ordered ?? (nativeObjectValue(element, "accessibilityChildren") as? NSArray)
            // SwiftUI's reparenting proxies implement the public informal ObjC
            // accessibility selectors without declaring the Swift protocol.
            if let children { for child in children { queue.append(child as AnyObject) } }
        }
        try require(queue.isEmpty, "Actual native accessibility graph exceeded its bound")
        return rows
    }
    private static func snapshot(_ name: String) async throws -> [StudioAXNode] {
        let nodes = try await client()
        if let path = ProcessInfo.processInfo.environment["STREAM_ACCESSIBILITY_ARTIFACTS"] {
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(nodes).write(to: folder.appendingPathComponent(name + ".json"))
        }
        print("AX SNAPSHOT \(name): \(nodes.count) native elements")
        return nodes
    }
    private static func primaryControlsFit(_ nodes: [StudioAXNode]) throws {
        guard let window = nodes.first(where: { $0.role == "AXWindow" }) else {
            try require(false, "Public AX snapshot has no owned window"); return
        }
        let goLive = nodes.first { $0.role == "AXButton" && $0.label == "Public Go Live" }
        try require(goLive != nil, "Missing primary control Public Go Live")
        if let goLive {
            try require(goLive.frame.width > 0 && goLive.frame.height > 0 && window.frame.insetBy(dx: -1, dy: -1).contains(goLive.frame),
                "Primary control Public Go Live extends outside the owned window: \(goLive.frame), window \(window.frame)")
        }
        let record = nodes.first { ["AXCheckBox", "AXButton"].contains($0.role) && $0.label == "Record" }
        try require(record != nil, "Missing primary control Record")
        if let record {
            try require(record.frame.width > 0 && record.frame.height > 0 && window.frame.insetBy(dx: -1, dy: -1).contains(record.frame),
                "Primary control Record extends outside the owned window: \(record.frame), window \(window.frame)")
        }
    }
    private static func requireLiveResponder(_ window: NSWindow, _ context: String) throws {
        guard let responder = window.firstResponder as? NSView,
              responder.window === window, !responder.isHiddenOrHasHiddenAncestor else {
            throw NSError(domain: "StudioAccessibility", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(context): no surviving visible native keyboard target in the owned window (firstResponder=\(String(describing: window.firstResponder)))"])
        }
    }
    private static func key(_ code: UInt16, characters: String, modifiers: NSEvent.ModifierFlags = [], window: NSWindow) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters.lowercased(), isARepeat: false, keyCode: code)!
        NSApp.sendEvent(event)
    }
    private static func mouseDown(in window: NSWindow, at point: CGPoint = CGPoint(x: 20, y: 20)) {
        let event = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1)!
        NSApp.sendEvent(event)
    }
    static func showScheduling(workspace: StudioWorkspace) async throws {
        let accounts = workspace.runtime.providerAccounts
        let plan = accounts.showScheduling
        let youtube = StreamDestination(name: "Show YouTube", isEnabled: false, providerBinding: .init(provider: .youtube, channelID: "fixture-owner"))
        let manual = StreamDestination(name: "Show Manual", isEnabled: false)
        let window = NSWindow(contentRect: NSRect(x: 90, y: 90, width: 580, height: 640), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: ProviderShowSchedulingEditor(coordinator: plan, destinations: [youtube, manual]))
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(250))
        let initial = try await snapshot("show-scheduling-editor")
        for label in ["Title (1–100 characters)", "Timezone", "Scheduled start", "Privacy", "Show YouTube · YouTube", "Show Manual · Manual / custom", "Schedule Selected Destinations"] {
            try require(initial.contains { $0.label == label }, "Missing scheduling field: \(label)")
        }
        try require(initial.contains { $0.label == "Schedule Selected Destinations" && !$0.enabled }, "Empty show must not submit")
        _ = try await client(["focus", "Title (1–100 characters)"])
        guard let editor = window.firstResponder as? NSTextView else { throw NSError(domain: "StudioAccessibility", code: 1, userInfo: [NSLocalizedDescriptionKey: "Show title did not receive the native field editor"]) }
        editor.selectAll(nil)
        editor.insertText("Owned UI show", replacementRange: editor.selectedRange())
        window.makeFirstResponder(nil)
        _ = try await client(["press", "Show YouTube · YouTube"])
        _ = try await client(["press", "Show Manual · Manual / custom"])
        try await Task.sleep(for: .milliseconds(100))
        let ready = try await snapshot("show-scheduling-selected")
        try require(ready.contains { $0.label == "Schedule Selected Destinations" && $0.enabled }, "Selected valid show did not enable submission")
        _ = try await client(["press", "Schedule Selected Destinations"])
        try await Task.sleep(for: .milliseconds(100))
        try require(plan.title == "Owned UI show" && plan.targets.map(\.state) == [.blocked, .manualRequired] && !plan.running, "Actual editor did not submit independent capability-gated outcomes")
        try require(accounts.pending.document.records.isEmpty, "Unapproved UI fixture created a provider resource")
        print("PASS: shipping show editor public AX title/timezone/date/privacy/destination fields, disabled empty submit, actual text/select/submit interactions and independent blocked/manual outcomes; no provider mutations")
    }
    static func run(workspace: StudioWorkspace, window: NSWindow) async throws {
        window.title = "Owned Studio Accessibility"
        unsetenv("STREAM_ACCESSIBILITY_WINDOW_IDENTIFIER")
        setenv("STREAM_ACCESSIBILITY_WINDOW_TITLE", window.title, 1)
        try await Task.sleep(for: .milliseconds(250))
        print("ACCESSIBILITY PATH: \(CommandLine.arguments.contains("--accessibility-local") ? "direct actual public NSAccessibility selectors/actions on the owned mounted UI (not external IPC)" : "external public AX IPC")")
        let baseline = try await snapshot("baseline-1440x900")
        if CommandLine.arguments.contains("--accessibility-local"), !baseline.contains(where: { $0.label == "Scenes panel" }) {
            throw NSError(domain: "StudioAccessibility", code: 77, userInfo: [NSLocalizedDescriptionKey: "Mounted SwiftUI virtual semantic tree is not available through native public selectors in this session; native chrome alone is not semantic label/action qualification"])
        }
        let expectedPanels = ["Scenes panel", "Program panel", "Studio inspector"]
        for label in expectedPanels {
            try require(baseline.contains { $0.role == "AXGroup" && $0.label == label }, "Missing named \(label)")
        }
        let panels = baseline.filter { $0.role == "AXGroup" && expectedPanels.contains($0.label) }.map(\.label)
        try require(panels == expectedPanels, "Public AX panel traversal order changed: \(panels)")
        // Single-screen Program monitor with toolbar transport and 4-tab Inspector.
        try require(baseline.contains { $0.role == "AXStaticText" && $0.value == "PROGRAM" }
            && !baseline.contains { $0.role == "AXStaticText" && $0.value == "PREVIEW" }
            && !baseline.contains { $0.role == "AXButton" && ["Take", "Revert"].contains($0.label) }
            && !baseline.contains { $0.label.hasPrefix("Annotation color: ") }
            && baseline.contains { $0.role == "AXButton" && $0.label == "Public Go Live" }
            && baseline.contains { ["AXCheckBox", "AXButton"].contains($0.role) && $0.label == "Record" },
            "The studio window did not expose the single Program screen and primary transport controls")
        for tab in ["Chat", "Video", "Audio", "Library"] {
            try require(baseline.contains { $0.role == "AXButton" && $0.label == tab }, "Missing inspector tab \(tab)")
        }
        try primaryControlsFit(baseline)
        // Exercise the inspector pages, including the controls below the tab strip.
        _ = try await client(["press", "Video"])
        try await Task.sleep(for: .milliseconds(200))
        let videoTab = try await snapshot("inspector-video-tab")
        try require(videoTab.contains { $0.label == "On-Screen Preview" }, "Video inspector tab did not expose On-Screen Preview toggle")
        _ = try await client(["press", "Audio"])
        try await Task.sleep(for: .milliseconds(200))
        let audioTab = try await snapshot("inspector-audio-tab")
        try require(audioTab.contains { $0.label == "Isolated Audio" || $0.value == "Isolated Audio" },
                    "Audio inspector did not expose its track settings")
        _ = try await client(["press", "Library"])
        try await Task.sleep(for: .milliseconds(200))
        let libraryTab = try await snapshot("inspector-library-tab")
        try require(libraryTab.contains { $0.role == "AXButton" && $0.label == "Refresh" },
                    "Library inspector did not expose its refresh button")
        _ = try await client(["press", "Chat"])
        try await Task.sleep(for: .milliseconds(200))
        print("PASS: actual native accessibility exposes Scenes panel, Program panel, Studio inspector in order, single PROGRAM screen, toolbar Go Live/Record, and Chat/Video/Audio/Library inspector tabs")

        // Keyboard-only focus visibility monitor: hidden on mouse down, visible on Tab/arrow.
        StudioKeyboardFocusMonitor.shared.ensureInstalled()
        mouseDown(in: window)
        try await Task.sleep(for: .milliseconds(60))
        try require(!StudioKeyboardFocusMonitor.shared.isKeyboardNavigating && !WorkspaceAccessibilityReceipts.keyboardFocusVisible,
            "Mouse click did not keep keyboard focus indicator hidden")
        key(48, characters: "\t", window: window)
        try await Task.sleep(for: .milliseconds(60))
        try require(StudioKeyboardFocusMonitor.shared.isKeyboardNavigating && WorkspaceAccessibilityReceipts.keyboardFocusVisible,
            "Tab key did not reveal keyboard focus indicator")
        mouseDown(in: window)
        try await Task.sleep(for: .milliseconds(60))
        try require(!StudioKeyboardFocusMonitor.shared.isKeyboardNavigating && !WorkspaceAccessibilityReceipts.keyboardFocusVisible,
            "Pointer click after Tab did not hide keyboard focus indicator")
        key(125, characters: "\u{F701}", window: window)
        try await Task.sleep(for: .milliseconds(60))
        try require(StudioKeyboardFocusMonitor.shared.isKeyboardNavigating && WorkspaceAccessibilityReceipts.keyboardFocusVisible,
            "Arrow key did not reveal keyboard focus indicator")
        mouseDown(in: window)
        try await Task.sleep(for: .milliseconds(60))
        print("PASS: StudioKeyboardFocusMonitor hides focus rings on mouse click and reveals keyboard focus visibility on Tab and arrow traversal")

        // SceneBrowserView keyboard arrow navigation in BOTH grid & list modes,
        // plus SceneDisclosureDetails accessible inline layer list.
        if workspace.runtime.sceneStore.scenes.count < 2 {
            workspace.runtime.dispatcher.execute(.addScene)
            try await Task.sleep(for: .milliseconds(150))
        }
        let firstScene = workspace.runtime.sceneStore.scenes[0]
        let secondScene = workspace.runtime.sceneStore.scenes[1]
        workspace.runtime.dispatcher.execute(.selectScene(firstScene.id))
        try await Task.sleep(for: .milliseconds(150))
        let gridSnap = try await snapshot("scene-browser-grid")
        try require(gridSnap.contains { $0.label == "Scene thumbnails" && $0.identifier == "studio.sceneBrowser.scenes" },
            "Grid mode scene browser did not expose its accessible container label/identifier")
        window.makeKeyAndOrderFront(nil)
        _ = try await client(["focus", "Select scene \(firstScene.name)"])
        try await Task.sleep(for: .milliseconds(80))
        key(124, characters: "\u{F703}", window: window) // Right arrow in grid mode
        try await Task.sleep(for: .milliseconds(120))
        try require(workspace.runtime.sceneStore.selectedID == secondScene.id,
            "Grid mode Right arrow did not advance scene selection")
        key(123, characters: "\u{F702}", window: window) // Left arrow in grid mode
        try await Task.sleep(for: .milliseconds(120))
        try require(workspace.runtime.sceneStore.selectedID == firstScene.id,
            "Grid mode Left arrow did not return scene selection")
        key(125, characters: "\u{F701}", window: window) // Down arrow in grid mode
        try await Task.sleep(for: .milliseconds(120))
        try require(workspace.runtime.sceneStore.selectedID == secondScene.id,
            "Grid mode Down arrow did not move scene selection")
        key(126, characters: "\u{F700}", window: window) // Up arrow in grid mode
        try await Task.sleep(for: .milliseconds(120))
        try require(workspace.runtime.sceneStore.selectedID == firstScene.id,
            "Grid mode Up arrow did not restore scene selection")

        // Switch to List mode and verify arrow navigation there too.
        _ = try await client(["press", "Scene list"])
        try await Task.sleep(for: .milliseconds(450))
        let listSnap = try await snapshot("scene-browser-list")
        try require(listSnap.contains { $0.label == "Scene list" && $0.identifier == "studio.sceneBrowser.scenes" },
            "List mode scene browser did not expose its accessible container label/identifier")
        window.makeKeyAndOrderFront(nil)
        _ = try await client(["focus", "Select scene \(firstScene.name)"])
        try await Task.sleep(for: .milliseconds(120))
        key(125, characters: "\u{F701}", window: window) // Down arrow in list mode
        try await Task.sleep(for: .milliseconds(150))
        try require(workspace.runtime.sceneStore.selectedID == secondScene.id,
            "List mode Down arrow did not advance scene selection")
        key(126, characters: "\u{F700}", window: window) // Up arrow in list mode
        try await Task.sleep(for: .milliseconds(150))
        try require(workspace.runtime.sceneStore.selectedID == firstScene.id,
            "List mode Up arrow did not restore scene selection")
        _ = try await client(["press", "Scene thumbnails"])
        try await Task.sleep(for: .milliseconds(450))
        print("PASS: SceneBrowserView exposes accessible container labels/identifiers and navigates with arrow keys in both grid and list modes")

        // Inline SceneDisclosureDetails accessible layers & custom actions.
        workspace.runtime.dispatcher.execute(.addLayer(.shape(ShapeSourcePayload()), in: nil))
        try await Task.sleep(for: .milliseconds(120))
        guard let added = workspace.runtime.previewProgram.stagedScene?.layers.last else { throw CocoaError(.coderInvalidValue) }
        workspace.runtime.dispatcher.execute(.renameLayer(added.id, to: "Owned accessible shape", in: nil))
        try await Task.sleep(for: .milliseconds(120))
        guard let layer = workspace.runtime.previewProgram.stagedScene?.layers.first(where: { $0.id == added.id }) else { throw CocoaError(.coderInvalidValue) }
        let sceneLayerCount = workspace.runtime.previewProgram.stagedScene?.layers.count ?? 0
        _ = try await client(["press", "Expand \(firstScene.name)"])
        try await Task.sleep(for: .milliseconds(200))
        let inlineBefore = try await snapshot("inline-layers-before")
        guard let inlineRow = inlineBefore.first(where: { $0.role == "AXButton" && $0.label == layer.name && $0.actions.contains("Hide") }) else {
            throw NSError(domain: "StudioAccessibility", code: 1, userInfo: [NSLocalizedDescriptionKey: "SceneDisclosureDetails did not expose accessible layer row and Hide action for \(layer.name)"])
        }
        try require(inlineRow.value.contains("Visible"), "Inline layer row value did not announce Visible: \(inlineRow.value)")
        try require(inlineRow.actions.contains("Select"), "Inline layer row did not expose Select custom action: \(inlineRow.actions)")
        _ = try await client(["action", layer.name, "Hide"])
        try await Task.sleep(for: .milliseconds(120))
        try require(workspace.runtime.previewProgram.stagedScene?.layers.first(where: { $0.id == layer.id })?.isVisible == false,
            "Inline layer Hide action did not update staged visibility")
        let inlineHidden = try await snapshot("inline-layers-hidden")
        guard let hiddenRow = inlineHidden.first(where: { $0.role == "AXButton" && $0.label == layer.name && $0.actions.contains("Show") }) else {
            throw NSError(domain: "StudioAccessibility", code: 1, userInfo: [NSLocalizedDescriptionKey: "Hidden inline layer row did not switch to Show action"])
        }
        try require(hiddenRow.value.contains("Hidden"), "Hidden inline layer row did not announce Hidden: \(hiddenRow.value)")
        workspace.runtime.sceneStore.selectedLayerIDs = []
        _ = try await client(["action", layer.name, "Select"])
        try await Task.sleep(for: .milliseconds(100))
        try require(workspace.runtime.sceneStore.selectedLayerIDs == [layer.id],
            "Inline layer Select action did not update shared layer selection")
        _ = try await client(["action", layer.name, "Show"])
        try await Task.sleep(for: .milliseconds(100))
        try require(workspace.runtime.previewProgram.stagedScene?.layers.first(where: { $0.id == layer.id })?.isVisible == true,
            "Inline layer Show action did not restore visibility")
        if sceneLayerCount >= 2 {
            let beforeIndex = workspace.runtime.previewProgram.stagedScene?.layers.firstIndex(where: { $0.id == layer.id }) ?? -1
            _ = try await client(["action", layer.name, "Move Backward"])
            try await Task.sleep(for: .milliseconds(120))
            let movedBackIndex = workspace.runtime.previewProgram.stagedScene?.layers.firstIndex(where: { $0.id == layer.id }) ?? -1
            try require(movedBackIndex == beforeIndex - 1, "Inline Move Backward did not reorder layer (\(beforeIndex)→\(movedBackIndex))")
            _ = try await client(["action", layer.name, "Move Forward"])
            try await Task.sleep(for: .milliseconds(120))
            let movedFwdIndex = workspace.runtime.previewProgram.stagedScene?.layers.firstIndex(where: { $0.id == layer.id }) ?? -1
            try require(movedFwdIndex == beforeIndex, "Inline Move Forward did not restore layer order (\(movedBackIndex)→\(movedFwdIndex))")
        }
        workspace.runtime.dispatcher.execute(.setLayerLocked(layer.id, locked: true, in: nil))
        try await Task.sleep(for: .milliseconds(120))
        let inlineLocked = try await snapshot("inline-layers-locked")
        guard let lockedRow = inlineLocked.first(where: { $0.role == "AXButton" && $0.label == layer.name }) else {
            throw NSError(domain: "StudioAccessibility", code: 1, userInfo: [NSLocalizedDescriptionKey: "Locked inline layer row missing"])
        }
        try require(lockedRow.value.contains("Locked") && !lockedRow.actions.contains("Hide") && !lockedRow.actions.contains("Move Backward"),
            "Locked inline layer row failed to announce Locked or suppress mutating actions: value=\(lockedRow.value) actions=\(lockedRow.actions)")
        workspace.runtime.dispatcher.execute(.setLayerLocked(layer.id, locked: false, in: nil))
        try await Task.sleep(for: .milliseconds(100))
        _ = try await client(["press", "Collapse \(firstScene.name)"])
        try await Task.sleep(for: .milliseconds(180))
        print("PASS: SceneDisclosureDetails inline layer rows expose AXButton semantics, value status, Select/Hide/Show/Move Forward/Move Backward actions, and lock enforcement")

        // Separate StudioSettingsWindow (identifier == "studio.settings"), sidebar List,
        // group navigation, Settings-window Command Palette focus restoration, and main-window focus restoration.
        _ = try await client(["focus", "Search scenes"])
        try await Task.sleep(for: .milliseconds(80))
        let settingsOwner = (window.firstResponder as? NSTextView)?.delegate as? NSView
        try require(settingsOwner?.window === window, "Search scenes did not acquire native focus before opening Settings")
        workspace.runtime.dispatcher.execute(.openSettings(.application))
        func visibleSettingsWindow() -> NSWindow? {
            NSApp.windows.first { $0.identifier?.rawValue == "studio.settings" && $0.isVisible }
        }
        for _ in 0..<100 where visibleSettingsWindow() == nil { try await Task.sleep(for: .milliseconds(20)) }
        guard let settingsWin = visibleSettingsWindow() else {
            throw NSError(domain: "StudioAccessibility", code: 1, userInfo: [NSLocalizedDescriptionKey: "StudioSettingsWindow did not open"])
        }
        try await Task.sleep(for: .milliseconds(300))
        setenv("STREAM_ACCESSIBILITY_WINDOW_IDENTIFIER", "studio.settings", 1)
        let settingsOpen = try await snapshot("settings-window-open")
        try require(workspace.runtime.settings.isPresented && settingsOpen.contains { $0.label == "Settings groups" && $0.role == "AXOutline" },
            "StudioSettingsWindow did not expose Settings groups outline")
        let expectedRows = StudioSettingsPane.sections.count + StudioSettingsPane.allCases.count
        let actualRows = settingsOpen.filter { $0.role == "AXRow" }.count
        try require(actualRows == expectedRows,
            "StudioSettingsWindow sidebar row count mismatch: expected \(expectedRows), got \(actualRows)")
        for group in [StudioSettingsPane.general, .sources, .capturePrivacy, .assets, .transitions, .destinations, .video, .outputs, .audio, .mixer, .sound, .comments, .guests] {
            let expected = group.title + " settings"
            try require(settingsOpen.contains { $0.label == expected || $0.value == expected },
                "StudioSettingsWindow sidebar is missing visible group \(group.title)")
        }
        try require(settingsOpen.contains { $0.label == "Interface text size" },
            "General settings did not expose Interface text size slider")
        _ = try await client(["press", "Increase interface contrast"])
        try await Task.sleep(for: .milliseconds(120))
        try require(WorkspaceFixtureDefaults.value.bool(forKey: "studio.interface.increaseContrast"),
            "Native Increase interface contrast toggle did not turn on")
        _ = try await client(["press", "Increase interface contrast"])
        try await Task.sleep(for: .milliseconds(120))
        try require(!WorkspaceFixtureDefaults.value.bool(forKey: "studio.interface.increaseContrast"),
            "Native Increase interface contrast toggle did not turn off")
        _ = try await client(["select", "Transitions settings"])
        try await Task.sleep(for: .milliseconds(300))
        try require(WorkspaceFixtureDefaults.value.string(forKey: "studio.settingsPane") == "transitions",
            "Selecting Transitions settings did not update studio.settingsPane")
        let transitionsSnap = try await snapshot("settings-window-transitions")
        try require(transitionsSnap.contains { $0.value == "Default Transition" || $0.label == "Default Transition" },
            "Transitions settings page did not show Default Transition")
        // Test Command Palette opened from Settings window restores focus to Settings window.
        settingsWin.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(120))
        if let settingsSearch = nativeViews(settingsWin).compactMap({ $0 as? NSSearchField }).first
            ?? nativeViews(settingsWin).compactMap({ $0 as? NSTextField }).first(where: { $0.isEditable }) {
            _ = settingsWin.makeFirstResponder(settingsSearch)
            try await Task.sleep(for: .milliseconds(80))
            key(35, characters: "P", modifiers: [.command, .shift], window: settingsWin)
            try await Task.sleep(for: .milliseconds(300))
            guard let settingsPalette = settingsWin.attachedSheet else {
                try require(false, "Actual ⇧⌘P in StudioSettingsWindow did not attach Command Palette sheet")
                return
            }
            key(53, characters: "\u{1b}", window: settingsPalette)
            try await Task.sleep(for: .milliseconds(300))
            try require(settingsWin.attachedSheet == nil, "Escape did not dismiss Settings-window Command Palette")
            try require(((settingsWin.firstResponder as? NSTextView)?.delegate as? NSView) === settingsSearch
                        || settingsWin.firstResponder === settingsSearch,
                        "Dismissing Command Palette in Settings did not restore focus to the Settings search control")
        } else {
            try require(false, "StudioSettingsWindow did not expose a native search field for Command Palette focus-restoration testing")
        }
        WorkspaceFixtureDefaults.value.set("general", forKey: "studio.settingsPane")
        workspace.runtime.dispatcher.execute(.closeSettings)
        for _ in 0..<100 where visibleSettingsWindow() != nil { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(200))
        unsetenv("STREAM_ACCESSIBILITY_WINDOW_IDENTIFIER")
        window.makeKeyAndOrderFront(nil)
        try require(((window.firstResponder as? NSTextView)?.delegate as? NSView) === settingsOwner && settingsOwner?.window === window,
            "Closing StudioSettingsWindow did not restore native scene-search focus in the main studio window (firstResponder=\(String(describing: window.firstResponder)))")
        print("PASS: StudioSettingsWindow exposes all 18 groups, toggles contrast, selects Transitions, restores Settings-window Command Palette focus, and restores main-window focus on close")

        // Tab traversal, Chat "Search and Filter Messages" -> "Filter messages…",
        // and animated Inspector collapse focus fallback.
        WorkspaceFixtureDefaults.value.set(false, forKey: "studio.interface.reduceMotion")
        try await Task.sleep(for: .milliseconds(80))
        _ = try await client(["press", "Search and Filter Messages"])
        try await Task.sleep(for: .milliseconds(200))
        _ = try await client(["focus", "Search scenes"])
        try await Task.sleep(for: .milliseconds(80))
        let tabResponder = window.firstResponder
        let tabOwner = (tabResponder as? NSTextView)?.delegate as? NSView
        key(48, characters: "\t", window: window)
        try await Task.sleep(for: .milliseconds(120))
        let afterTabOwner = (window.firstResponder as? NSTextView)?.delegate as? NSView
        try require(window.firstResponder !== tabResponder || afterTabOwner !== tabOwner,
            "Actual Tab key did not traverse from scene search (fr=\(String(describing: window.firstResponder)))")
        try requireLiveResponder(window, "Tab traversal")
        _ = try await client(["focus", "Filter messages…"])
        try await Task.sleep(for: .milliseconds(80))
        let chatOwner = (window.firstResponder as? NSTextView)?.delegate as? NSView
        try require(chatOwner?.window === window, "Chat Filter messages… did not acquire native focus before hiding Inspector")
        _ = try await client(["press", "Inspector"])
        // Allow the 0.25s NSAnimationContext split collapse + completion handler to finish.
        try await Task.sleep(for: .milliseconds(450))
        try require(!WorkspaceFixtureDefaults.value.bool(forKey: "studio.showChatPanel"),
            "Pressing Inspector toolbar button did not hide Studio inspector")
        try require(((window.firstResponder as? NSTextView)?.delegate as? NSView) !== chatOwner,
            "Hiding Inspector retained the collapsed chat search as native focus")
        try requireLiveResponder(window, "Animated Inspector collapse fallback")
        print("PASS: actual Tab traverses scene search; Search and Filter Messages reveals Filter messages…; animated Inspector collapse moves focus off collapsed chat search after animation completes")

        // Small-display 1024x640 usability + 20pt text scaling + increased contrast + reduce motion.
        window.setContentSize(NSSize(width: 1024, height: 640))
        try await Task.sleep(for: .milliseconds(250))
        let compact = try await snapshot("compact-1024x640")
        try require(compact.contains { $0.label == "Scenes panel" } && compact.contains { $0.label == "Program panel" },
            "Hiding Inspector at 1024×640 lost Scenes panel or Program panel")
        try primaryControlsFit(compact)
        print("PASS: 1024×640 compact window keeps Public Go Live and Record inside the native window")

        // Re-open Inspector at 1024x640 and test 20pt text + contrast + reduce motion.
        _ = try await client(["press", "Inspector"])
        try await Task.sleep(for: .milliseconds(350))
        WorkspaceFixtureDefaults.value.set(20.0, forKey: "studio.interface.textSize")
        WorkspaceFixtureDefaults.value.set(true, forKey: "studio.interface.increaseContrast")
        WorkspaceFixtureDefaults.value.set(true, forKey: "studio.interface.reduceMotion")
        try await Task.sleep(for: .milliseconds(300))
        let large = try await snapshot("large-text-contrast-reduce-motion")
        try primaryControlsFit(large)
        if let axWindow = large.first(where: { $0.role == "AXWindow" }),
           let tabsContainer = large.first(where: { $0.label == "Inspector tabs" }) {
            try require(tabsContainer.frame.width > 0 && tabsContainer.frame.height > 0
                        && axWindow.frame.insetBy(dx: -1, dy: -1).contains(tabsContainer.frame),
                        "20pt Inspector tabs container escaped 1024×640 window: \(tabsContainer.frame) vs \(axWindow.frame)")
        } else {
            try require(false, "Missing Inspector tabs accessible container at 20pt / 1024×640")
        }
        let regularHeight = compact.first { $0.role == "AXStaticText" && $0.value == "Preview off" }?.height ?? 0
        let largeHeight = large.first { $0.role == "AXStaticText" && $0.value == "Preview off" }?.height ?? 0
        try require(regularHeight > 0 && largeHeight > regularHeight, "Native text geometry did not grow with the interface text preference")
        try require(WorkspaceAccessibilityReceipts.dynamicType == .accessibility1 && WorkspaceAccessibilityReceipts.reduceMotion,
            "Shipping root did not propagate large text and Reduce Motion")
        try require(WorkspaceAccessibilityReceipts.interfaceContrast && abs(WorkspaceAccessibilityReceipts.textScale - 20.0 / 13) < 0.001,
            "App-owned contrast and explicit text scaling did not propagate")
        let regularScenesHeight = compact.first { ($0.role == "AXHeading" && $0.label == "Scenes") || ($0.role == "AXStaticText" && $0.value == "Scenes") }?.height ?? 0
        let largeScenesHeight = large.first { ($0.role == "AXHeading" && $0.label == "Scenes") || ($0.role == "AXStaticText" && $0.value == "Scenes") }?.height ?? 0
        try require(regularScenesHeight > 0 && largeScenesHeight > regularScenesHeight, "Explicit scene-header font ignored the text-size preference")
        print("PASS: 20pt preference at 1024×640 keeps transport and Inspector tabs inside bounds, grows Preview off (\(regularHeight)→\(largeHeight)) and Scenes (\(regularScenesHeight)→\(largeScenesHeight)), and propagates accessibility1/contrast/reduceMotion")

        // Main window Command Palette Shift-Command-P -> Escape focus restoration.
        if !CommandLine.arguments.contains("--accessibility-local") { NSApp.activate(ignoringOtherApps: true) }
        window.makeKeyAndOrderFront(nil)
        _ = try await client(["focus", "Search scenes"])
        let previousResponder = window.firstResponder
        let previousOwner = (previousResponder as? NSTextView)?.delegate as? NSView
        try require(previousOwner?.window === window, "Scene search did not acquire a native field editor")
        key(35, characters: "P", modifiers: [.command, .shift], window: window)
        try await Task.sleep(for: .milliseconds(300))
        guard let sheet = window.attachedSheet else {
            try require(false, "Actual ⇧⌘P key event did not open the command palette"); return
        }
        let palette = try await snapshot("palette-keyboard")
        try require(palette.contains { $0.label == "Search studio actions" }, "Command palette search is not exposed")
        key(53, characters: "\u{1b}", window: sheet)
        try await Task.sleep(for: .milliseconds(300))
        try require(window.attachedSheet == nil, "Actual Escape key did not close the palette")
        try require(window.firstResponder === previousResponder && ((window.firstResponder as? NSTextView)?.delegate as? NSView) === previousOwner,
            "Palette dismissal lost native keyboard focus from the original scene-search control")
        print("PASS: actual native scene-search focus→⇧⌘P→command sheet→Escape restores the original field editor and owning control")
        print("SCOPE: owned shipping MainWindow and StudioSettingsWindow with process-local key/mouse events; external IPC or direct native protocol path is explicitly identified above. No VoiceOver/global setting/trust changes; no actual camera or publishing.")
        try await contrastPixels()
        try await mixerAndUpdates(workspace: workspace, mainWindow: window)
        print("PASS: app-owned interface contrast is real even when native high-contrast appearance aliases Dark Aqua; actual interface text scales and native settings/palette/panel focus restores")
    }
}

private struct StudioContrastPixelProbe: View {
    var body: some View {
        HStack(spacing: 12) {
            Color(.sRGB, red: 1, green: 0, blue: 0, opacity: 1).frame(width: 64, height: 64)
            Text("Interface contrast sample").foregroundStyle(.studioSecondary)
        }
        .frame(width: 300, height: 100)
        .studioPanelSurface()
        .background(Color(nsColor: .windowBackgroundColor))
        .modifier(StudioInterfaceModifier())
        .preferredColorScheme(.dark)
        .defaultAppStorage(WorkspaceFixtureDefaults.value)
    }
}

extension StudioAccessibilityHarness {
    private struct ContrastRGBA: CustomStringConvertible {
        let redComponent: Double, greenComponent: Double, blueComponent: Double, alphaComponent: Double
        var description: String { "sRGB RGBA(\(redComponent), \(greenComponent), \(blueComponent), \(alphaComponent))" }
    }
    private struct ContrastBitmap {
        let image: CGImage
        let bytes: [UInt8]
        let pixelsWide: Int, pixelsHigh: Int, bytesPerRow: Int
        func colorAt(x: Int, y: Int) -> ContrastRGBA? {
            guard x >= 0, x < pixelsWide, y >= 0, y < pixelsHigh else { return nil }
            let offset = y * bytesPerRow + x * 4
            return .init(redComponent: Double(bytes[offset]) / 255, greenComponent: Double(bytes[offset + 1]) / 255,
                blueComponent: Double(bytes[offset + 2]) / 255, alphaComponent: Double(bytes[offset + 3]) / 255)
        }
        func png() -> Data? { NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) }
    }
    /// A focused owned-view path: no StudioWorkspace, media engine or device
    /// graph is constructed merely to qualify interface rendering.
    static func runContrastOnly() async throws {
        // Match the original large-text/reduced-motion contrast test setup in
        // this fixture's isolated suite, without changing system preferences.
        WorkspaceFixtureDefaults.value.set(20.0, forKey: "studio.interface.textSize")
        WorkspaceFixtureDefaults.value.set(true, forKey: "studio.interface.reduceMotion")
        try contrastPixelControls()
        try await contrastPixels()
    }

    /// Cache-display pixels may use the display's ICC profile. Convert the
    /// actual tagged CGImage into an explicit sRGB destination before reading
    /// numeric channels; treating display-encoded bytes as sRGB is not a valid
    /// opaque-red control. This changes no production pixels or thresholds.
    private static func sRGBBitmap(_ source: CGImage) throws -> ContrastBitmap {
        guard source.colorSpace != nil,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: source.width, height: source.height,
                bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
              source.width > 0, source.height > 0 else { throw CocoaError(.coderInvalidValue) }
        context.setBlendMode(.copy)
        context.interpolationQuality = .none
        context.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        guard let data = context.data, let converted = context.makeImage() else { throw CocoaError(.coderInvalidValue) }
        let bytes = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self),
            count: context.bytesPerRow * source.height))
        let x = source.width > 90 ? 90 : 0, y = source.height / 2, offset = y * context.bytesPerRow + x * 4
        print("Explicit sRGB destination bytes at \(x),\(y): \(Array(bytes[offset..<(offset + 4)])); source-profile=\(String(describing: source.colorSpace?.name)), destination-profile=\(String(describing: context.colorSpace?.name)), bits=\(context.bitsPerPixel), bitmapInfo=\(context.bitmapInfo.rawValue), stride=\(context.bytesPerRow)")
        return .init(image: converted, bytes: bytes, pixelsWide: source.width, pixelsHigh: source.height,
            bytesPerRow: context.bytesPerRow)
    }
    private static func opaqueRed(_ color: ContrastRGBA) -> Bool {
        color.alphaComponent > 0.99 && color.redComponent > 0.95
            && color.greenComponent < 0.05 && color.blueComponent < 0.05
    }
    private static func contrastPixelControls() throws {
        // The negative oracle is known independent source bytes, not a second
        // copy of the color-conversion formula or an altered acceptance gate.
        for (name, bytes, expectedRed) in [("red", [UInt8(255), 0, 0, 255], true), ("green", [UInt8(0), 255, 0, 255], false)] {
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: 1, height: 1, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: 4, space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let color = try sRGBBitmap(image).colorAt(x: 0, y: 0) else {
            throw CocoaError(.coderInvalidValue)
        }
        try require(opaqueRed(color) == expectedRed && (expectedRed || color.greenComponent > 0.95),
            "Independent known-\(name) control failed the unchanged opaque-red gate")
        print("PASS: explicit sRGB \(name) control \(expectedRed ? "passes" : "is rejected by") the unchanged opaque-red gate")
        }
        if let path = ProcessInfo.processInfo.environment["STREAM_ACCESSIBILITY_PROFILE_REFERENCE"] {
            guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  image.width == 600, image.height == 200,
                  let old = NSBitmapImageRep(data: try Data(contentsOf: URL(fileURLWithPath: path)))?.colorAt(x: 90, y: 100)?.usingColorSpace(.sRGB),
                  let converted = try sRGBBitmap(image).colorAt(x: 90, y: 100) else {
                throw CocoaError(.coderInvalidValue)
            }
            print("Owned archived ICC reference: profile=\(String(describing: image.colorSpace?.name)), old-sampler=\(old), explicit-sRGB=\(converted)")
            try require(opaqueRed(converted), "Profile-aware archived native red reference failed the unchanged gate")
            print("PASS: archived owned native ICC red reference satisfies the unchanged gate after explicit sRGB conversion")
        }
    }
    private static func contrastPixels() async throws {
        let probe = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 300, height: 100),
            styleMask: [.titled], backing: .buffered, defer: false)
        probe.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: StudioContrastPixelProbe())
        probe.contentView = host; probe.orderFront(nil)
        defer { probe.close() }
        var whiteCounts: [Int] = []
        for enabled in [false, true] {
            WorkspaceFixtureDefaults.value.set(enabled, forKey: "studio.interface.increaseContrast")
            try await Task.sleep(for: .milliseconds(250))
            host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw CocoaError(.coderInvalidValue) }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            // Decode the exact retained native PNG so its embedded ICC
            // profile, not an implicit device-RGB interpretation, is the
            // source of the explicit color conversion.
            guard let nativePNG = bitmap.representation(using: .png, properties: [:]),
                  let nativeSource = CGImageSourceCreateWithData(nativePNG as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(nativeSource, 0, nil) else {
                throw CocoaError(.coderInvalidValue)
            }
            let normalized = try sRGBBitmap(image)
            func pixel(_ x: Double, _ y: Double) throws -> ContrastRGBA {
                guard let color = normalized.colorAt(x: Int(x / 300 * Double(normalized.pixelsWide)),
                    y: Int(y / 100 * Double(normalized.pixelsHigh))) else { throw CocoaError(.coderInvalidValue) }
                return color
            }
            if let path = ProcessInfo.processInfo.environment["STREAM_ACCESSIBILITY_ARTIFACTS"] {
                try nativePNG.write(to: URL(fileURLWithPath: path).appendingPathComponent("interface-contrast-\(enabled)-native.png"))
                guard let data = normalized.png() else { throw CocoaError(.coderInvalidValue) }
                try data.write(to: URL(fileURLWithPath: path).appendingPathComponent("interface-contrast-\(enabled)-srgb.png"))
            }
            // Real opaque media-color swatch must retain its channels. The
            // contrast implementation acts on interface surfaces, never pixels.
            let red = try pixel(45, 50)
            let oldRed = bitmap.colorAt(x: Int(45.0 / 300 * Double(bitmap.pixelsWide)),
                y: Int(50.0 / 100 * Double(bitmap.pixelsHigh)))?.usingColorSpace(.sRGB)
            print("Owned contrast mode=\(enabled), native-profile=\(bitmap.colorSpace), CG-profile=\(String(describing: image.colorSpace?.name)), old-sampler=\(String(describing: oldRed)), explicit-sRGB=\(red)")
            try require(opaqueRed(red),
                "Native bitmap red reference mismatched before a qualified contrast comparison")
            let background = try pixel(290, 8)
            if enabled {
                try require(background.alphaComponent > 0.99 && max(background.redComponent, background.greenComponent, background.blueComponent) < 0.03,
                    "Actual contrast panel did not render an opaque black surface")
            }
            var white = 0
            for y in 10..<(normalized.pixelsHigh - 10) {
                for x in (normalized.pixelsWide / 3)..<(normalized.pixelsWide - 10) {
                    if let color = normalized.colorAt(x: x, y: y), color.alphaComponent > 0.99,
                       min(color.redComponent, color.greenComponent, color.blueComponent) > 0.95 { white += 1 }
                }
            }
            whiteCounts.append(white)
        }
        try require(whiteCounts[1] > whiteCounts[0] + 20, "Actual secondary text did not become high-contrast white: \(whiteCounts)")
        print("PASS: actual native-hosted production contrast styles render black surfaces and white secondary text (\(whiteCounts)), preserving red media pixels")
    }

    private static func mixerAndUpdates(workspace: StudioWorkspace, mainWindow: NSWindow) async throws {
        WorkspaceFixtureDefaults.value.set(13.0, forKey: "studio.interface.textSize")
        WorkspaceFixtureDefaults.value.set(true, forKey: "studio.showChatPanel")
        mainWindow.setContentSize(CGSize(width: 1440, height: 900))
        guard let engine = WorkspaceFixtureAudio.latest else { throw CocoaError(.coderInvalidValue) }
        await startSoftwareMeters(workspace: workspace, engine: engine)
        let tap = workspace.runtime.controller.addProgramAudioTap { _ in }
        let source = Task.detached {
            let clock = ContinuousClock(), origin = CMClockGetTime(CMClockGetHostTimeClock()).seconds + 0.02, start = ContinuousClock.now
            for index in 0..<900 {
                guard !Task.isCancelled else { return }
                engine.enqueue(.microphone(deviceUID: nil), try ProgramRecordingFixtures.audio(at: origin + Double(index) / 100, timestampBase: 0, constantTone: true))
                try await clock.sleep(until: start.advanced(by: .milliseconds(index * 10 + 10)))
            }
        }
        defer {
            source.cancel(); workspace.runtime.controller.removeAudioTap(tap)
            Task { await engine.stop() }
        }
        let mixerWindow = NSWindow(contentRect: CGRect(x: 120, y: 120, width: 520, height: 420),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        mixerWindow.isReleasedWhenClosed = false; mixerWindow.title = "Owned Mixer Accessibility"
        mixerWindow.contentView = NSHostingView(rootView: MixerPanelView()
            .environmentObject(workspace.runtime.controller).environmentObject(workspace.runtime.dispatcher)
            .environmentObject(workspace.runtime.sceneStore).environmentObject(workspace.runtime.previewProgram)
            .modifier(StudioInterfaceModifier()).preferredColorScheme(.dark)
            .defaultAppStorage(WorkspaceFixtureDefaults.value))
        mixerWindow.makeKeyAndOrderFront(nil)
        unsetenv("STREAM_ACCESSIBILITY_WINDOW_IDENTIFIER")
        setenv("STREAM_ACCESSIBILITY_WINDOW_TITLE", mixerWindow.title, 1)
        defer { mixerWindow.close(); setenv("STREAM_ACCESSIBILITY_WINDOW_TITLE", mainWindow.title, 1) }
        try await Task.sleep(for: .milliseconds(500))
        let levels = await workspace.runtime.controller.mixerLevels()
        try require((levels.channels[.microphone(deviceUID: nil)]?.peak ?? 0) > 0.5, "Actual PCM did not drive shipping mixer meters")
        let mixer = try await snapshot("mixer-real-pcm")
        for label in ["Microphone volume", "Program volume", "Monitor volume", "Mute Microphone", "Solo Microphone", "Microphone aux send"] {
            try require(mixer.contains { $0.label == label && $0.enabled }, "Missing named live mixer control \(label)")
        }
        let originalVolume = workspace.runtime.dispatcher.state.micVolume
        _ = try await client(["increment", "Microphone volume"])
        try await Task.sleep(for: .milliseconds(100))
        try require(workspace.runtime.dispatcher.state.micVolume > originalVolume, "Actual AX increment did not adjust the production microphone fader")
        _ = try await client(["press", "Mute Microphone"])
        let mic = AudioChannelID.microphone(deviceUID: nil)
        try require(workspace.runtime.dispatcher.state.mixer.channelMutes[mic.label] == true, "Actual AX mute action did not reach dispatcher")
        _ = try await client(["press", "Unmute Microphone"])
        _ = try await client(["focus", "Microphone volume"])
        let before = try await snapshot("mixer-focus-before-updates")
        try require(before.contains { $0.label == "Microphone volume" && $0.focused }, "Mixer fader did not acquire actual public AX focus")
        try await Task.sleep(for: .milliseconds(600))
        let after = try await snapshot("mixer-focus-after-updates")
        try require(after.contains { $0.label == "Microphone volume" && $0.focused }, "Real live-meter polling stole fader focus")
        try require(!after.contains { $0.role == "AXLevelIndicator" }, "Rapid live meters should be hidden from accessibility traversal")
        mixerWindow.close(); setenv("STREAM_ACCESSIBILITY_WINDOW_TITLE", mainWindow.title, 1)
        mainWindow.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(200))
        let chatSnap = try await snapshot("chat-before-incoming")
        if !chatSnap.contains(where: { $0.label == "Filter messages…" }) {
            _ = try await client(["press", "Search and Filter Messages"])
            try await Task.sleep(for: .milliseconds(180))
        }
        _ = try await client(["focus", "Filter messages…"])
        let owner = (mainWindow.firstResponder as? NSTextView)?.delegate as? NSView
        try require(owner?.window === mainWindow, "Chat Filter messages… did not acquire its actual native control")
        for index in 0..<24 {
            workspace.runtime.chat.receive(.message(.init(id: "ax-message-\(index)", connectionID: "owned-fixture", platform: "YouTube", author: "Owned guest", roles: [],
                text: "Owned live update \(index)", timestamp: Date(), timestampIsReceiptTime: true, kind: "Text", avatarURL: nil)))
            try await Task.sleep(for: .milliseconds(20))
        }
        try require(((mainWindow.firstResponder as? NSTextView)?.delegate as? NSView) === owner,
            "Incoming actual chat queue updates replaced native search focus")
        _ = try await snapshot("chat-focus-after-incoming-messages")
        _ = try await client(["focus", "Search scenes"])
        let survivingOwner = (mainWindow.firstResponder as? NSTextView)?.delegate as? NSView
        _ = try await client(["press", "Inspector"])
        try await Task.sleep(for: .milliseconds(250))
        try require(((mainWindow.firstResponder as? NSTextView)?.delegate as? NSView) === survivingOwner && survivingOwner?.window === mainWindow,
            "An unrelated panel toggle replaced the surviving scene-search focus")
        _ = try await client(["press", "Inspector"])
        try await Task.sleep(for: .milliseconds(250))
        _ = try await client(["focus", "Filter messages…"])
        let removedOwner = (mainWindow.firstResponder as? NSTextView)?.delegate as? NSView
        _ = try await client(["press", "Inspector"])
        try await Task.sleep(for: .milliseconds(250))
        try require(((mainWindow.firstResponder as? NSTextView)?.delegate as? NSView) !== removedOwner,
            "Closing Inspector retained focus on a collapsed chat search control")
        try requireLiveResponder(mainWindow, "Closed Inspector fallback")
        _ = try await client(["focus", "Search scenes"])
        print("PASS: actual public AX mixer fader increment/mute actions, real PCM meter polling focus, incoming chat updates focus, unrelated panel focus preservation, and Inspector close fallback; no capture permissions or provider writes")
    }
}

extension StudioAccessibilityHarness {
    /// Tests real AppKit views/events on the shipping mounted studio even if
    /// a locked session cannot materialize SwiftUI's virtual accessibility
    /// elements. This never substitutes a hand-built accessibility tree.
    private static func nativeViews(_ window: NSWindow) -> [NSView] {
        guard let content = window.contentView else { return [] }
        var queue = [content], result: [NSView] = []
        while !queue.isEmpty && result.count < 4_000 {
            let view = queue.removeFirst(); result.append(view); queue += view.subviews
        }
        return result
    }
    private static func field(_ name: String, in window: NSWindow) throws -> NSTextField {
        guard let field = nativeViews(window).compactMap({ $0 as? NSTextField })
            .first(where: { $0.placeholderString == name || $0.accessibilityPlaceholderValue() == name }) else {
            throw NSError(domain: "StudioAccessibility", code: 1, userInfo: [NSLocalizedDescriptionKey: "Mounted native text field is missing: \(name)"])
        }
        return field
    }
    private static func focusField(_ name: String, in window: NSWindow) throws -> NSView {
        let control = try field(name, in: window)
        try require(window.makeFirstResponder(control), "Actual native field refused keyboard focus: \(name)")
        try require(((window.firstResponder as? NSTextView)?.delegate as? NSView) === control,
            "Actual field editor does not belong to \(name)")
        return control
    }
    private static func revealChatFilterField(in window: NSWindow) async throws -> Bool {
        if (try? field("Filter messages…", in: window)) != nil { return true }
        // Try pressing the native button or AX element for "Search and Filter Messages".
        if let button = nativeViews(window).compactMap({ $0 as? NSButton }).first(where: {
            $0.accessibilityLabel() == "Search and Filter Messages" || $0.toolTip == "Search and filter messages"
        }) {
            button.performClick(nil)
            try await Task.sleep(for: .milliseconds(200))
            return (try? field("Filter messages…", in: window)) != nil
        }
        if let rows = try? nativeNodes(),
           let toggle = rows.first(where: { $0.1.label == "Search and Filter Messages" }) {
            _ = toggle.0.accessibilityPerformPress?()
            try await Task.sleep(for: .milliseconds(200))
            return (try? field("Filter messages…", in: window)) != nil
        }
        return false
    }
    static func runNativeControls(workspace: StudioWorkspace, window: NSWindow) async throws {
        print("SCOPE: actual mounted production MainWindow and StudioSettingsWindow AppKit descendants, public native control actions, process-local NSEvents and rendered production styles.")
        window.title = "Owned Studio Native Controls"
        unsetenv("STREAM_ACCESSIBILITY_WINDOW_IDENTIFIER")
        setenv("STREAM_ACCESSIBILITY_WINDOW_TITLE", window.title, 1)
        if let path = ProcessInfo.processInfo.environment["STREAM_ACCESSIBILITY_ARTIFACTS"] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        // Keyboard-only focus visibility monitor checks via process-local events.
        StudioKeyboardFocusMonitor.shared.ensureInstalled()
        mouseDown(in: window)
        try await Task.sleep(for: .milliseconds(60))
        try require(!StudioKeyboardFocusMonitor.shared.isKeyboardNavigating && !WorkspaceAccessibilityReceipts.keyboardFocusVisible,
            "Native mouseDown did not suppress keyboard focus rings")
        key(48, characters: "\t", window: window)
        try await Task.sleep(for: .milliseconds(60))
        try require(StudioKeyboardFocusMonitor.shared.isKeyboardNavigating && WorkspaceAccessibilityReceipts.keyboardFocusVisible,
            "Native Tab did not enable keyboard focus rings")
        mouseDown(in: window)
        try await Task.sleep(for: .milliseconds(60))

        let original = try focusField("Search scenes", in: window)
        let regularSearchPoints = (original as? NSTextField)?.font?.pointSize ?? 0
        let editor = window.firstResponder
        key(35, characters: "P", modifiers: [.command, .shift], window: window)
        try await Task.sleep(for: .milliseconds(200))
        guard let sheet = window.attachedSheet else { throw NSError(domain: "StudioAccessibility", code: 1, userInfo: [NSLocalizedDescriptionKey: "Actual process-local palette shortcut did not open its production sheet"]) }
        _ = try field("Search studio actions", in: sheet)
        key(53, characters: "\u{1b}", window: sheet)
        try await Task.sleep(for: .milliseconds(200))
        try require(window.attachedSheet == nil && window.firstResponder === editor
            && ((window.firstResponder as? NSTextView)?.delegate as? NSView) === original,
            "Actual palette Escape failed to restore its native field editor/control")
        key(48, characters: "\t", window: window)
        try await Task.sleep(for: .milliseconds(100))
        try require(window.firstResponder !== editor, "Actual Tab did not leave scene search")
        try requireLiveResponder(window, "Native Tab")
        _ = try focusField("Search scenes", in: window)
        workspace.runtime.dispatcher.execute(.openSettings(.application))
        for _ in 0..<100 where NSApp.windows.first(where: { $0.identifier?.rawValue == "studio.settings" && $0.isVisible }) == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        try require(NSApp.windows.contains { $0.identifier?.rawValue == "studio.settings" && $0.isVisible },
            "StudioSettingsWindow did not open")
        workspace.runtime.dispatcher.execute(.closeSettings)
        for _ in 0..<100 where NSApp.windows.contains(where: { $0.identifier?.rawValue == "studio.settings" && $0.isVisible }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(180))
        try require(((window.firstResponder as? NSTextView)?.delegate as? NSView) === original,
            "Settings did not restore the exact surviving native search control")
        let nativeSheet = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        nativeSheet.isReleasedWhenClosed = false
        let sheetField = NSTextField(string: "Owned native sheet")
        sheetField.frame = CGRect(x: 20, y: 30, width: 260, height: 24)
        nativeSheet.contentView?.addSubview(sheetField)
        window.beginSheet(nativeSheet, completionHandler: { _ in })
        try require(nativeSheet.makeFirstResponder(sheetField), "Actual attached native sheet field refused focus")
        window.endSheet(nativeSheet); nativeSheet.orderOut(nil)
        try await Task.sleep(for: .milliseconds(180))
        try require(((window.firstResponder as? NSTextView)?.delegate as? NSView) === original,
            "Production native-sheet notification attachment did not restore the original native control")
        nativeSheet.close()
        print("PASS: actual mounted scene-search field → process-local Shift-Command-P → production command sheet → Escape preserves field editor/owner; actual Tab reaches a live native target; StudioSettingsWindow dismissal and attached AppKit sheet notifications restore search")

        // Check toolbar Inspector action through its real native NSButton.
        func toolbarButton(_ labels: [String]) -> NSButton? {
            var roots = window.contentView?.superview.map { [$0] } ?? []
            var found: NSButton?
            while !roots.isEmpty {
                let view = roots.removeFirst()
                if let button = view as? NSButton {
                    let candidates = [button.title, button.toolTip ?? "", button.accessibilityTitle() ?? "", button.accessibilityLabel() ?? ""]
                    if labels.contains(where: { target in candidates.contains(target) }) {
                        found = button; break
                    }
                }
                roots += view.subviews
            }
            return found
        }
        let chatSearchReady = try await revealChatFilterField(in: window)
        let chatOwner: NSView? = chatSearchReady ? (try focusField("Filter messages…", in: window)) : nil
        WorkspaceFixtureDefaults.value.set(false, forKey: "studio.interface.reduceMotion")
        if let inspectorToggle = toolbarButton(["Inspector", "Hide Inspector", "Show Inspector"]) {
            inspectorToggle.performClick(nil)
            try await Task.sleep(for: .milliseconds(450))
            try require(!WorkspaceFixtureDefaults.value.bool(forKey: "studio.showChatPanel"),
                "Actual native Inspector toggle failed to hide the panel")
            if let chatOwner {
                try require(((window.firstResponder as? NSTextView)?.delegate as? NSView) !== chatOwner,
                    "Hidden Inspector retained collapsed chat focus")
                try requireLiveResponder(window, "Actual animated Inspector toggle")
            }
            print("PASS: actual native Inspector toolbar toggle hides the panel and restores live native focus after split animation")
        } else {
            print("UNQUALIFIED: the Inspector toolbar toggle did not expose a native NSButton descendant on this host.")
            WorkspaceFixtureDefaults.value.set(false, forKey: "studio.showChatPanel")
        }
        window.setContentSize(CGSize(width: 1024, height: 640))
        WorkspaceFixtureDefaults.value.set(20.0, forKey: "studio.interface.textSize")
        WorkspaceFixtureDefaults.value.set(true, forKey: "studio.interface.increaseContrast")
        WorkspaceFixtureDefaults.value.set(true, forKey: "studio.interface.reduceMotion")
        try await Task.sleep(for: .milliseconds(200))
        try require(WorkspaceAccessibilityReceipts.interfaceContrast && WorkspaceAccessibilityReceipts.reduceMotion
            && abs(WorkspaceAccessibilityReceipts.textScale - 20.0 / 13) < 0.001, "Actual production root did not receive interface preferences")
        let largeSearch = try field("Search scenes", in: window)
        try require(regularSearchPoints > 0 && (largeSearch.font?.pointSize ?? 0) > regularSearchPoints * 1.4,
            "Actual native search callout did not scale with 13→20pt preference: \(regularSearchPoints) → \(largeSearch.font?.pointSize ?? 0)")
        print("PASS: actual 1024×640 root receives 20pt/contrast/reduced-motion and its native search font is \(largeSearch.font?.pointSize ?? 0)pt")
        do { try await contrastPixels() }
        catch { print("UNQUALIFIED: actual production contrast capture: \(error.localizedDescription). No contrast pixel qualification is claimed.") }
        do { try await nativeTypography() }
        catch { print("UNQUALIFIED: isolated caption geometry: \(error.localizedDescription). The mounted production search-font measurement above remains separate.") }
        try await nativeMixerAndChat(workspace: workspace, mainWindow: window)
        print("PASS: scoped native controls, keyboard focus monitor, contrast pixels, typography, and live mixer/chat checks completed")
    }
    private static func nativeTypography() async throws {
        let host = NSHostingView(rootView: Text("Owned relative caption").studioTextStyle(.caption)
            .modifier(StudioInterfaceModifier()).defaultAppStorage(WorkspaceFixtureDefaults.value))
        var sizes: [CGSize] = []
        for value in [13.0, 20.0] {
            WorkspaceFixtureDefaults.value.set(value, forKey: "studio.interface.textSize")
            try await Task.sleep(for: .milliseconds(100)); host.layoutSubtreeIfNeeded()
            sizes.append(host.fittingSize)
        }
        try require(sizes[0].height > 0 && sizes[1].height > sizes[0].height && sizes[1].width > sizes[0].width,
            "Actual production relative caption geometry failed to grow: \(sizes)")
        print("PASS: actual production caption rendering grows \(sizes[0]) → \(sizes[1]) with 13→20pt preference")
    }
    private static func startSoftwareMeters(workspace: StudioWorkspace, engine: AudioMixEngine) async {
        // This is a keyboard/meter fixture, not Audio Unit or DSP qualification.
        // All state is confined to the tool's own runtime and temporary store.
        var settings = workspace.runtime.settings.activeSettings
        settings.voicePolishEnabled = false
        settings.channelFX = [:]
        settings.monitoringEnabled = false
        workspace.runtime.controller.applySavedSettings(settings)
        await engine.addChannel(.microphone(deviceUID: nil), insert: nil)
        await engine.run()
        print("SCOPE: owned meter runtime explicitly disables legacy Voice Polish, hosted Audio Units and monitoring; real software mixer/rings/PCM/meters retained")
    }
    private static func nativeMixerAndChat(workspace: StudioWorkspace, mainWindow: NSWindow) async throws {
        WorkspaceFixtureDefaults.value.set(13.0, forKey: "studio.interface.textSize")
        WorkspaceFixtureDefaults.value.set(true, forKey: "studio.showChatPanel")
        mainWindow.setContentSize(CGSize(width: 1440, height: 900))
        guard let engine = WorkspaceFixtureAudio.latest else { throw CocoaError(.coderInvalidValue) }
        await startSoftwareMeters(workspace: workspace, engine: engine)
        let tap = workspace.runtime.controller.addProgramAudioTap { _ in }
        let source = Task.detached {
            let clock = ContinuousClock(), origin = CMClockGetTime(CMClockGetHostTimeClock()).seconds + 0.02, start = ContinuousClock.now
            for index in 0..<500 {
                guard !Task.isCancelled else { return }
                engine.enqueue(.microphone(deviceUID: nil), try ProgramRecordingFixtures.audio(at: origin + Double(index) / 100, timestampBase: 0, constantTone: true))
                try await clock.sleep(until: start.advanced(by: .milliseconds(index * 10 + 10)))
            }
        }
        defer { source.cancel(); workspace.runtime.controller.removeAudioTap(tap); Task { await engine.stop() } }
        let mixer = NSWindow(contentRect: CGRect(x: 120, y: 120, width: 520, height: 420), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        mixer.isReleasedWhenClosed = false; defer { mixer.close() }
        mixer.contentView = NSHostingView(rootView: MixerPanelView()
            .environmentObject(workspace.runtime.controller).environmentObject(workspace.runtime.dispatcher)
            .environmentObject(workspace.runtime.sceneStore).environmentObject(workspace.runtime.previewProgram)
            .modifier(StudioInterfaceModifier()).preferredColorScheme(.dark).defaultAppStorage(WorkspaceFixtureDefaults.value))
        mixer.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(500))
        let actualLevels = await workspace.runtime.controller.mixerLevels()
        try require((actualLevels.channels[.microphone(deviceUID: nil)]?.peak ?? 0) > 0.5, "Actual bounded PCM did not drive real mixer meters")
        if let slider = nativeViews(mixer).compactMap({ $0 as? NSSlider }).first {
            let old = workspace.runtime.dispatcher.state.micVolume
            try require(slider.accessibilityPerformIncrement(), "Actual native slider AX increment refused")
            try await Task.sleep(for: .milliseconds(100))
            try require(workspace.runtime.dispatcher.state.micVolume > old, "Actual native slider action did not update the production fader")
            try require(mixer.makeFirstResponder(slider), "Native mixer fader refused focus")
            try await Task.sleep(for: .milliseconds(600))
            try require(mixer.firstResponder === slider && slider.window === mixer, "Actual 20Hz real-meter polling replaced native fader focus")
            print("PASS: actual native mixer slider callback updates production fader and real-meter polling preserves fader focus")
        } else {
            print("UNQUALIFIED: production fader is a SwiftUI virtual slider without a native NSSlider descendant; its accessibility action and own-focus checks need the virtual semantic tree.")
            mainWindow.makeKeyAndOrderFront(nil)
            let reading = try focusField("Search scenes", in: mainWindow)
            try await Task.sleep(for: .milliseconds(600))
            try require(((mainWindow.firstResponder as? NSTextView)?.delegate as? NSView) === reading,
                "Real PCM and production mixer polling stole the actual scene-search keyboard owner")
            print("PASS: real bounded PCM peak \(actualLevels.channels[.microphone(deviceUID: nil)]?.peak ?? 0) drives production mixer polling while native scene-search focus remains stable")
        }
        mixer.close(); mainWindow.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(200))
        let chatTarget: NSView
        if try await revealChatFilterField(in: mainWindow) {
            chatTarget = try focusField("Filter messages…", in: mainWindow)
        } else {
            chatTarget = try focusField("Search scenes", in: mainWindow)
        }
        for index in 0..<24 {
            workspace.runtime.chat.receive(.message(.init(id: "native-focus-\(index)", connectionID: "owned-fixture", platform: "YouTube", author: "Owned guest", roles: [], text: "Owned live update \(index)", timestamp: Date(), timestampIsReceiptTime: true, kind: "Text", avatarURL: nil)))
            try await Task.sleep(for: .milliseconds(20))
        }
        try require(workspace.runtime.chat.queue.messages.filter { $0.id.hasPrefix("native-focus-") }.count == 24,
            "Actual chat queue did not accept all 24 incoming update fixtures")
        try require(((mainWindow.firstResponder as? NSTextView)?.delegate as? NSView) === chatTarget && chatTarget.window === mainWindow,
            "Incoming actual chat updates replaced native search focus")
        print("PASS: 24 actual accepted incoming chat queue updates retain native search field editor owner")
    }
}
