import AppKit
import SwiftUI

// Recording options live in the studio inspector, split by what they shape:
//
//   RecordingVideoTab     the recording in progress, the preview, and the file
//   RecordingAudioTab     the channels and buses recorded to files of their own
//   RecordingOptionsView  both sets of options in a popover, for the
//                         secondary canvas recorder in Settings
//
// Folder access uses the standard macOS picker and persists a
// security-scoped bookmark.

/// The inspector's Video tab.
struct RecordingVideoTab: View {
    @EnvironmentObject private var controller: StreamController
    @ObservedObject var recorder: RecordingController
    @StateObject private var sources = RecordingSourceCatalog()

    var body: some View {
        InspectorForm {
            RecordingSessionSection(recorder: recorder)
            RecordingPreviewSection()
            RecordingVideoSections(recorder: recorder, sources: sources)
        }
        .task { await sources.follow(controller) }
    }
}

/// The inspector's Audio tab.
struct RecordingAudioTab: View {
    @EnvironmentObject private var controller: StreamController
    @ObservedObject var recorder: RecordingController
    @StateObject private var sources = RecordingSourceCatalog()

    var body: some View {
        InspectorForm {
            RecordingAudioSections(recorder: recorder, sources: sources)
        }
        .task { await sources.follow(controller) }
    }
}

/// A button that opens every recording option in a popover.
struct RecordingOptionsView: View {
    @EnvironmentObject private var controller: StreamController
    @ObservedObject var recorder: RecordingController
    @StateObject private var sources = RecordingSourceCatalog()
    @State private var presented = false

    var body: some View {
        Button("Recording Options", systemImage: "slider.horizontal.3") { presented.toggle() }
            .labelStyle(.iconOnly)
            .help("Recording options and folder")
            .studioPopover(isPresented: $presented, arrowEdge: .bottom) {
                VStack(spacing: 0) {
                    InspectorForm {
                        RecordingVideoSections(recorder: recorder, sources: sources)
                        RecordingAudioSections(recorder: recorder, sources: sources)
                    }
                    HStack {
                        Spacer()
                        Button("Done") { presented = false }.studioGlassAction(prominent: true)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                }
                .frame(width: 420, height: 580)
                .task { await sources.follow(controller) }
            }
    }
}

/// The sources that can be recorded to their own files. They come and go
/// with the scene, so the list is refreshed while a recording page shows.
@MainActor
final class RecordingSourceCatalog: ObservableObject {
    @Published private(set) var audio: [RecordingAudioSource] = []
    @Published private(set) var video: [RecordingVideoSource] = []

    func follow(_ controller: StreamController) async {
        while !Task.isCancelled {
            let audio = await controller.recordingAudioSources()
            let video = controller.recordingVideoSources()
            // Publish only a real change, so an open menu isn't rebuilt each second.
            if !Self.same(audio, self.audio) { self.audio = audio }
            if !Self.same(video, self.video) { self.video = video }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private static func same(_ lhs: [RecordingAudioSource], _ rhs: [RecordingAudioSource]) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy {
            $0.id == $1.id && $0.name == $1.name && $0.isBus == $1.isBus && $0.isAvailable == $1.isAvailable
        }
    }

    private static func same(_ lhs: [RecordingVideoSource], _ rhs: [RecordingVideoSource]) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy {
            $0.id == $1.id && $0.name == $1.name && $0.isAvailable == $1.isAvailable
                && $0.unsupportedReason == $1.unsupportedReason
        }
    }
}

extension RecordingController {
    /// Whether recordings go to the app's own folder instead of a chosen one.
    var usesDefaultFolder: Bool { !folderLabel.hasPrefix("/") }

    /// The recordings folder's short name; `folderLabel` holds the full path.
    var folderDisplayName: String {
        usesDefaultFolder ? "Default Folder" : URL(fileURLWithPath: folderLabel).lastPathComponent
    }
}

// MARK: - Video

/// The recording in progress: its state, the two things you can do to it
/// without stopping, and the last file it produced.
private struct RecordingSessionSection: View {
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher
    @ObservedObject var recorder: RecordingController

