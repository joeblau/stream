import AppKit
import SwiftUI

/// A06 (issue #118): Sources › Application Audio in Settings — the app-audio
/// source registry as one grouped-form section. Every source is a
/// project-level `SourceDefinition` whose payload names a running application
/// (by bundle ID) or the whole-system mix. Its row is the switch that turns
/// capture on and off, with the live capture status from `CaptureSourcePool`
/// (capturing / idle / missing / error, keyed by the source's payload
/// identity); beneath it sit what it captures (retarget), any capture
/// problem, and Rename and Remove.
///
/// Unlike screen sources, demand is REGISTRATION-based: an enabled source
/// captures regardless of which scene is staged or program (gated only by
/// the W02 pipeline), so its A04 mixer strip and level survive every scene
/// switch. Levels are mixer-owned (the mixer's fader/mute); scene
/// `AudioBinding`s never address app-audio channels.
///
/// Registry edits are IMMEDIATE (the C02/S05 semantics): add/rename/
/// retarget/remove/toggle write `SceneStore` directly; a payload change
/// re-keys the capture pool, so the old capture stops and the new one
/// starts by demand. An app that quits reads MISSING (auto-recovery on
/// relaunch — the C10 pattern with the running-app directory as the
/// hot-plug signal), never a silent substitution.
struct AppAudioSourcesSectionView: View {
    @EnvironmentObject private var sceneStore: SceneStore
    @EnvironmentObject private var controller: StreamController
    @EnvironmentObject private var session: SettingsSession
    @EnvironmentObject private var permissions: PermissionsManager

    /// Picker sheet mode: registering a new source vs. retargeting an
    /// existing one (intentional reselection).
    @State private var pickerMode: PickerMode?
    @State private var renameTarget: SourceDefinition?
    @State private var draftName = ""

    private enum PickerMode: Identifiable {
        case add
        case retarget(SourceDefinition)

        var id: String {
            switch self {
            case .add: return "add"
            case .retarget(let source): return "retarget:\(source.id.rawValue.uuidString)"
            }
        }
    }

    private var appAudioSources: [SourceDefinition] {
        sceneStore.sources.filter { $0.payload.isAppAudio }
    }

    /// A source's own rows sit in from its name, level with the title beside
    /// the icon.
    private var subRowInset: CGFloat { StudioSettingsMetrics.rowTile + 10 }

    var body: some View {
        if permissions.status(for: .screenCapture) != .granted {
            Section {
                permissionRow
            }
        }
        SettingsSection("Application Audio", footer: footer) {
            if appAudioSources.isEmpty {
                SettingsEmptyRow("No application audio yet.")
            }
            ForEach(appAudioSources) { source in
                sourceRows(source)
            }
            addRow
        }
    }

    /// App audio rides on screen capture, so it needs the Screen Recording
    /// permission; the row says so and offers the repair.
    private var permissionRow: some View {
        let unavailable = permissions.status(for: .screenCapture) == .unavailable
        return LabeledContent {
            if unavailable {
                Button("Check Again") { Task { await permissions.probeScreenAccess() } }
            } else {
                Button("Open System Settings…") { permissions.openSystemSettings(for: .screenCapture) }
            }
        } label: {
            SettingsNotice(unavailable
                           ? "Stream couldn't check whether application audio can be captured."
                           : "Capturing application audio needs Screen Recording permission.",
                           systemImage: "exclamationmark.shield.fill")
        }
    }

    /// When capture runs and where the sound goes, then — only while it
    /// applies — the general double-audio guidance.
    private var footer: String {
        var sentences = [
            "Application audio is captured whenever the preview, a stream or a recording is running, whichever scene is showing. Each source that is turned on has its own channel in the Mixer."
        ]
        if showsDoubleAudioFootnote {
            sentences.append("A screen source that includes app audio can play the same sound twice. Turn off App Audio in that screen source's Privacy settings, or mute one of the two in the Mixer.")
        }
        return sentences.joined(separator: " ")
    }

