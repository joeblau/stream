#!/usr/bin/env python3
"""Owned offscreen sizing/scroll proof; never constructs the studio runtime.

Only the shipping toolbar transport controls and inspector tab bar are extracted
from MainWindowView.swift. Owner types are memory-only boundary stubs; all
actions are inert. The real StudioAccessibility, StudioControlRow and
StudioGlass sources are compiled. No visible windows, input injection, media,
documents or permissions are used. This is a layout proof, not native
VoiceOver/focus/contrast qualification.
"""
import argparse
import datetime
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import time
import uuid


HEADER = r'''
import AppKit
import SwiftUI

enum FixtureRecordingState: Equatable {
    case idle, recording, paused, stopping
    var isActive: Bool { self == .recording || self == .paused }
}
enum FixtureStream: Equatable {
    case idle, failed(String), connecting, live, reconnecting(String), stopping
    var isLive: Bool { self == .live }
}
struct FixtureState {
    var stream = FixtureStream.idle
}
enum FixtureCommand {
    case startRecording, stopRecording, startStream, stopStream
}
struct FixtureDispatcher {
    var state = FixtureState()
    func execute(_ command: FixtureCommand) {}
    func canExecute(_ command: FixtureCommand) -> Bool { true }
}
struct FixtureRecorder {
    var canStop = false
    var state = FixtureRecordingState.idle
}
struct FixtureController {
    var isRehearsing = false
}

struct FixtureControlsView: View {
    enum Mode {
        case inspectorTabs
        case transport(stream: FixtureStream, rehearsing: Bool)
    }
    let mode: Mode
    private let dispatcher: FixtureDispatcher
    private let recorder = FixtureRecorder()
    private let controller: FixtureController
    private var reduceMotion = true
    @State private var inspectorTab = InspectorTab.chat
    @Namespace private var inspectorTabSelection
    @FocusState private var focusedInspectorTab: InspectorTab?
    @FocusState private var goLiveFocused: Bool

    init(mode: Mode) {
        self.mode = mode
        switch mode {
        case .inspectorTabs:
            self.dispatcher = FixtureDispatcher()
            self.controller = FixtureController()
        case .transport(let stream, let rehearsing):
            self.dispatcher = FixtureDispatcher(state: FixtureState(stream: stream))
            self.controller = FixtureController(isRehearsing: rehearsing)
        }
    }

    private func performStudioCommand(_ command: FixtureCommand) {}

    var body: some View {
        switch mode {
        case .inspectorTabs:
            inspectorTabBar
        case .transport:
            transportControls
        }
    }
'''

