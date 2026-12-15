import AppKit
import AVKit
import SwiftUI
import UniformTypeIdentifiers

/// The files of one recording session: its segments and isolated tracks.
private struct RecordingSessionGroup: Identifiable {
    let id: String
    let entries: [RecordingLibraryEntry]

    var title: String {
        guard let started = entries.first?.startedAt, started > .distantPast else { return "Unknown Date" }
        return started.formatted(date: .abbreviated, time: .shortened)
    }
}

/// The inspector's Library tab: the recordings folder as a list of sessions,
/// and one recording's playback and handoff actions on a pushed page.
/// Playback and every handoff are deliberate local controls, never a second
/// required production window.
struct RecordingLibraryView: View {
    @ObservedObject var recorder: RecordingController
    let addMarker: (String) -> Void
    @StateObject private var model = RecordingLibraryModel()
    @State private var selected: URL?
    @State private var player: AVPlayer?
    @State private var markerTitle = ""
    @State private var clipStart = 0.0
    @State private var clipEnd = 0.0
    @State private var accessError: String?
    @Environment(\.studioReduceMotion) private var reduceMotion

    private var groups: [RecordingSessionGroup] {
        Dictionary(grouping: model.entries, by: \.sessionID)
            .map { RecordingSessionGroup(id: $0.key, entries: $0.value.sorted { $0.segmentIndex < $1.segmentIndex }) }
            .sorted { ($0.entries.first?.startedAt ?? .distantPast) > ($1.entries.first?.startedAt ?? .distantPast) }
    }
    private var selectedEntry: RecordingLibraryEntry? { model.entries.first { $0.url == selected } }
    private var problem: String? { accessError ?? model.error }

    var body: some View {
        VStack(spacing: 0) {
            if recorder.state == .recording || recorder.state == .paused {
                markerBar
            }
            // The recording's page arrives from the trailing edge and leaves
            // the same way, like a pushed page. With Reduce Motion the two
            // pages swap in place.
            ZStack {
                if let entry = selectedEntry {
                    detail(entry)
                        .transition(reduceMotion ? .identity : .move(edge: .trailing))
                } else {
                    browser
                        .transition(reduceMotion ? .identity : .move(edge: .leading))
                }
            }
            .clipped()
        }
        .task(id: recorder.context) { await reload() }
        .onChange(of: selected) { _, _ in selectRecording() }
        .onDisappear { player?.pause() }
    }

    // MARK: Marker

    private var markerBar: some View {
        HStack(spacing: 8) {
            TextField("Marker Title", text: $markerTitle)
                .textFieldStyle(.plain)
                .studioGlassField()
                .onSubmit { createMarker() }
                .accessibilityLabel("Chapter marker title")
            Button("Add Marker", systemImage: "bookmark") { createMarker() }
                .labelStyle(.iconOnly)
                .studioGlassAction(prominent: true)
                .help("Add a chapter marker to the recording in progress")
        }
        .padding(.horizontal, StudioChromeMetrics.sectionInset)
        .padding(.bottom, 10)
    }

    // MARK: Browser

