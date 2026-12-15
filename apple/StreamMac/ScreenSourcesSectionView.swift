import SwiftUI

/// C02 (issue #77): Sources › Screen Sharing in Settings — the screen-source
/// registry. Every source is a project-level `SourceDefinition` whose payload
/// pins a display, window, or application, and gets a grouped-form section of
/// its own, titled with its name: what it captures with the live capture
/// status from `CaptureSourcePool` (capturing / idle / error, keyed by the
/// source's payload identity), its privacy, its region and zoom, then Rename
/// and Remove. A last section adds a source.
///
/// Registry edits are IMMEDIATE (S05 semantics): `SceneStore.addSource /
/// renameSource / updateSource / removeSource` write the project registry
/// directly rather than staging through preview/program. Retargeting swaps
/// the payload, which re-keys the capture pool — the old capture stops and
/// the new one starts by demand, with no canvas-geometry side effects.
/// Removing a source leaves bound layers rendering their inline payload
/// (they become unbound), so removal never changes what the canvas shows.
///
/// C03 (issue #78): the Privacy row says what the source's EFFECTIVE options
/// — per-source over the global defaults — hide (the cursor, app audio, or
/// any apps/windows), and opens the editor that writes the payload back
/// through `updateSource`, re-keying the capture so exclusions apply by
/// capture restart, never mid-frame.
///
/// C04 (issue #104): the Region & Zoom row likewise says what is configured
/// (region, zoom, or app tracking) and opens the editor for the capture
/// region, follow-cursor zoom, and opt-in active-app tracking.
struct ScreenSourcesSectionView: View {
    @EnvironmentObject private var sceneStore: SceneStore
    @EnvironmentObject private var controller: StreamController
    /// C03: the applied global privacy defaults the per-source options
    /// resolve against (drives the Privacy row and the editor's "Default"
    /// labels).
    @EnvironmentObject private var session: SettingsSession

    /// Picker sheet mode: registering a new source vs. retargeting an
    /// existing one (intentional reselection).
    @State private var pickerMode: PickerMode?
    @State private var renameTarget: SourceDefinition?
    @State private var draftName = ""
    /// C03: the source whose privacy options are being edited (sheet).
    @State private var privacyTarget: SourceDefinition?
    /// C04: the source whose region/zoom/tracking options are being edited.
    @State private var regionTarget: SourceDefinition?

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

    private var screenSources: [SourceDefinition] {
        sceneStore.sources.filter { $0.payload.isScreen }
    }

    var body: some View {
        ForEach(screenSources) { source in
            SettingsSection(source.name, systemImage: targetImage(for: source)) {
                sourceRows(source)
            }
        }
        SettingsSection(footer: "A screen source captures one display, window or app, and any scene can use it. It captures only while a visible layer uses it.") {
            if screenSources.isEmpty {
                SettingsEmptyRow("No screen sources yet.")
            }
            addRow
        }
    }