MAIN = r'''

@main struct ControlRowLayoutProof {
    static func emit(_ fields: [String: Any]) {
        var fields = fields
        fields["uptimeSeconds"] = ProcessInfo.processInfo.systemUptime
        let data = try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        FileHandle.standardOutput.write(data + Data([10]))
    }
    static func line(_ text: String) {
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }
    @MainActor static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let notices = ControlRowNoticeObserver()
        NotificationCenter.default.addObserver(notices, selector: #selector(ControlRowNoticeObserver.changed(_:)),
            name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(notices, selector: #selector(ControlRowNoticeObserver.changed(_:)),
            name: NSApplication.didFinishLaunchingNotification, object: nil)
        defer { NotificationCenter.default.removeObserver(notices) }
        emit(["event": "host", "os": ProcessInfo.processInfo.operatingSystemVersionString,
              "applicationRunning": NSApp.isRunning, "activationPolicy": NSApp.activationPolicy().rawValue,
              "preferredStyle": NSScroller.preferredScrollerStyle.rawValue])
        func require(_ condition: Bool, _ message: String) throws {
            if !condition {
                emit(["event": "assertionFailure", "message": message])
                throw NSError(domain: "StudioControlRows", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
            }
        }
        func settle(_ window: NSWindow, _ hosting: NSViewController) {
            window.layoutIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            hosting.view.layoutSubtreeIfNeeded()
        }
        func scrolls(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap { scrolls($0) }
        }
        func controls(_ view: NSView) -> [NSControl] {
            if view is NSScroller { return [] }
            return ((view as? NSControl).map { [$0] } ?? []) + view.subviews.flatMap { controls($0) }
        }

        var caseCount = 0

        // 1. 4-tab Inspector bar (Chat/Video/Audio/Library) in StudioControlRow
        // at 250pt inspector minimum width and 420pt wide width across 11...20pt.
        for value in 11...20 {
            let points = Double(value)
            let kind = "inspectorTabs"
            for style in [NSScroller.Style.overlay, .legacy] {
                caseCount += 1
                emit(["event": "caseBegin", "kind": kind, "textPoints": value, "requestedStyle": style.rawValue])
                let root = FixtureControlsView(mode: .inspectorTabs)
                    .font(.system(size: points))
                    .environment(\.studioTextScale, points / 13)
                    .environment(\.dynamicTypeSize, points >= 18 ? .accessibility1 : points >= 16 ? .xxxLarge : points >= 14 ? .xLarge : .large)
                let hosting = NSHostingController(rootView: root)
                let narrow = hosting.sizeThatFits(in: CGSize(width: 250, height: 640))
                let wide = hosting.sizeThatFits(in: CGSize(width: 420, height: 640))
                try require(narrow.width <= 250.5, "\(kind) at \(points) points exceeds 250-point inspector minimum: \(narrow)")
                try require(narrow.height <= wide.height + 0.5, "\(kind) wraps tabs vertically at \(points) points: narrow \(narrow) vs wide \(wide)")
                let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 250, height: narrow.height),
                                      styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                hosting.sizingOptions = []
                window.contentViewController = hosting
                window.setContentSize(CGSize(width: 250, height: narrow.height))
                hosting.view.frame = CGRect(origin: .zero, size: CGSize(width: 250, height: narrow.height))
                settle(window, hosting)
                let views = scrolls(hosting.view)
                try require(views.count == 1, "Expected one native scroll container for \(kind), found \(views.count)")
                let scroll = views[0]
                guard let document = scroll.documentView else { throw CocoaError(.coderInvalidValue) }
                func observe(_ phase: String) {
                    let current = scrolls(hosting.view)
                    emit(["event": "layout", "phase": phase, "kind": kind, "textPoints": value,
                          "requestedStyle": style.rawValue, "actualStyle": scroll.scrollerStyle.rawValue,
                          "preferredStyle": NSScroller.preferredScrollerStyle.rawValue,
                          "applicationRunning": NSApp.isRunning,
                          "capturedScrollStillInHierarchy": current.contains { $0 === scroll },
                          "capturedDocumentStillInstalled": scroll.documentView === document,
                          "narrow": NSStringFromSize(narrow), "wide": NSStringFromSize(wide),
                          "scrollFrame": NSStringFromRect(scroll.frame), "hostBounds": NSStringFromRect(hosting.view.bounds),
                          "documentFrame": NSStringFromRect(document.frame), "visibleRect": NSStringFromRect(scroll.documentVisibleRect),
                          "windowVisible": window.isVisible, "windowKey": window.isKeyWindow])
                }
                observe("beforeStyleAssignment")
                scroll.scrollerStyle = style
                settle(window, hosting)
                let measured = hosting.sizeThatFits(in: CGSize(width: 250, height: 640))
                emit(["event": "measurement", "kind": kind, "textPoints": value,
                      "requestedStyle": style.rawValue, "measured": NSStringFromSize(measured)])
                window.setContentSize(CGSize(width: 250, height: measured.height))
                hosting.view.frame = CGRect(origin: .zero, size: CGSize(width: 250, height: measured.height))
                settle(window, hosting)
                observe("afterStyleLayout")
                try require(scroll.scrollerStyle == style, "The owned native style must remain selected")
                try require(!window.isVisible && !window.isKeyWindow, "Owned proof window must stay hidden and inactive")
                try require(abs(scroll.documentVisibleRect.width - 230) < 1.0,
                            "Actual native inspector viewport must fit 250pt inspector minus padding: \(scroll.documentVisibleRect)")
                try require(scroll.frame.minY >= -0.5 && scroll.frame.maxY <= hosting.view.bounds.height + 0.5,
                            "Reported intrinsic height must contain native scroll view: \(kind) style=\(style.rawValue) measured=\(measured) scroll=\(scroll.frame) host=\(hosting.view.bounds)")
                try require(document.frame.height > 0 && scroll.documentVisibleRect.height + 0.5 >= document.frame.height,
                            "Reported intrinsic height must expose full tab bar height, including classic scrollbar space: \(kind) measured=\(measured) document=\(document.frame) visible=\(scroll.documentVisibleRect)")
                try require(document.frame.width >= 229.5, "Overflow inspector tabs were clipped instead of retained: \(document.frame)")
                let contentWidth = document.frame.width
                scroll.contentView.scroll(to: CGPoint(x: max(0, contentWidth - scroll.contentView.bounds.width), y: 0))
                scroll.reflectScrolledClipView(scroll.contentView)
                observe("afterTrailingScroll")
                try require(abs(scroll.documentVisibleRect.maxX - contentWidth) < 0.5,
                            "Native scrolling must reach trailing Library tab: visible=\(scroll.documentVisibleRect) contentWidth=\(contentWidth)")
                window.setContentSize(CGSize(width: 420, height: measured.height))
                hosting.view.frame = CGRect(origin: .zero, size: CGSize(width: 420, height: measured.height))
                settle(window, hosting)
                observe("afterWideLayout")
                try require(abs(scroll.documentVisibleRect.width - 400) < 1.0 && document.frame.width >= 399.5,
                            "Wide inspector tab row must fill viewport: visible=\(scroll.documentVisibleRect) document=\(document.frame)")
                line("PASS row=\(kind) textPoints=\(value) scroller=\(style == .legacy ? "legacy" : "overlay") minimumInspectorWidth=250 reportedHeight=\(measured.height) contentHeight=\(document.frame.height) retainedContentWidth=\(contentWidth) nativeScrollReachedTrailingEdge=true wideViewport=\(scroll.documentVisibleRect.width)")
            }
        }

        // 2. Window toolbar transport controls (Go Live / End Stream / Record /
        // status badges) across 11...20pt text for compact 1024x640 budget.
        let transportStates: [(String, FixtureStream, Bool)] = [
            ("transport-idle", .idle, false),
            ("transport-live", .live, false),
            ("transport-rehearsing", .idle, true),
        ]
        for value in 11...20 {
            let points = Double(value)
            for (kind, stream, rehearsing) in transportStates {
                caseCount += 1
                emit(["event": "caseBegin", "kind": kind, "textPoints": value])
                let root = FixtureControlsView(mode: .transport(stream: stream, rehearsing: rehearsing))
                    .font(.system(size: points))
                    .environment(\.studioTextScale, points / 13)
                    .environment(\.dynamicTypeSize, points >= 18 ? .accessibility1 : points >= 16 ? .xxxLarge : points >= 14 ? .xLarge : .large)
                let hosting = NSHostingController(rootView: root)
                // In a 1024x640 compact window with both sidebars collapsed or
                // open, the toolbar transport item sits in the center between
                // sidebar and inspector toggle buttons (center column min 480pt,
                // compact toolbar allowance up to 640pt with status badges).
                let maxWidth: CGFloat = rehearsing ? 640.0 : 480.0
                let narrow = hosting.sizeThatFits(in: CGSize(width: maxWidth, height: 640))
                let wide = hosting.sizeThatFits(in: CGSize(width: 1024, height: 640))
                try require(narrow.width > 0 && narrow.width <= maxWidth + 0.5,
                            "\(kind) at \(points) points exceeds compact toolbar budget \(maxWidth): \(narrow)")
                try require(narrow.height > 0 && narrow.height <= wide.height + 0.5,
                            "\(kind) wraps toolbar controls vertically at \(points) points: narrow \(narrow) vs wide \(wide)")
                let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: narrow.width, height: narrow.height),
                                      styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                hosting.sizingOptions = []
                window.contentViewController = hosting
                window.setContentSize(narrow)
                hosting.view.frame = CGRect(origin: .zero, size: narrow)
                settle(window, hosting)
                try require(!window.isVisible && !window.isKeyWindow, "Owned transport window must stay hidden and inactive")
                let native = controls(hosting.view)
                let switches = native.filter { $0 is NSSwitch }
                try require(switches.count == 1, "Expected one native Record NSSwitch in \(kind), found \(switches.count)")
                for control in native {
                    let rect = control.convert(control.bounds, to: hosting.view)
                    try require(control.window === window && !control.isHiddenOrHasHiddenAncestor,
                                "Mounted transport control became hidden in \(kind): \(type(of: control))")
                    try require(rect.minX >= -0.5 && rect.maxX <= hosting.view.bounds.width + 0.5
                                && rect.minY >= -0.5 && rect.maxY <= hosting.view.bounds.height + 0.5,
                                "Transport control clipped outside bounds in \(kind): \(rect) vs \(hosting.view.bounds)")
                }
                line("PASS row=\(kind) textPoints=\(value) width=\(narrow.width) height=\(narrow.height) switches=\(switches.count) nativeControls=\(native.count)")
            }
        }

        line("PASS: \(caseCount) owned offscreen inspector-tab and toolbar-transport cases at configured 11...20-point text; real StudioControlRow/StudioAccessibility/StudioGlass styles, exact intrinsic height/native scrolling, no runtime/devices/global input/AX claim")
    }
}

@MainActor final class ControlRowNoticeObserver: NSObject {
    @objc func changed(_ notification: Notification) {
        ControlRowLayoutProof.emit(["event": "notification", "name": notification.name.rawValue,
                                   "preferredStyle": NSScroller.preferredScrollerStyle.rawValue,
                                   "applicationRunning": NSApp.isRunning])
    }
}
'''