    private var browser: some View {
        VStack(spacing: 0) {
            Group {
                if model.entries.isEmpty {
                    placeholder
                } else {
                    InspectorForm {
                        if let problem {
                            InspectorSection { SettingsNotice(problem) }
                        }
                        ForEach(groups) { group in
                            InspectorSection(group.title, systemImage: "film.stack") {
                                ForEach(group.entries) { entry in
                                    Button { show(entry.url) } label: { RecordingLibraryRow(entry: entry) }
                                        .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            folderBar
        }
    }

    @ViewBuilder private var placeholder: some View {
        if model.loading {
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel("Loading recordings")
        } else if let problem {
            StudioEmptyState(title: "Recordings Unavailable", systemImage: "folder.badge.questionmark",
                             detail: problem) {
                Button("Choose Folder…") {
                    recorder.chooseFolder()
                    Task { await reload() }
                }
                .studioGlassAction(prominent: true)
                if !recorder.usesDefaultFolder {
                    Button("Use Default Folder") {
                        recorder.useDefaultFolder()
                        Task { await reload() }
                    }
                    .studioGlassAction()
                }
            }
            .disabled(recorder.state.isActive)
        } else {
            StudioEmptyState(title: "No Recordings", systemImage: "film.stack",
                             detail: "Finished recordings appear here.") {}
        }
    }

    /// Where the library is looking, and a way to look again.
    private var folderBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder.fill")
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            Text(recorder.folderDisplayName)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(.studioSecondary)
                .help(recorder.folderLabel)
                .accessibilityLabel("Recordings folder: \(recorder.folderLabel)")
            Spacer(minLength: 8)
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await reload() } }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .disabled(model.loading)
                .help("Refresh the list")
        }
        .studioTextStyle(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background { StudioGlassBackdrop(shape: Capsule()) }
        .padding(StudioChromeMetrics.sectionInset)
    }

    // MARK: Recording page

    private func detail(_ entry: RecordingLibraryEntry) -> some View {
        VStack(spacing: 0) {
            HStack {
                Button { show(nil) } label: {
                    Label("Recordings", systemImage: "chevron.backward")
                }
                .studioGlassAction()
                .accessibilityLabel("Back to All Recordings")
                Spacer()
            }
            .padding(.horizontal, StudioChromeMetrics.sectionInset)
            .padding(.bottom, 8)
            InspectorForm {
                InspectorSection {
                    VStack(alignment: .leading, spacing: 10) {
                        if let player {
                            if entry.hasVideo {
                                RecordingPlayerView(player: player)
                                    .aspectRatio(16 / 9, contentMode: .fit)
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            } else {
                                RecordingPlayerView(player: player)
                                    .frame(height: 44)
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.displayTitle)
                                .studioTextStyle(.headline, weight: .semibold)
                                .lineLimit(2)
                            if entry.startedAt > .distantPast {
                                Text(entry.startedAt.formatted(date: .abbreviated, time: .shortened))
                                    .studioTextStyle(.callout)
                                    .foregroundStyle(.studioSecondary)
                            }
                        }
                        HStack(spacing: 8) {
                            Button { NSWorkspace.shared.activateFileViewerSelecting([entry.url]) } label: {
                                RecordingActionTile(title: "Finder", systemImage: "folder")
                            }
                            .accessibilityLabel("Show in Finder")
                            .help("Show in Finder")
                            Button { openInEditor(entry) } label: {
                                RecordingActionTile(title: "Open With", systemImage: "arrow.up.forward.app")
                            }
                            .disabled(!entry.canExport)
                            .accessibilityLabel("Open With…")
                            .help("Open in an editor or player you choose")
                            ShareLink(item: entry.url) {
                                RecordingActionTile(title: "Share", systemImage: "square.and.arrow.up")
                            }
                            .disabled(!entry.canExport)
                            .help("Share this recording")
                        }
                        .buttonStyle(.plain)
                    }
                    if let error = entry.error {
                        SettingsNotice(error)
                    }
                }

                InspectorSection("Details", systemImage: "info.circle",
                                 footer: entry.manifestSummary.isEmpty ? nil : entry.manifestSummary) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("File")
                        Text(entry.url.lastPathComponent)
                            .studioTextStyle(.callout)
                            .foregroundStyle(.studioSecondary)
                            .textSelection(.enabled)
                    }
                    SettingsValueRow("Status", value: entry.statusTitle)
                    SettingsValueRow("Duration", value: String(format: "%.2f s", entry.duration), monospacedDigits: true)
                    SettingsValueRow("Size", value: entry.sizeText, monospacedDigits: true)
                    SettingsValueRow("Tracks", value: entry.tracks.isEmpty
                        ? "None Readable" : entry.tracks.joined(separator: "\n"))
                }

                InspectorSection("Clip", systemImage: "scissors",
                                 footer: "Exports the part between Start and End, in seconds, as a new file.") {
                    LabeledContent("Start") {
                        TextField("Start", value: $clipStart, format: .number).labelsHidden()
                    }
                    LabeledContent("End") {
                        TextField("End", value: $clipEnd, format: .number).labelsHidden()
                    }
                    HStack {
                        Spacer()
                        Button(model.exporting ? "Exporting…" : "Export Clip…") { saveClip(entry) }
                            .studioGlassAction(prominent: true)
                            .disabled(model.exporting)
                    }
                }
                .disabled(!entry.canExport)

                if !entry.markers.isEmpty {
                    InspectorSection("Markers", systemImage: "bookmark") {
                        ForEach(entry.markers) { marker in
                            Button {
                                player?.seek(to: CMTime(seconds: marker.seconds, preferredTimescale: 600))
                            } label: {
                                HStack(spacing: 8) {
                                    Text(marker.title.isEmpty ? "Marker" : marker.title)
                                        .lineLimit(2)
                                    Spacer(minLength: 8)
                                    Text(String(format: "%.3f s", marker.seconds))
                                        .monospacedDigit()
                                        .foregroundStyle(.studioSecondary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Jump to this marker")
                        }
                        HStack {
                            Spacer()
                            Menu("Export Markers") {
                                ForEach(RecordingMarkerFormat.allCases, id: \.self) { format in
                                    Button(format.title) { saveMarkers(entry, format: format) }
                                }
                            }
                            .menuStyle(.button)
                            .studioGlassAction()
                            .fixedSize()
                        }
                    }
                }

                if let archive = entry.chatURL {
                    InspectorSection("Chat Archive", systemImage: "bubble.left.and.bubble.right") {
                        if let summary = entry.chatSummary {
                            SettingsValueRow("Events", value: "\(summary.records)", monospacedDigits: true)
                            SettingsValueRow("Status", value: summary.status.capitalized)
                            if let warning = summary.warning { SettingsNotice(warning) }
                        } else {
                            SettingsNotice("Interrupted archive. Its valid part can still be exported.", kind: .info)
                        }
                        HStack(spacing: 8) {
                            Spacer()
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([archive]) }
                                .accessibilityLabel("Show Chat Archive in Finder")
                            Menu("Export") {
                                ForEach(RecordingChatFormat.allCases, id: \.self) { format in
                                    Button(format.title) { saveChat(entry, format: format) }
                                }
                            }
                            .menuStyle(.button)
                            .fixedSize()
                            .disabled(entry.status == "recording" || model.exporting)
                            .accessibilityLabel("Export Chat")
                        }
                        .controlSize(.small)
                        .studioGlassAction()
                        HStack {
                            Spacer()
                            Button("Move to Trash", role: .destructive) { model.removeChat(entry) }
                                .studioGlassAction()
                                .controlSize(.small)
                                .disabled(entry.status == "recording")
                                .accessibilityLabel("Move Chat Archive to Trash")
                        }
                    }
                }
            }
        }
    }

    // MARK: Actions

    /// Opens a recording's page, or returns to the list with `nil`.
    private func show(_ url: URL?) {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.28, extraBounce: 0)) { selected = url }
    }

    private func createMarker() { addMarker(markerTitle); markerTitle = "" }

    private func selectRecording() {
        player?.pause(); player = nil
        guard let entry = selectedEntry else { return }
        if entry.canExport { player = AVPlayer(url: entry.url) }
        clipStart = 0; clipEnd = entry.duration
    }

    private func reload() async {
        player?.pause(); player = nil
        do {
            accessError = nil
            let access = try recorder.libraryAccess()
            await model.refresh(access: access, activeURLs: recorder.activeOutputURLs)
            selectRecording()
        } catch { accessError = error.localizedDescription }
    }

    private func saveMarkers(_ entry: RecordingLibraryEntry, format: RecordingMarkerFormat) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = entry.url.deletingPathExtension().lastPathComponent + "-markers." + format.rawValue
        panel.allowedContentTypes = [format == .json ? .json : format == .csv ? .commaSeparatedText : .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.exportMarkers(entry, format: format, to: url)
    }

    private func saveChat(_ entry: RecordingLibraryEntry, format: RecordingChatFormat) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = entry.url.deletingPathExtension().lastPathComponent + "-chat." + format.rawValue
        panel.allowedContentTypes = [format == .json ? .json : format == .csv ? .commaSeparatedText : .plainText]
        guard panel.runModal() == .OK, let output = panel.url else { return }
        Task { await model.exportChat(entry, format: format, to: output) }
    }