    private var status: (text: String, color: Color) {
        switch recorder.state {
        case .idle: ("Not Recording", .secondary)
        case .failed: ("Failed", .red)
        case .preparing:
            (recorder.countdownRemaining > 0 ? "Recording in \(recorder.countdownRemaining)…" : "Preparing…", .orange)
        case .recording: ("Recording", .red)
        case .paused: ("Paused", .orange)
        case .stopping: ("Stopping…", .orange)
        }
    }

    var body: some View {
        InspectorSection("Recording", systemImage: "record.circle",
                         status: StudioStatusPill(title: status.text, color: status.color),
                         footer: "Pausing or starting a new file keeps a live stream running.") {
            HStack(spacing: 8) {
                Button(recorder.state == .paused ? "Resume" : "Pause") {
                    dispatcher.execute(recorder.state == .paused ? .resumeRecording : .pauseRecording)
                }
                .disabled(recorder.state != .recording && recorder.state != .paused)
                .accessibilityLabel(recorder.state == .paused ? "Resume Recording" : "Pause Recording")
                Spacer(minLength: 0)
                Button("New File") { dispatcher.execute(.startNewRecordingFile) }
                    .disabled(!dispatcher.canExecute(.startNewRecordingFile))
                    .help("Continue recording in a new file")
                    .accessibilityLabel("Continue in a New File")
            }
            .studioGlassAction()
            if let url = recorder.lastRecordingURL {
                fileRow("Last Recording", url: url, help: "Show the finished recording in Finder")
            }
            if let url = recorder.lastPartialRecordingURL {
                fileRow("Partial Recording", url: url,
                        help: "Preserved fragments may be readable; arbitrary damaged files cannot be recovered.")
            }
            if case .failed(let message) = recorder.state {
                SettingsNotice(message, kind: .error)
            } else if let error = recorder.lastError {
                SettingsNotice(error, kind: .error)
            }
            if let warning = recorder.warning {
                SettingsNotice(warning)
            }
        }
    }

    private func fileRow(_ title: String, url: URL, help: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } label: {
                Text(url.lastPathComponent)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .buttonStyle(.link)
            .help(help)
            .accessibilityLabel("Show \(title) in Finder")
            .accessibilityValue(url.lastPathComponent)
        }
    }
}

/// The on-screen Program monitor. Outputs keep running without it.
private struct RecordingPreviewSection: View {
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher

    var body: some View {
        InspectorSection(footer: "A stream or recording keeps running with Preview off.") {
            Toggle(isOn: Binding(
                get: { dispatcher.state.preview == .active },
                set: { dispatcher.execute($0 ? .startPreview : .stopPreview) }
            )) {
                StudioSectionHeading(title: "Preview", systemImage: "display")
            }
            .accessibilityLabel("On-Screen Preview")
        }
    }
}

/// How Program is written to a file, and which sources also get a video
/// file of their own. These lock while a recording is in progress.
struct RecordingVideoSections: View {
    @ObservedObject var recorder: RecordingController
    @ObservedObject var sources: RecordingSourceCatalog

    private var locked: Bool { recorder.state.isActive }
    private var tracks: [IsolatedVideoSelection] { recorder.preferences.isolatedVideoTracks }