def block_source(source, marker, prefix=""):
    start = source.index(marker)
    opening = source.index("{", start)
    depth = 1
    end = opening + 1
    while depth:
        if source[end] == "{":
            depth += 1
        elif source[end] == "}":
            depth -= 1
        end += 1
    return prefix + source[start:end]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--main-window-source", type=Path,
                        help="Alternate row source for exact before/fix comparison.")
    parser.add_argument("--artifact-dir", type=Path,
                        help="Owned durable output; defaults to a unique build directory.")
    args = parser.parse_args()
    apple = Path(__file__).resolve().parents[1]
    source = (args.main_window_source or apple / "StreamMac/MainWindowView.swift").read_text()
    extracted = [
        block_source(source, "    private enum InspectorTab: String, CaseIterable {"),
        block_source(source, "    private var transportControls: some View {"),
        block_source(source, "    private var recordButton: some View {"),
        block_source(source, "    private var inspectorTabBar: some View {"),
        block_source(source, "    private var streamStatusBadge: some View {", prefix="    @ViewBuilder\n"),
        block_source(source, "    private func badge(_ text: String, color: Color) -> some View {"),
        block_source(source, "    private var goLiveButton: some View {", prefix="    @ViewBuilder\n"),
    ]
    rows = "\n\n".join(extracted)
    folder = args.artifact_dir or apple / "build/studio-control-rows-validation/artifacts" / ("invocation-" + str(uuid.uuid4()))
    folder.mkdir(parents=True, exist_ok=False)
    fixture = folder / "OwnedControlRows.swift"
    fixture.write_text(HEADER + rows + "\n}\n" + MAIN)
    executable = folder / "ControlRows"
    inputs = [apple / "StreamMac/StudioAccessibility.swift",
              apple / "StreamMac/StudioControlRow.swift",
              apple / "StreamMac/StudioGlass.swift",
              args.main_window_source or apple / "StreamMac/MainWindowView.swift",
              Path(__file__).resolve()]
    metadata = {"startedAt": datetime.datetime.now(datetime.timezone.utc).isoformat(),
                "scope": "Offscreen component layout only; no runtime, visible/key window, input, AX, media or settings changes.",
                "sourceSHA256": {}, "stages": []}
    for index, path in enumerate(inputs):
        data = path.read_bytes()
        metadata["sourceSHA256"][str(path)] = hashlib.sha256(data).hexdigest()
        (folder / (str(index) + "-" + path.name)).write_bytes(data)
    metadata["generatedSourceSHA256"] = hashlib.sha256(fixture.read_bytes()).hexdigest()

    def persist():
        events = []
        runtime_log = folder / "runtime.log"
        if runtime_log.exists():
            for line in runtime_log.read_text(errors="replace").splitlines():
                try:
                    value = json.loads(line)
                    if isinstance(value, dict) and "event" in value:
                        events.append(value)
                except json.JSONDecodeError:
                    pass
        failed = any(stage.get("timedOut") or stage.get("exitCode", 0) != 0 for stage in metadata["stages"])
        phase = {"failed": failed, "lastEvent": events[-1] if events else None,
                 "lastCase": next((event for event in reversed(events) if event["event"] == "caseBegin"), None),
                 "lastLayout": next((event for event in reversed(events) if event["event"] == "layout"), None),
                 "assertion": next((event for event in reversed(events) if event["event"] == "assertionFailure"), None)}
        (folder / "failed-phase.json").write_text(json.dumps(phase, indent=2) + "\n")
        metadata["artifacts"] = {path.name: {"bytes": path.stat().st_size,
                                "sha256": hashlib.sha256(path.read_bytes()).hexdigest()}
                                 for path in folder.iterdir() if path.is_file() and path.name != "result.json"}
        (folder / "result.json").write_text(json.dumps(metadata, indent=2) + "\n")

    def run(stage, command, timeout):
        record = {"stage": stage, "command": command, "timeoutSeconds": timeout}
        metadata["stages"].append(record)
        persist()
        started = time.monotonic()
        try:
            with (folder / (stage + ".log")).open("wb", buffering=0) as output:
                result = subprocess.run(command, stdout=output, stderr=subprocess.STDOUT, timeout=timeout)
                record["exitCode"] = result.returncode
                result.check_returncode()
        except subprocess.TimeoutExpired:
            record["timedOut"] = True
            raise
        finally:
            record["seconds"] = time.monotonic() - started
            persist()
            sys.stdout.buffer.write((folder / (stage + ".log")).read_bytes())
            sys.stdout.buffer.flush()

    print("Owned control-row artifacts: " + str(folder), flush=True)
    try:
        run("compile", ["xcrun", "swiftc", "-swift-version", "6",
                        "-strict-concurrency=complete", "-j2", "-parse-as-library",
                        str(apple / "StreamMac/StudioAccessibility.swift"),
                        str(apple / "StreamMac/StudioControlRow.swift"),
                        str(apple / "StreamMac/StudioGlass.swift"),
                        str(fixture), "-o", str(executable)], 60)
        run("runtime", [str(executable)], 90)
    finally:
        metadata["finishedAt"] = datetime.datetime.now(datetime.timezone.utc).isoformat()
        metadata["sourceInputsUnchanged"] = all(hashlib.sha256(Path(path).read_bytes()).hexdigest() == value
                                                 for path, value in metadata["sourceSHA256"].items())
        persist()


if __name__ == "__main__":
    main()