    private func saveClip(_ entry: RecordingLibraryEntry) {
        let panel = NSSavePanel()
        let audioOnly = !entry.hasVideo
        panel.nameFieldStringValue = entry.url.deletingPathExtension().lastPathComponent + (audioOnly ? "-clip.m4a" : "-clip.mp4")
        panel.allowedContentTypes = audioOnly ? [.mpeg4Audio] : [.mpeg4Movie, .quickTimeMovie]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await model.exportClip(entry, from: clipStart, to: clipEnd, output: url) }
    }

    private func openInEditor(_ entry: RecordingLibraryEntry) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.prompt = "Open Recording"
        panel.message = "Choose the editor or player to open this recording."
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        guard panel.runModal() == .OK, let app = panel.url else { return }
        NSWorkspace.shared.open([entry.url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
    }
}

private extension RecordingLibraryEntry {
    var hasVideo: Bool { tracks.contains { $0.hasPrefix("Video") } }

    /// What to call this file in a list. File names are generated
    /// ("Stream-2026-12-11-054412-1A2B3C4D.mp4"), and the session's header
    /// already carries the date, so a file goes by the source it isolates or
    /// by the prefix the recording was given, then by its part of the session.
    var displayTitle: String {
        let stem = url.deletingPathExtension().lastPathComponent
        let name = sourceName
            ?? stem.firstMatch(of: /^(.+)-\d{4}-\d{2}-\d{2}-\d{6}-[0-9A-Fa-f]{8}$/).map { String($0.1) }
            ?? stem
        return segmentIndex > 1 ? "\(name) · Part \(segmentIndex)" : name
    }

    /// "Complete", "Recording", "Recoverable" or "Partial".
    var statusTitle: String { status.capitalized }