    /// The row that adds a source. It is always on the page, so it also
    /// carries the picker sheet and the rename alert every row opens.
    private var addRow: some View {
        LabeledContent {
            Button("Choose…") { pickerMode = .add }
                .accessibilityLabel("Add Application Audio")
        } label: {
            SettingsRowLabel(title: "Add Application Audio",
                             subtitle: "One app, or everything playing on this Mac.")
        }
        .studioSheet(item: $pickerMode) { mode in
            AppAudioTargetPickerView(monitor: controller.capturePool.runningApps) { name, payload in
                switch mode {
                case .add:
                    sceneStore.addSource(SourceDefinition(name: name, payload: .appAudio(payload)))
                case .retarget(let source):
                    var updated = source
                    updated.payload = .appAudio(payload)
                    sceneStore.updateSource(updated)
                }
            }
        }
        .alert("Rename Source", isPresented: renamePresented) {
            TextField("Name", text: $draftName)
            Button("Rename") {
                if let renameTarget {
                    let trimmed = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        sceneStore.renameSource(renameTarget.id, to: trimmed)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func beginRename(_ source: SourceDefinition) {
        draftName = source.name
        renameTarget = source
    }

    // MARK: - Rows

    /// One source: the switch that turns its capture on and off, then what
    /// it captures, any problem, and the actions on the source itself.
    @ViewBuilder
    private func sourceRows(_ source: SourceDefinition) -> some View {
        Toggle(isOn: enabledBinding(for: source)) {
            HStack(spacing: 10) {
                targetIcon(for: source)
                SettingsRowLabel(title: source.name, subtitle: stateSummary(for: source))
            }
        }
        .help("While it is on, this source is captured whichever scene is showing.")
        .contextMenu {
            Button("Rename…") { beginRename(source) }
            Button("Change Target…") { pickerMode = .retarget(source) }
            Divider()
            Button("Remove Source", role: .destructive) {
                sceneStore.removeSource(source.id)
            }
        }

        LabeledContent {
            Button("Change…") { pickerMode = .retarget(source) }
                .help("Choose a different app, or switch to everything playing on this Mac.")
                .accessibilityLabel("Change what \(source.name) captures")
        } label: {
            SettingsRowLabel(title: "Audio From", subtitle: targetDescription(for: source))
        }
        .padding(.leading, subRowInset)

        if let problem = problem(for: source) {
            SettingsNotice(problem)
                .padding(.leading, subRowInset)
        }

        // Double-audio honesty: never let a doubled app pass silently.
        if let culprit = doubleAudioScreenSource(for: source) {
            SettingsNotice("The screen source “\(culprit)” captures this app's audio too, so it plays twice. Turn off App Audio in that source's Privacy settings, or mute one of the two in the Mixer.")
                .padding(.leading, subRowInset)
        }

        HStack {
            Spacer()
            Button("Rename…") { beginRename(source) }
                .accessibilityLabel("Rename \(source.name)")
            Button("Remove", role: .destructive) {
                sceneStore.removeSource(source.id)
            }
            .accessibilityLabel("Remove \(source.name)")
        }
        .padding(.leading, subRowInset)
    }

    /// The enable/disable switch: writes the payload back through
    /// `updateSource`, which re-keys the capture pool — disabling drops the
    /// source out of demand (capture stops), enabling restarts it.
    private func enabledBinding(for source: SourceDefinition) -> Binding<Bool> {
        Binding(
            get: {
                guard case .appAudio(let payload) = source.payload else { return false }
                return payload.isEnabled
            },
            set: { enabled in
                guard case .appAudio(var payload) = source.payload else { return }
                payload.isEnabled = enabled
                var updated = source
                updated.payload = .appAudio(payload)
                sceneStore.updateSource(updated)
            })
    }

    // MARK: - Status

    private enum SourceStatus {
        case capturing, idle, disabled, missing(String), error(String)
    }

    /// The pool's live view of this source, keyed by its payload identity —
    /// the same key capture demand uses, so a status here always matches what
    /// the pool is actually doing.
    private func status(for source: SourceDefinition) -> SourceStatus {
        guard case .appAudio(let payload) = source.payload else { return .idle }
        guard payload.isEnabled else { return .disabled }
        let key = CaptureSourceKey.appAudio(payload)
        if controller.capturePool.activeSources.contains(key) {
            return .capturing
        }
        if let message = controller.capturePool.sourceErrors[key] {
            return controller.capturePool.missingSources.contains(key)
                ? .missing(message) : .error(message)
        }
        return .idle
    }

    /// The line under a source's name.
    private func stateSummary(for source: SourceDefinition) -> String {
        switch status(for: source) {
        case .capturing: return "Capturing"
        case .idle: return "Idle"
        case .disabled: return "Off"
        case .missing: return "Not running"
        case .error: return "Unavailable"
        }
    }

    /// The pool's explanation when the source can't capture: its app isn't
    /// running (capture resumes when it opens), or capture failed.
    private func problem(for source: SourceDefinition) -> String? {
        switch status(for: source) {
        case .missing(let message), .error(let message): return message
        case .capturing, .idle, .disabled: return nil
        }
    }

    // MARK: - Double-audio honesty

    /// Screen sources capture an app's audio too when their privacy options
    /// allow it. A per-app source whose target matches an app-targeted screen
    /// source with audio ON would double that app's sound in the mix — say
    /// so under the source, never let it pass silently. (The system mix
    /// already excludes apps that carry their own per-app source, so nothing
    /// is needed there.)
    private func doubleAudioScreenSource(for source: SourceDefinition) -> String? {
        guard case .appAudio(let payload) = source.payload,
              payload.mode == .application, payload.isEnabled,
              let bundleID = payload.bundleID else { return nil }
        for candidate in sceneStore.sources {
            guard case .screen(let screen) = candidate.payload,
                  screen.target == .application,
                  screen.targetIdentifier == bundleID || screen.applicationBundleID == bundleID,
                  screen.effectivePrivacy(defaults: session.activeSettings).capturesAudio
            else { continue }
            return candidate.name
        }
        return nil
    }

    /// True when any enabled app-audio source coexists with a screen source
    /// capturing audio — the general double-audio guidance in the footer.
    private var showsDoubleAudioFootnote: Bool {
        let hasEnabledAppAudio = appAudioSources.contains { source in
            guard case .appAudio(let payload) = source.payload else { return false }
            return payload.isEnabled
        }
        guard hasEnabledAppAudio else { return false }
        return sceneStore.sources.contains { source in
            guard case .screen(let screen) = source.payload else { return false }
            return screen.effectivePrivacy(defaults: session.activeSettings).capturesAudio
        }
    }

    // MARK: - Descriptions

    /// The app's own icon for a per-app source, a glyph tile otherwise.
    @ViewBuilder
    private func targetIcon(for source: SourceDefinition) -> some View {
        if case .appAudio(let payload) = source.payload,
           payload.mode == .application,
           let bundleID = payload.bundleID,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                .resizable()
                .frame(width: StudioSettingsMetrics.rowTile, height: StudioSettingsMetrics.rowTile)
                .accessibilityHidden(true)
        } else {
            SettingsIconTile(systemImage: payloadSystemImage(for: source), tint: .purple)
        }
    }

    private func payloadSystemImage(for source: SourceDefinition) -> String {
        guard case .appAudio(let payload) = source.payload else { return "speaker.wave.2.fill" }
        switch payload.mode {
        case .application: return "app.badge"
        case .system: return "speaker.wave.2.fill"
        }
    }

    private func targetDescription(for source: SourceDefinition) -> String {
        guard case .appAudio(let payload) = source.payload else { return "" }
        switch payload.mode {
        case .application:
            return payload.appName ?? payload.bundleID ?? "No app chosen."
        case .system:
            return "Everything playing on this Mac except Stream and apps that have their own source."
        }
    }

    // MARK: - Rename alert

    private var renamePresented: Binding<Bool> {
        Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } })
    }
}