    /// The row that adds a source. It is always on the page, so it also
    /// carries the sheets and the rename alert every row opens.
    private var addRow: some View {
        LabeledContent {
            Button("Choose…") { pickerMode = .add }
                .studioGlassAction(prominent: true)
                .accessibilityLabel("Add Screen Source")
        } label: {
            SettingsRowLabel(title: "Add Screen Source", subtitle: "A display, a window or an app.",
                             systemImage: "plus", tint: .blue)
        }
        .studioSheet(item: $pickerMode) { mode in
            ScreenSourcePickerView { name, payload in
                switch mode {
                case .add:
                    sceneStore.addSource(SourceDefinition(name: name, payload: .screen(payload)))
                case .retarget(let source):
                    var updated = source
                    updated.payload = .screen(payload)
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
        // C03: per-source privacy editor (cursor/audio overrides, app and
        // window exclusions). Applying re-keys the capture pool, so the
        // source's capture restarts with the resolved filter.
        .studioSheet(item: $privacyTarget) { source in
            if case .screen(let payload) = source.payload {
                ScreenSourcePrivacyView(source: source, payload: payload)
            }
        }
        // C04: per-source region/zoom/tracking editor. Applying re-keys the
        // capture pool, so the source's capture restarts with the new crop.
        .studioSheet(item: $regionTarget) { source in
            if case .screen(let payload) = source.payload {
                ScreenSourceRegionView(source: source, payload: payload)
            }
        }
    }

    private func beginRename(_ source: SourceDefinition) {
        draftName = source.name
        renameTarget = source
    }

    // MARK: - Rows

    /// One source's section: what it captures, then its privacy, its region
    /// and zoom, and the actions on the source itself.
    @ViewBuilder
    private func sourceRows(_ source: SourceDefinition) -> some View {
        LabeledContent {
            Button("Change…") { pickerMode = .retarget(source) }
                .studioGlassAction()
                .help("Choose a different display, window or app for this source.")
                .accessibilityLabel("Change what \(source.name) captures")
        } label: {
            SettingsRowLabel(title: targetTitle(for: source), subtitle: stateSummary(for: source),
                             systemImage: targetImage(for: source), tint: .indigo)
        }
        .contextMenu {
            Button("Rename…") { beginRename(source) }
            Button("Change Target…") { pickerMode = .retarget(source) }
            Button("Privacy…") { privacyTarget = source }
            Button("Region & Zoom…") { regionTarget = source }
            Divider()
            Button("Remove Source", role: .destructive) {
                sceneStore.removeSource(source.id)
            }
        }

        if case .error(let message) = status(for: source) {
            SettingsNotice(message)
        }

        LabeledContent {
            Button("Edit…") { privacyTarget = source }
                .studioGlassAction()
                .help("The cursor, app audio, and the apps and windows this source leaves out.")
                .accessibilityLabel("Edit privacy for \(source.name)")
        } label: {
            SettingsRowLabel(title: "Privacy", subtitle: privacySummary(for: source),
                             systemImage: "hand.raised.fill", tint: .indigo)
        }

        LabeledContent {
            Button("Edit…") { regionTarget = source }
                .studioGlassAction()
                .help("The capture region, zoom that follows the cursor, and following the frontmost app.")
                .accessibilityLabel("Edit region and zoom for \(source.name)")
        } label: {
            SettingsRowLabel(title: "Region & Zoom", subtitle: regionSummary(for: source),
                             systemImage: "crop", tint: .blue)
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
        .studioGlassAction()
    }

    // MARK: - Status

    private enum SourceStatus {
        case capturing, idle, error(String)
    }

    /// The pool's live view of this source, keyed by its payload identity —
    /// the same key capture demand uses, so a status here always matches what
    /// the pool is actually doing.
    private func status(for source: SourceDefinition) -> SourceStatus {
        guard case .screen(let payload) = source.payload else { return .idle }
        let key = CaptureSourceKey.screen(payload)
        if controller.capturePool.activeSources.contains(key) {
            return .capturing
        }
        if let message = controller.capturePool.sourceErrors[key] {
            return .error(message)
        }
        return .idle
    }

    /// The line under what the source captures: its state, plus how a
    /// display that isn't pinned yet gets chosen.
    private func stateSummary(for source: SourceDefinition) -> String {
        let state: String
        switch status(for: source) {
        case .capturing: state = "Capturing"
        case .idle: state = "Idle"
        case .error: state = "Unavailable"
        }
        if case .screen(let payload) = source.payload,
           payload.target == .display, payload.targetIdentifier == nil {
            return "\(state). macOS asks which display to share when the source is first used."
        }
        return state
    }

    // MARK: - Descriptions

    /// C03: what this source's EFFECTIVE privacy (per-source options over the
    /// global defaults) hides — cursor, app audio, or excluded apps/windows —
    /// so an active exclusion is always visible in the section, never
    /// silently applied.
    private func privacySummary(for source: SourceDefinition) -> String {
        guard case .screen(let payload) = source.payload else { return "" }
        let privacy = payload.effectivePrivacy(defaults: session.activeSettings)
        guard privacy.isActive else { return "Nothing is hidden." }
        var parts: [String] = []
        if !privacy.showsCursor { parts.append("cursor hidden") }
        if !privacy.capturesAudio { parts.append("app audio excluded") }
        if !privacy.excludedBundleIDs.isEmpty {
            parts.append("\(privacy.excludedBundleIDs.count) app\(privacy.excludedBundleIDs.count == 1 ? "" : "s") excluded")
        }
        if !privacy.excludedWindows.isEmpty {
            parts.append("\(privacy.excludedWindows.count) window\(privacy.excludedWindows.count == 1 ? "" : "s") excluded")
        }
        return sentence(parts)
    }

    /// C04: the region, zoom, or app tracking this source carries, so a
    /// cropped/followed capture is always visible in the section, never
    /// silently applied.
    private func regionSummary(for source: SourceDefinition) -> String {
        guard case .screen(let payload) = source.payload else { return "" }
        guard payload.hasRegionDynamics else { return "Not cropped or zoomed." }
        var parts: [String] = []
        if payload.region != nil { parts.append("custom region") }
        if payload.zoom.isEnabled {
            parts.append("zoom ×\(String(format: "%.2g", payload.zoom.zoomFactor))")
        }
        if payload.appTracking.isEnabled {
            let count = payload.appTracking.allowedBundleIDs.count
            parts.append("follows \(count) app\(count == 1 ? "" : "s")")
        }
        return sentence(parts)
    }

    /// Joins the parts of a summary into one sentence: "Cursor hidden, 2 apps
    /// excluded."
    private func sentence(_ parts: [String]) -> String {
        let text = parts.joined(separator: ", ")
        return text.prefix(1).uppercased() + String(text.dropFirst()) + "."
    }

    private func targetImage(for source: SourceDefinition) -> String {
        guard case .screen(let payload) = source.payload else { return "display" }
        switch payload.target {
        case .display: return "display"
        case .window: return "macwindow"
        case .application: return "app.fill"
        }
    }

    private func targetTitle(for source: SourceDefinition) -> String {
        guard case .screen(let payload) = source.payload else { return "" }
        switch payload.target {
        case .display: return "Display"
        case .window: return "Window"
        case .application: return "Application"
        }
    }

    // MARK: - Rename alert

    private var renamePresented: Binding<Bool> {
        Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } })
    }
}