    var sizeText: String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    /// "1:02:03" or "2:03".
    var durationText: String {
        Duration.seconds(duration.rounded()).formatted(.time(pattern: duration >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}

/// One file in the list: what it looks like, its name, and either its length
/// and size or the reason it needs attention.
private struct RecordingLibraryRow: View {
    let entry: RecordingLibraryEntry

    var body: some View {
        HStack(spacing: 10) {
            thumbnail
                .frame(width: 56, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.displayTitle)
                    .studioTextStyle(.body, weight: .medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 4) {
                    if entry.status == "recording" {
                        Circle().fill(.red).frame(width: 7, height: 7)
                    } else if entry.status != "complete" {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    Text(summary)
                }
                .studioTextStyle(.callout)
                .foregroundStyle(.studioSecondary)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .help(entry.url.lastPathComponent)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    private var summary: String {
        switch entry.status {
        case "recording": "Recording"
        case "complete": "\(entry.durationText) · \(entry.sizeText)"
        default: "\(entry.statusTitle) · \(entry.durationText) · \(entry.sizeText)"
        }
    }

    @ViewBuilder private var thumbnail: some View {
        if let image = entry.thumbnail {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else {
            ZStack {
                Rectangle().fill(.quaternary)
                Image(systemName: entry.hasVideo ? "film" : "waveform")
                    .foregroundStyle(.studioSecondary)
            }
        }
    }
}

/// AVKit's player with its inline controls. SwiftUI's `VideoPlayer` leaves
/// AVKit itself unlinked with this toolchain and then stops the app the first
/// time it draws; naming the AppKit class links the framework.
private struct RecordingPlayerView: NSViewRepresentable {
    let player: AVPlayer
    @Environment(\.studioKeyboardFocusVisible) private var keyboardFocusVisible

    @MainActor final class KeyboardFocusPlayerView: AVPlayerView {
        private var focusObservers: [NSObjectProtocol] = []
        private var firstResponderObservation: NSKeyValueObservation?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            stopObservingFocus()
            if let newWindow {
                StudioKeyboardFocusMonitor.shared.ensureInstalled()
                focusObservers.append(NotificationCenter.default.addObserver(forName: StudioKeyboardFocusMonitor.didChangeNotification,
                    object: nil, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.updateKeyboardFocusBorder() }
                    })
                focusObservers.append(NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification,
                    object: newWindow, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.updateKeyboardFocusBorder() }
                    })
                focusObservers.append(NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
                    object: newWindow, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.updateKeyboardFocusBorder() }
                    })
                firstResponderObservation = newWindow.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.updateKeyboardFocusBorder() }
                }
            }
            super.viewWillMove(toWindow: newWindow)
            updateKeyboardFocusBorder()
        }

        func stopObservingFocus() {
            for observer in focusObservers { NotificationCenter.default.removeObserver(observer) }
            focusObservers.removeAll()
            firstResponderObservation?.invalidate()
            firstResponderObservation = nil
        }

        func updateKeyboardFocusBorder() {
            wantsLayer = true
            let focused: Bool
            if StudioKeyboardFocusMonitor.shared.isKeyboardNavigating,
               let window, window.isKeyWindow,
               let responder = window.firstResponder as? NSView,
               responder === self || responder.isDescendant(of: self) {
                focused = true
            } else {
                focused = false
            }
            if focused {
                let highContrast = window?.appearance?.name == .accessibilityHighContrastDarkAqua
                    || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
                let color = highContrast
                    ? NSColor.labelColor
                    : NSColor.controlAccentColor.withAlphaComponent(0.85)
                layer?.cornerRadius = 6
                layer?.borderWidth = 1.5
                layer?.borderColor = color.cgColor
            } else {
                layer?.borderWidth = 0
                layer?.borderColor = nil
            }
        }
    }

    func makeNSView(context: Context) -> KeyboardFocusPlayerView {
        let view = KeyboardFocusPlayerView()
        view.controlsStyle = .inline
        view.focusRingType = .none
        view.player = player
        view.setAccessibilityLabel("Recording playback")
        view.updateKeyboardFocusBorder()
        return view
    }

    func updateNSView(_ view: KeyboardFocusPlayerView, context: Context) {
        if view.player !== player { view.player = player }
        _ = keyboardFocusVisible
        view.updateKeyboardFocusBorder()
    }

    static func dismantleNSView(_ view: KeyboardFocusPlayerView, coordinator: Void) {
        view.stopObservingFocus()
    }
}

/// A quick action under a recording's player: a glyph over a one-word name.
private struct RecordingActionTile: View {
    let title: String
    let systemImage: String
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .medium))
                .frame(height: 18)
            Text(title)
                .studioTextStyle(.caption)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .studioInteractiveGlass(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .opacity(isEnabled ? 1 : 0.45)
    }
}