/// A06: the app-audio target picker — "System Audio" (the whole-system mix)
/// plus every running regular UI application, read live from the pool's
/// `RunningApplicationMonitor`. Picking returns a source name and a fully
/// formed payload; registration/retarget writes ride the section view.
private struct AppAudioTargetPickerView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var monitor: RunningApplicationMonitor
    let onPick: (String, AppAudioSourcePayload) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Choose Application Audio")
                .studioTextStyle(.headline)
                .padding([.top, .horizontal])
            List {
                Button {
                    pick(name: "System Audio",
                         payload: AppAudioSourcePayload(mode: .system))
                } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("System Audio")
                            Text("Everything playing on this Mac except Stream. Apps that have their own source are left out automatically.")
                                .studioTextStyle(.caption)
                                .foregroundStyle(.studioSecondary)
                        }
                    } icon: {
                        Image(systemName: "speaker.wave.2.fill")
                    }
                }
                .buttonStyle(.plain)
                Section("Running Applications") {
                    ForEach(monitor.audioApps) { app in
                        Button {
                            pick(name: app.name,
                                 payload: AppAudioSourcePayload(mode: .application,
                                                                bundleID: app.bundleID,
                                                                appName: app.name))
                        } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(app.name)
                                    Text(app.bundleID)
                                        .studioTextStyle(.caption)
                                        .foregroundStyle(.studioSecondary)
                                }
                            } icon: {
                                appIcon(for: app.bundleID)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()
        }
        .frame(width: 420, height: 460)
    }

    @ViewBuilder
    private func appIcon(for bundleID: String) -> some View {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                .resizable()
                .frame(width: 20, height: 20)
        } else {
            Image(systemName: "app.badge")
        }
    }

    private func pick(name: String, payload: AppAudioSourcePayload) {
        onPick(name, payload)
        dismiss()
    }
}