    var body: some View {
        InspectorSection("Format", systemImage: "film", footer: locked
                        ? "These settings are locked until the recording stops."
                        : "Recorded at Program's size and frame rate. High quality uses more disk space; HEVC can add encoder load.") {
            Picker("Container", selection: $recorder.preferences.container) {
                ForEach(RecordingContainer.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Picker("Codec", selection: $recorder.preferences.codec) {
                ForEach(RecordingCodec.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Picker("Quality", selection: $recorder.preferences.quality) {
                ForEach(RecordingQuality.allCases, id: \.self) { Text($0.title).tag($0) }
            }
        }
        .disabled(locked)

        InspectorSection("File", systemImage: "folder") {
            LabeledContent("Name Prefix") {
                TextField("Name Prefix", text: $recorder.preferences.filenamePrefix)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
            }
            LabeledContent("Save To") {
                Menu {
                    Button("Choose Folder…") { recorder.chooseFolder() }
                    Button("Use Default Folder") { recorder.useDefaultFolder() }
                        .disabled(recorder.usesDefaultFolder)
                } label: {
                    Text(recorder.folderDisplayName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .menuStyle(.button)
                .studioGlassAction()
                .help(recorder.folderLabel)
                .accessibilityLabel("Recordings Folder")
                .accessibilityValue(recorder.folderLabel)
            }
        }
        .disabled(locked)

        InspectorSection("Start", systemImage: "timer", collapsible: true,
                         footer: "The countdown applies when you record without going live.") {
            Toggle("Record on Go Live", isOn: $recorder.preferences.autoRecordOnGoLive)
                .accessibilityLabel("Record on Go Live")
            SettingsStepperRow(title: "Countdown", value: $recorder.preferences.countdownSeconds, range: 0...60,
                               valueText: recorder.preferences.countdownSeconds == 0
                                   ? "Off" : "\(recorder.preferences.countdownSeconds) s")
                .disabled(locked)
        }

        InspectorSection("Split Into Files", systemImage: "scissors", collapsible: true,
                         footer: "A new file starts when either limit is reached.") {
            SettingsStepperRow(title: "By Duration", value: $recorder.preferences.splitAfterMinutes, range: 0...240,
                               valueText: recorder.preferences.splitAfterMinutes == 0
                                   ? "Off" : "\(recorder.preferences.splitAfterMinutes) min")
                .disabled(locked)
            SettingsStepperRow(title: "By Size", value: $recorder.preferences.splitAfterMegabytes, range: 0...20_000,
                               step: 100, valueText: Self.sizeText(recorder.preferences.splitAfterMegabytes))
                .disabled(locked)
        }

        isolatedVideo

        InspectorSection("Chat Archive", systemImage: "bubble.left.and.bubble.right", collapsible: true,
                         footer: recorder.preferences.chatArchive.enabled
                        ? "Saves public message text and when each comment was on Program. Private messages and connection credentials are excluded. Retention runs when the next archive starts, and keeps recordings and interrupted archives."
                        : nil) {
            RecordingChatPreferencesView(recorder: recorder)
        }
    }

    private static func sizeText(_ megabytes: Int) -> String {
        if megabytes == 0 { return "Off" }
        if megabytes < 1000 { return "\(megabytes) MB" }
        return megabytes % 1000 == 0 ? "\(megabytes / 1000) GB" : String(format: "%.1f GB", Double(megabytes) / 1000)
    }

    // MARK: Isolated video

    @ViewBuilder private var isolatedVideo: some View {
        let missing = tracks.filter { selected in !sources.video.contains { $0.id == selected.targetID } }
        InspectorSection("Isolated Video", systemImage: "video", footer: "Record up to two sources to their own files. Measured on a 16-core Apple M3 Max (Mac15,8): two 1080p30 sources, four encoders in total. Other Macs await qualification. The folder is write-tested first.") {
            if sources.video.isEmpty && missing.isEmpty {
                SettingsEmptyRow("No video sources in this scene.")
            }
            ForEach(sources.video) { source in
                videoRow(source).disabled(locked)
            }
            ForEach(missing) { selection in
                RecordingMissingSourceRow(name: selection.name) {
                    recorder.preferences.isolatedVideoTracks.removeAll { $0.targetID == selection.targetID }
                }
                .disabled(locked)
            }
            if let budget = recorder.videoBudget {
                SettingsValueRow("Folder Speed", value: budget.measuredDiskMegabytesPerSecond
                    .map { "\(Int($0)) MB/s" } ?? "Not Measured", monospacedDigits: true)
                SettingsValueRow("Recording Writes",
                                 value: String(format: "%.1f MB/s", budget.estimatedDiskMegabytesPerSecond),
                                 monospacedDigits: true)
            }
            ForEach(recorder.isolatedVideoProgress) { track in
                RecordingTrackStatusRow(
                    name: track.name,
                    status: track.status.capitalized
                        + (track.missingVideoFrames > 0 ? " · \(track.missingVideoFrames) missing frames" : ""),
                    problem: track.error ?? track.warning)
            }
        }
    }

    @ViewBuilder private func videoRow(_ source: RecordingVideoSource) -> some View {
        let selection = tracks.first { $0.targetID == source.id }
        let unavailable = source.unsupportedReason != nil || tracks.count >= 2
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(
                get: { recorder.preferences.isolatedVideoTracks.contains { $0.targetID == source.id } },
                set: { selected in
                    if selected, source.unsupportedReason == nil, recorder.preferences.isolatedVideoTracks.count < 2 {
                        recorder.preferences.isolatedVideoTracks.append(.init(targetID: source.id, name: source.name))
                    } else if !selected {
                        recorder.preferences.isolatedVideoTracks.removeAll { $0.targetID == source.id }
                    }
                })) {
                SettingsRowLabel(title: source.name, subtitle: source.isAvailable ? nil : "No frame received",
                                 systemImage: "video.fill", tint: .blue)
            }
            .controlSize(.small)
            .disabled(selection == nil && unavailable)
            .accessibilityLabel(source.name)
            .accessibilityHint(source.isAvailable ? "" : "No frame received")
            if let reason = source.unsupportedReason {
                SettingsNotice(reason)
            }
            if let selection {
                Picker("Processing", selection: videoBinding(source.id, \.processing, fallback: selection.processing)) {
                    ForEach(IsolatedVideoProcessing.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("Size", selection: videoBinding(source.id, \.resolution, fallback: selection.resolution)) {
                    ForEach(IsolatedVideoResolution.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("Frame Rate", selection: videoBinding(source.id, \.frameRate, fallback: selection.frameRate)) {
                    Text("15 fps").tag(15)
                    Text("30 fps").tag(30)
                }
                Picker("Codec", selection: videoBinding(source.id, \.codec, fallback: selection.codec)) {
                    ForEach(RecordingCodec.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("Quality", selection: videoBinding(source.id, \.quality, fallback: selection.quality)) {
                    ForEach(RecordingQuality.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("Audio", selection: videoBinding(source.id, \.audioTargetID, fallback: selection.audioTargetID)) {
                    Text("Video Only").tag(String?.none)
                    ForEach(sources.audio) { audio in Text(audio.name).tag(String?.some(audio.id)) }
                }
                .accessibilityLabel("Associated Audio")
                .onChange(of: selection.audioTargetID) { _, newValue in
                    guard let current = recorder.preferences.isolatedVideoTracks
                        .firstIndex(where: { $0.targetID == source.id }) else { return }
                    recorder.preferences.isolatedVideoTracks[current].audioName =
                        sources.audio.first { $0.id == newValue }?.name
                }
            }
        }
    }

    /// Resolve the stable source ID for each edit; removing another row can
    /// change indices while SwiftUI still retains that row's picker binding.
    private func videoBinding<Value>(_ id: String, _ keyPath: WritableKeyPath<IsolatedVideoSelection, Value>,
                                     fallback: Value) -> Binding<Value> {
        Binding(get: {
            recorder.preferences.isolatedVideoTracks.first { $0.targetID == id }?[keyPath: keyPath] ?? fallback
        }, set: { value in
            guard let index = recorder.preferences.isolatedVideoTracks.firstIndex(where: { $0.targetID == id }) else { return }
            recorder.preferences.isolatedVideoTracks[index][keyPath: keyPath] = value
        })
    }
}

// MARK: - Audio

/// The channels and buses recorded to audio files of their own, alongside
/// the Program recording. These lock while a recording is in progress.
struct RecordingAudioSections: View {
    @EnvironmentObject private var controller: StreamController
    @ObservedObject var recorder: RecordingController
    @ObservedObject var sources: RecordingSourceCatalog

    private var locked: Bool { recorder.state.isActive }
    private var tracks: [IsolatedRecordingSelection] { recorder.preferences.isolatedTracks }

    private var footer: String {
        "Record up to eight channels or buses to their own files. " + (controller.browserAudioChannels.isEmpty
            ? "Widget audio follows its System Mix route; it can't be isolated."
            : "Qualification only: Browser Widgets records the shared helper channel for audible Program pages. Preview pages remain silent. Selecting this track does not start a page or capture.")
    }

    var body: some View {
        let missing = tracks.filter { selected in !sources.audio.contains { $0.id == selected.targetID } }
        InspectorSection("Isolated Audio", systemImage: "waveform", footer: footer) {
            if sources.audio.isEmpty && missing.isEmpty {
                SettingsEmptyRow("No audio sources yet.")
            }
            ForEach(sources.audio) { source in
                audioRow(source).disabled(locked)
            }
            ForEach(missing) { selection in
                RecordingMissingSourceRow(name: selection.name) {
                    recorder.preferences.isolatedTracks.removeAll { $0.targetID == selection.targetID }
                }
                .disabled(locked)
            }
        }
        if !recorder.isolatedProgress.isEmpty {
            InspectorSection("Track Status", systemImage: "waveform.path.ecg") {
                ForEach(recorder.isolatedProgress) { track in
                    RecordingTrackStatusRow(
                        name: track.name,
                        status: track.status.capitalized + (track.missingSourceFrames > 0 ? " · source gaps" : ""),
                        problem: track.error)
                }
            }
        }
    }

    @ViewBuilder private func audioRow(_ source: RecordingAudioSource) -> some View {
        let selection = tracks.first { $0.targetID == source.id }
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(
                get: { recorder.preferences.isolatedTracks.contains { $0.targetID == source.id } },
                set: { selected in
                    if selected, recorder.preferences.isolatedTracks.count < 8 {
                        recorder.preferences.isolatedTracks.append(
                            IsolatedRecordingSelection(targetID: source.id, name: source.name))
                    } else if !selected {
                        recorder.preferences.isolatedTracks.removeAll { $0.targetID == source.id }
                    }
                })) {
                SettingsRowLabel(title: source.name, subtitle: source.isAvailable ? nil : "No audio received",
                                 systemImage: source.isBus ? "slider.horizontal.3" : "waveform", tint: .orange)
            }
            .controlSize(.small)
            .disabled(selection == nil && tracks.count >= 8)
            .accessibilityLabel(source.name)
            .accessibilityHint(source.isAvailable ? "" : "No audio received")
            if let selection {
                Picker("Format", selection: audioBinding(source.id, \.format, fallback: selection.format)) {
                    ForEach(IsolatedAudioFormat.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                if source.isBus {
                    LabeledContent("Processing") {
                        Text("Mixed Bus").foregroundStyle(.studioSecondary)
                    }
                } else {
                    Picker("Processing", selection: audioBinding(source.id, \.processing, fallback: selection.processing)) {
                        ForEach(IsolatedAudioProcessing.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                }
            }
        }
    }

    /// Edits resolve the track by its source, as the video rows do.
    private func audioBinding<Value>(_ id: String, _ keyPath: WritableKeyPath<IsolatedRecordingSelection, Value>,
                                     fallback: Value) -> Binding<Value> {
        Binding(get: {
            recorder.preferences.isolatedTracks.first { $0.targetID == id }?[keyPath: keyPath] ?? fallback
        }, set: { value in
            guard let index = recorder.preferences.isolatedTracks.firstIndex(where: { $0.targetID == id }) else { return }
            recorder.preferences.isolatedTracks[index][keyPath: keyPath] = value
        })
    }
}

// MARK: - Shared rows

/// A selected source that is no longer in the scene: it stays listed so the
/// choice isn't lost silently, and can be removed.
private struct RecordingMissingSourceRow: View {
    let name: String
    let remove: () -> Void

    var body: some View {
        LabeledContent {
            Button("Remove", action: remove)
                .studioGlassAction()
                .controlSize(.small)
                .accessibilityLabel("Remove \(name)")
        } label: {
            SettingsRowLabel(title: name, subtitle: "Unavailable")
        }
    }
}

/// One isolated file while it records, with its problem underneath if it has one.
private struct RecordingTrackStatusRow: View {
    let name: String
    let status: String
    let problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingsValueRow(name, value: status)
            if let problem { SettingsNotice(problem) }
        }
    }
}
