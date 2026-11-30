import AppKit
import SwiftUI
import StreamCore
import UniformTypeIdentifiers

/// The persistent studio shell (W01): one window with three columns —
///
///     ┌──────────┬────────────────────────────────────┬────────────┐
///     │  Scenes  │  PROGRAM — the screen on air       │  Comments  │
///     │  browser │  ────────────────────────────────  │            │
///     │  (S02)   │  Layers              [Properties]  │            │
///     │          │  ────────────────────────────────  │            │
///     │          │  Transport bar                     │            │
///     └──────────┴────────────────────────────────────┴────────────┘
///
/// Scenes sit on the left, the screens and the layer editor in the middle,
/// and comments on the right. Everything else — sources, destinations,
/// outputs, audio, mixer, sound, guests, macros, assets, controllers,
/// diagnostics, help — lives in the settings page (`StudioSettingsPage`,
/// ⌘,): a macOS-style list of groups with the selected group beside it. The
/// window-modal sheet edits the shared
/// `SettingsSession` draft for its draft-backed groups (applied only via the
/// explicit Apply), and Escape/Done dismisses it and returns keyboard focus
/// to the previously focused panel (W04).
///
/// The side columns are `HSplitView` panes, so they resize by dragging and
/// collapse/restore from the toolbar toggles; pane visibility persists in
/// `UserDefaults` (`@AppStorage`). The canvas is ONE screen: the program
/// output, edited in place. The studio always runs W03 direct-live editing —
/// every scene selection and edit is an implicit take — so there is no
/// Preview monitor, Take, or Revert in this shell. Under the screen sits the
/// layer list; the scene and selected-layer properties open from its
/// Properties button. W02 session
/// states surface in the status strip (StatsHUD + recording status) and the
/// transport bar (acknowledged-connection LIVE badge, per-state Go Live
/// button); window close while an output is active is confirmed in-window
/// via `WindowCloseGuard`.
struct MainWindowView: View {
    @EnvironmentObject private var workspace: StudioWorkspace
    @EnvironmentObject private var sceneStore: SceneStore
    @EnvironmentObject private var controller: StreamController
    @EnvironmentObject private var session: SettingsSession
    @EnvironmentObject private var permissions: PermissionsManager
    /// The app's recording output (owned by the app shell since W05).
    @EnvironmentObject private var recorder: RecordingController
    /// The W05 command layer: every studio action below routes through this
    /// dispatcher instead of calling the controllers/stores directly.
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher
    /// The W03 preview/program model: the layer editor edits its staged scene.
    @EnvironmentObject private var previewProgram: PreviewProgramModel
    /// G01 (issue #81): the image-layer coordinator — imports, P03 library
    /// registration/usage, and decode publishing. Owned here so the layer editor
    /// section and the canvas drop share one instance.
    @StateObject private var imageLayers = ImageLayerCoordinator()
    @StateObject private var shortcuts = StudioShortcutController()
    @StateObject private var nativeFocus = StudioFocusRestoration()
    @EnvironmentObject private var localControl: StudioLocalControlServer
    @Environment(\.studioReduceMotion) private var reduceMotion
    @State private var panelBeforeCommands: StudioPanel?
    @State private var panelBeforeSheet: StudioPanel?
    /// The orchestrator-injected shared P03 asset library (nil pre-wiring).
    @Environment(\.assetLibraryStore) private var assetLibrary
    /// Shared Restream chat connection: the sidebar shows it and the settings
    /// pane edits its credentials (W04 — one instance, one sign-in).
    private var chat: RestreamChat { workspace.runtime.chat.restream }
    @State private var showPreflight = false

    /// W06 first-run gating (persisted by the app): while false, the studio
    /// window presents the setup-guide sheet.
    @Binding private var firstRunCompleted: Bool
    /// W06 just-in-time permission explainer: the kind whose source was just
    /// used without the permission granted, if any.
    @State private var permissionPrompt: PermissionsManager.Kind?

    init(firstRunCompleted: Binding<Bool>) {
        _firstRunCompleted = firstRunCompleted
    }

    // Panel visibility, persisted so the layout restores across launches.
    @AppStorage("studio.showScenesPanel") private var showScenesPanel = true
    @AppStorage("studio.showChatPanel") private var showChatPanel = true
    @AppStorage("studio.showDiagnostics") private var showDiagnostics = true
    /// The settings group shown when the page opens (restored across launches).
    @AppStorage("studio.settingsPane") private var settingsPaneID = StudioSettingsPane.general.rawValue
    /// Height of the layer editor under the monitors (dragged by its handle).
    @AppStorage("studio.layerEditorHeight") private var layerEditorHeight = MainWindowView.defaultLayerEditorHeight
    private static let defaultLayerEditorHeight = 280.0
    /// The scene / selected-layer properties popover of the layer editor.
    @State private var showLayerProperties = false

    /// Keyboard-focus tracking per panel, so dismissing settings returns
    /// focus to wherever it was (W04 acceptance).
    private enum StudioPanel: Hashable {
        case scenes, canvas, chat, settings
    }
    @FocusState private var focusedPanel: StudioPanel?
    @State private var dragStartEditorHeight: Double?
    @State private var panelBeforeSettings: StudioPanel?

    var body: some View {
        studioPanels
        .background(StudioFocusAttachment(coordinator: nativeFocus))
        .background(ManagedStartSheetHost(controller: controller, willPresent: {
            panelBeforeSheet = focusedPanel; nativeFocus.remember("controller-sheet")
        }, didDismiss: {
            focusedPanel = panelBeforeSheet; panelBeforeSheet = nil
            nativeFocus.restore("controller-sheet")
        }))
        .background(StudioControllerEndingReview(coordinator: controller.ending, willPresent: {
            panelBeforeSheet = focusedPanel; nativeFocus.remember("controller-sheet")
        }, didDismiss: {
            focusedPanel = panelBeforeSheet; panelBeforeSheet = nil
            nativeFocus.restore("controller-sheet")
        }))

    }

    private var studioPanels: some View {
        HSplitView {
            if showScenesPanel {
                SceneBrowserView()
                    .studioGlassNavigation()
                    .studioPanelSurface()
                    .frame(minWidth: 180, idealWidth: 220, maxWidth: 320)
                    .focusable()
                    .focused($focusedPanel, equals: .scenes)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Scenes panel")
                    .accessibilitySortPriority(5)
            }
            canvasPanel
                .studioPanelSurface()
                .frame(minWidth: 480)
                .layoutPriority(1)
                .focusable()
                .focused($focusedPanel, equals: .canvas)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Preview and program panel")
                .accessibilitySortPriority(4)
            if showChatPanel {
                ChatSidebarView(coordinator: workspace.runtime.chat)
                    .studioGlassNavigation()
                    .studioPanelSurface()
                    .frame(maxWidth: 420)
                    .focusable()
                    .focused($focusedPanel, equals: .chat)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Chat panel")
                    .accessibilitySortPriority(3)
            }
        }
        .background(StudioShortcutWindowAttachment(shortcuts: shortcuts))
        .studioSheet(isPresented: $session.isPresented) {
            settingsPane
                .frame(width: 900, height: 600)
                .accessibilityLabel("Settings")
                .studioSheet(isPresented: $shortcuts.palettePresented, onDismiss: paletteDidDismiss) {
                    StudioCommandPalette(shortcuts: shortcuts, actions: commandActions)
                }
                .studioSheet(isPresented: $shortcuts.editorPresented, onDismiss: restoreCommandFocus) {
                    StudioShortcutEditor(shortcuts: shortcuts, actions: commandActions)
                }
        }
        .studioSheet(isPresented: Binding(get: { !session.isPresented && shortcuts.palettePresented },
                                    set: { shortcuts.palettePresented = $0 }), onDismiss: paletteDidDismiss) {
            StudioCommandPalette(shortcuts: shortcuts, actions: commandActions)
        }
        .studioSheet(isPresented: Binding(get: { !session.isPresented && shortcuts.editorPresented },
                                    set: { shortcuts.editorPresented = $0 }), onDismiss: restoreCommandFocus) {
            StudioShortcutEditor(shortcuts: shortcuts, actions: commandActions)
        }
        .onChange(of: shortcuts.palettePresented) { _, presented in
            if presented { panelBeforeCommands = focusedPanel; shortcuts.rememberCommandFocus() }
        }
        .onChange(of: shortcuts.editorPresented) { _, presented in
            if presented && panelBeforeCommands == nil { panelBeforeCommands = focusedPanel; shortcuts.rememberCommandFocus() }
        }
        .background {
            // W02 session policy: closing the window while streaming/recording
            // asks in-window instead of silently tearing the outputs down.
            WindowCloseGuard(
                hasActiveOutputs: {
                    controller.outputSessionActive || dispatcher.state.recording.isActive
                },
                stopAllOutputs: {
                    controller.ending.cancelPending()
                    dispatcher.execute(.stopStream)
                    dispatcher.execute(.stopRecording)
                    controller.stopExternalDisplayOutput()
                    controller.stopVirtualCameraOutput()
                    controller.stopSecondaryRecording()
                    for _ in 0..<150 {
                        if !recorder.state.isActive && !controller.outputSessionActive { break }
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                },
                stopPreview: { dispatcher.execute(.stopPreview) })
        }
        .toolbar { panelToggles }
        .onAppear {
            workspace.runtime.chat.restream.autoConnect()
            if !controller.ending.isBound {
                controller.bindEnding(accounts: workspace.runtime.providerAccounts, dispatcher: dispatcher, previewProgram: previewProgram)
            }
            if controller.managedStart == nil { controller.bindManagedStart(accounts: workspace.runtime.providerAccounts) }
            shortcuts.actions = { commandActions }
            shortcuts.onExecute = { action in
                if let command = action.command { dispatcher.execute(command) }
            }
            localControl.interactionBlocked = { [weak workspace] in
                guard let workspace else { return true }
                return !UserDefaults.standard.bool(forKey: "onboarding.hasCompletedFirstRun") || workspace.permissionChoicePending || workspace.isSwitching
            }
            workspace.permissionChoicePending = permissionPrompt != nil
            localControl.bind(to: dispatcher)
            shortcuts.seedScenes(sceneStore.scenes.map { "scene.\($0.id.rawValue.uuidString).select" })
            dispatcher.execute(.startPreview)
            enforceDirectLiveEditing()
            permissions.refresh()
            // G01: attach the shared P03 asset library when the orchestrator
            // has injected it (idempotent; nil pre-wiring).
            if let assetLibrary { imageLayers.attach(assetLibrary: assetLibrary) }
            StudioAutomationEndpoint.shared.markStudioReady(true, for: dispatcher)
        }
        .onDisappear {
            StudioAutomationEndpoint.shared.markStudioReady(false, for: dispatcher)
            controller.managedStart?.cancelAll()
            controller.ending.shutdown()
            controller.stopVirtualCameraOutput()
            controller.stopExternalDisplayOutput()
            dispatcher.macros.cancel()
            localControl.shutdown()
            shortcuts.uninstall()
            shortcuts.actions = { [] }; shortcuts.onExecute = { _ in }
        }
        .alert("Keyboard Command", isPresented: Binding(
            get: { shortcuts.message != nil && !shortcuts.editorPresented },
            set: { if !$0 { shortcuts.message = nil } })) {
            Button("OK") { shortcuts.message = nil }
        } message: { Text(shortcuts.message ?? "") }
        .onChange(of: assetLibrary.map(ObjectIdentifier.init)) { _, _ in
            if let assetLibrary { imageLayers.attach(assetLibrary: assetLibrary) }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
            // Permissions may have changed in System Settings (W06).
            permissions.refresh()
        }
        // W06 first-run setup guide: shown only until completed/skipped.
        .studioSheet(isPresented: Binding(
            get: { !firstRunCompleted },
            set: { if !$0 { firstRunCompleted = true } })) {
            OnboardingView(recorder: recorder) {
                firstRunCompleted = true
            }
            .interactiveDismissDisabled()
        }
        // W06 just-in-time permission explainer: selecting a scene whose
        // source lacks its OS permission explains the purpose and offers the
        // request (or the denied-state repair) instead of a silent black
        // source.
        .studioSheet(item: $permissionPrompt) { kind in
            JustInTimePermissionSheet(kind: kind) {
                permissionPrompt = nil
            }
        }
        .onChange(of: permissionPrompt) { _, prompt in
            workspace.permissionChoicePending = prompt != nil
            if prompt != nil { panelBeforeSheet = focusedPanel; nativeFocus.remember("permission") }
            else { focusedPanel = panelBeforeSheet; panelBeforeSheet = nil; nativeFocus.restore("permission") }
        }
        .onChange(of: firstRunCompleted) { _, complete in
            if complete { focusedPanel = .canvas }
        }
        .onChange(of: showScenesPanel) { _, visible in
            if !visible && focusedPanel == .scenes { focusedPanel = .canvas }
        }
        .onChange(of: showChatPanel) { _, visible in
            if !visible && focusedPanel == .chat { focusedPanel = .canvas }
        }
        .onChange(of: sceneStore.selected) { _, scene in
            promptForMissingSourcePermission(in: scene)
        }
        .onChange(of: dispatcher.state.directLiveEditing) { _, _ in
            enforceDirectLiveEditing()
        }
        .onChange(of: session.isPresented) { _, presented in
            if presented { showLayerProperties = false }
            // Restore the originating panel when the sheet closes.
            if presented {
                panelBeforeSettings = focusedPanel
                nativeFocus.remember("settings")
                focusedPanel = .settings
            } else {
                focusedPanel = panelBeforeSettings
                panelBeforeSettings = nil
                nativeFocus.restore("settings")
            }
        }
        .alert("Stream",
               isPresented: Binding(
                   get: { controller.errorMessage != nil },
                   set: { if !$0 { controller.errorMessage = nil } }),
               presenting: controller.errorMessage) { _ in
            Button("OK") { controller.errorMessage = nil }
        } message: { message in
            Text(message)
        }
    }

    private var commandActions: [StudioPaletteAction] {
        dispatcher.paletteActions(scenes: sceneStore.scenes, sources: sceneStore.sources,
                                  stagedScene: previewProgram.stagedScene)
    }
    private func paletteDidDismiss() {
        if shortcuts.openEditorAfterPalette {
            shortcuts.openEditorAfterPalette = false
            shortcuts.editorPresented = true
        } else { restoreCommandFocus() }
    }
    private func restoreCommandFocus() {
        guard !shortcuts.palettePresented && !shortcuts.editorPresented else { return }
        // A text field may own native focus without its containing panel's
        // FocusState being selected. Preserve nil so the panel fallback does
        // not compete with the native control restored below.
        focusedPanel = panelBeforeCommands
        panelBeforeCommands = nil
        shortcuts.restoreCommandFocus()
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var panelToggles: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button {
                panelVisibility(.scenes).wrappedValue.toggle()
            } label: {
                Label(showScenesPanel ? "Hide Scenes" : "Show Scenes", systemImage: "sidebar.left")
            }
            .help(showScenesPanel ? "Hide the scenes panel" : "Show the scenes panel")
        }

        ToolbarItem(placement: .primaryAction) {
            Button {
                panelVisibility(.chat).wrappedValue.toggle()
            } label: {
                Label(showChatPanel ? "Hide Comments" : "Show Comments", systemImage: "sidebar.right")
            }
            .help(showChatPanel ? "Hide the comments panel" : "Show the comments panel")
        }
    }

    private func panelVisibility(_ panel: StudioPanel) -> Binding<Bool> {
        Binding(get: {
            switch panel {
            case .scenes: showScenesPanel
            case .chat: showChatPanel
            case .canvas: true
            case .settings: session.isPresented
            }
        }, set: { visible in
            nativeFocus.remember("panel-change")
            switch panel {
            case .scenes: showScenesPanel = visible
            case .chat: showChatPanel = visible
            case .settings: session.isPresented = visible
            case .canvas: break
            }
            // Child text/slider controls can own native focus while the
            // container FocusState is nil. Preserve a surviving native control,
            // or deliberately choose the canvas if that control was removed.
            nativeFocus.restore("panel-change", fallback: { focusedPanel = .canvas })
        })
    }

    /// The studio has one screen, so edits must reach program as they are
    /// made. An external controller that switches the staged mode back on is
    /// overruled here (validation fixtures keep driving the model directly).
    private func enforceDirectLiveEditing() {
        #if !STREAM_NATIVE_VALIDATION
        if !dispatcher.state.directLiveEditing { dispatcher.execute(.setDirectLiveEditing(true)) }
        #endif
    }

    // MARK: - Settings page (W04)

    private var settingsPaneSelection: Binding<StudioSettingsPane> {
        Binding(get: { StudioSettingsPane(rawValue: settingsPaneID) ?? .general },
                set: { settingsPaneID = $0.rawValue })
    }

    private var settingsPane: some View {
        StudioSettingsPage(selection: settingsPaneSelection,
                           session: session,
                           shortcuts: shortcuts,
                           chat: chat,
                           showPreflight: $showPreflight,
                           showStatusStrip: $showDiagnostics,
                           onClose: { dispatcher.execute(.closeSettings) },
                           onResetLayout: resetPanelLayout,
                           addGuestLayout: { scene in
                               if let error = dispatcher.execute(.insertScene(scene)).error {
                                   shortcuts.message = error.description
                               }
                           })
    }

    /// General group action: back to the default studio layout.
    private func resetPanelLayout() {
        showScenesPanel = true
        showChatPanel = true
        showDiagnostics = true
        layerEditorHeight = Self.defaultLayerEditorHeight
    }

    /// W06 just-in-time gating: when the selected scene starts using a source
    /// whose OS permission is missing, surface the explainer sheet (purpose
    /// copy + request/repair). Never during first run — the onboarding flow
    /// owns those prompts — and one prompt at a time.
    private func promptForMissingSourcePermission(in scene: Scene?) {
        guard firstRunCompleted, permissionPrompt == nil, let scene else { return }
        let layout = scene.layout
        if layout.usesCamera, permissions.status(for: .camera) != .granted {
            permissionPrompt = .camera
        } else if layout.usesScreen, permissions.status(for: .screenCapture) != .granted {
            permissionPrompt = .screenCapture
        }
    }

    // MARK: - Scenes panel
    //
    // The scenes column is the S02 scene browser (SceneBrowserView.swift,
    // issue #70): thumbnails, folders, drag-to-reorder, locks, search, and
    // list/grid modes. Keyboard mappings use scene UUIDs so browser reorder
    // and rename preserve every configured binding.

    // MARK: - Canvas panel

    private var canvasPanel: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                monitorsRow
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .layoutPriority(1)
                layerEditorResizeHandle(available: proxy.size.height)
                layerEditor
                    .frame(height: fittedLayerEditorHeight(available: proxy.size.height))
                if showStatusStrip {
                    Divider()
                    statusStrip
                }
                Divider()
                transportBar
                    .background { StudioGlassBackdrop(shape: Rectangle()) }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }

    // MARK: - Layer editor

    /// The layer editor never takes more than half the column, so the
    /// monitors and transport stay usable at the smallest window size.
    private func fittedLayerEditorHeight(available: CGFloat) -> CGFloat {
        let ceiling = max(Self.minimumLayerEditorHeight, available * 0.5)
        return min(max(layerEditorHeight, Self.minimumLayerEditorHeight), ceiling)
    }
    private static let minimumLayerEditorHeight = 120.0

    /// Drag to trade height between the monitors and the layer editor; the
    /// named accessibility actions do the same in steps.
    private func layerEditorResizeHandle(available: CGFloat) -> some View {
        let ceiling = max(Self.minimumLayerEditorHeight, available * 0.5)
        func resize(to height: Double) {
            layerEditorHeight = min(max(height, Self.minimumLayerEditorHeight), ceiling)
        }
        return LayerEditorResizeGrip(onChanged: { upward in
            let start = dragStartEditorHeight ?? fittedLayerEditorHeight(available: available)
            dragStartEditorHeight = start
            resize(to: start + upward)
        }, onEnded: { dragStartEditorHeight = nil })
            .frame(maxWidth: .infinity)
            .frame(height: 7)
            .overlay { Divider().allowsHitTesting(false) }
            .accessibilityElement()
            .accessibilityLabel("Layer editor height")
            .accessibilityValue("\(Int(fittedLayerEditorHeight(available: available))) points")
            .accessibilityAction(named: "Taller") { resize(to: fittedLayerEditorHeight(available: available) + 40) }
            .accessibilityAction(named: "Shorter") { resize(to: fittedLayerEditorHeight(available: available) - 40) }
    }

    /// The layer editor under the screen: the S03 layer outline (z-order,
    /// groups, visibility, locks, add/remove/rename/duplicate). The scene and
    /// selected-layer properties open from its Properties button.
    private var layerEditor: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Layers")
                    .studioTextStyle(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                let profile = dispatcher.state.activeProfile
                Button {
                    dispatcher.execute(.openSettings(.video))
                } label: {
                    Label(canvasLabel(for: profile), systemImage: "aspectratio")
                }
                .help("Change the final Program frame size and orientation")
                Button {
                    showLayerProperties.toggle()
                } label: {
                    Label("Properties", systemImage: "slider.horizontal.3")
                }
                .help("Edit the scene and the selected layer")
                .studioPopover(isPresented: $showLayerProperties, arrowEdge: .top) {
                    layerInspector
                        .frame(width: 420, height: 520)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            Divider()
            LayerPanelView()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Layer editor")
    }

    private func canvasLabel(for profile: OutputProfile) -> String {
        let width = profile.canvasWidth, height = profile.canvasHeight
        let dimensions = "\(width) × \(height)"
        if width * 9 == height * 16 { return "16:9 · \(dimensions)" }
        if width * 16 == height * 9 { return "9:16 · \(dimensions)" }
        if width == height { return "1:1 · \(dimensions)" }
        return "Canvas · \(dimensions)"
    }

    // MARK: - Program monitor

    // MARK: - Preview / program monitors (W03)

    /// S04 (issue #72): the monitor carries the canvas-interaction overlay —
    /// click/marquee selection, drag/resize/rotate handles, snap guides, and
    /// keyboard nudging — drawn in SwiftUI over the image only, so the chrome
    /// never reaches the composed output.
    private var monitorsRow: some View {
        liveMonitor
            // G01 (issue #81): Finder drag/drop of an image file (PNG/JPEG/
            // HEIF/TIFF/PDF) onto the monitor adds an image layer to the
            // scene — the drop half of the add-asset acceptance (the file
            // sheet is in ImageLayerSectionView). Only image/PDF UTIs
            // activate the drop; the import pipeline validates the rest.
            .onDrop(of: [.image, .pdf], isTargeted: nil) { providers in
                handleImageFileDrop(providers)
            }
    }

    /// The one screen: the program output, edited in place. Annotation
    /// strokes are preview chrome until "In Program" is on, so while a tool
    /// is drawing off air the monitor shows that chrome and says so.
    private var liveMonitor: some View {
        let annotations = dispatcher.state.annotations
        let annotatingOffAir = annotations.activeTool != nil && !annotations.stagedInProgram
        let isLive = dispatcher.state.stream.isLive
        return PreviewView(
            image: annotatingOffAir ? controller.previewImage : controller.programImage,
            label: annotatingOffAir ? "ANNOTATING · NOT ON AIR" : "PROGRAM",
            accent: annotatingOffAir ? .yellow : (isLive ? .red : Color.secondary.opacity(0.3)),
            isHighlighted: annotatingOffAir || isLive,
            placeholder: controller.isPreviewing ? "Waiting for sources…" : "Preview off",
            canvasSize: dispatcher.state.activeProfile.canvasSize
        ) { imageRect in
            CanvasInteractionView(
                imageRect: imageRect,
                canvasSize: dispatcher.state.activeProfile.canvasSize)
        }
    }

    // MARK: - Status strip

    /// True while the recorder or a rejected command has something to say.
    private var hasStatusNotice: Bool {
        dispatcher.lastRejection != nil || recorder.state.isActive
            || recorder.lastRecordingURL != nil || recorder.lastPartialRecordingURL != nil
            || recorder.warning != nil || recorder.lastError != nil
    }

    /// The strip appears for the live stats (a Diagnostics setting) and
    /// always for recorder status and rejected commands.
    private var showStatusStrip: Bool { showDiagnostics || hasStatusNotice }

    /// Live uplink health + recording status (W02 session states); this strip
    /// never opens a separate window. Rejected W05 commands surface here
    /// transiently (the dispatcher auto-clears the notice after a few
    /// seconds) — visible but never modal. Full diagnostics live in
    /// Settings › Diagnostics.
    private var statusStrip: some View {
        HStack(spacing: 16) {
            if showDiagnostics { StatsHUDView(stream: controller) }

            if let rejection = dispatcher.lastRejection {
                Label("\(rejection.command): \(rejection.message)",
                      systemImage: "exclamationmark.octagon.fill")
                    .foregroundStyle(.orange)
                    .studioTextStyle(.caption)
                    .lineLimit(1)
                    .id(rejection.sequence)
                    .transition(.opacity)
            }

            Spacer()

            if recorder.state == .preparing {
                Label(recorder.countdownRemaining > 0 ? "Recording in \(recorder.countdownRemaining)…" : "Preparing recording…", systemImage: "record.circle")
                    .foregroundStyle(.orange)
                    .studioTextStyle(.callout, weight: .semibold)
            } else if recorder.state.isRecording {
                Label("Recording", systemImage: "record.circle")
                    .foregroundStyle(.red)
                    .studioTextStyle(.callout, weight: .semibold)
            } else if recorder.state == .paused {
                Label("Recording paused", systemImage: "pause.circle")
                    .foregroundStyle(.orange)
                    .studioTextStyle(.callout, weight: .semibold)
            } else if recorder.state == .stopping {
                Label("Stopping…", systemImage: "record.circle")
                    .foregroundStyle(.orange)
                    .studioTextStyle(.callout, weight: .semibold)
            }
            if let url = recorder.lastRecordingURL {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } label: {
                    Label(url.lastPathComponent, systemImage: "film")
                        .lineLimit(1)
                }
                .help("Reveal the finished recording in Finder")
            }
            if let warning = recorder.warning {
                Label(warning, systemImage: "externaldrive.badge.exclamationmark")
                    .foregroundStyle(.orange)
                    .studioTextStyle(.caption)
                    .lineLimit(1)
                    .help(warning)
            }
            if let url = recorder.lastPartialRecordingURL {
                Button("Reveal partial recording") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                .help("Preserved fragments may be readable; arbitrary damaged files cannot be recovered.")
            }
            if let error = recorder.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .studioTextStyle(.caption)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - G01 image drops (issue #81)

    /// Adds an image layer to the staged scene from a dropped image file.
    /// The import pipeline validates the format (an unsupported/undecodable
    /// file surfaces its reason in the window's error alert, never reaches a
    /// scene); the new layer lands as a bottom-right logo-style bug the user
    /// repositions on canvas.
    private func handleImageFileDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }) else { return false }
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            guard let url else { return }
            Task { @MainActor in
                switch await imageLayers.importImage(at: url) {
                case .failure(let error):
                    controller.errorMessage = error.message
                case .success(let payload):
                    guard var scene = previewProgram.stagedScene else { return }
                    let layer = LayerNode(
                        name: url.deletingPathExtension().lastPathComponent,
                        payload: .image(payload),
                        transform: LayerTransform(
                            position: GraphPoint(x: 0.98, y: 0.98),
                            size: GraphSize(width: 0.2, height: 0.2),
                            anchor: .bottomRight))
                    scene.layers.append(layer)
                    dispatcher.execute(.updateScene(scene))
                    imageLayers.noteUsage(of: payload, from: layer.id)
                }
            }
        }
        return true
    }

    // MARK: - Scene and layer properties

    /// Edits apply to the program scene as they are made. Each section shows
    /// itself for the selected layer it applies to.
    private var layerInspector: some View {
        Form {
            if let scene = previewProgram.stagedScene {
                if sceneStore.selectedLayerIDs.count == 1,
                   let camera = scene.layers.first(where: { sceneStore.selectedLayerIDs.contains($0.id) && $0.payload.isCamera }) {
                    Section(camera.name) {
                        CameraCornerRadiusControl(sceneID: scene.id, camera: camera,
                                                  canvasSize: dispatcher.state.activeProfile.canvasSize)
                    }
                }
                Section("Scene") {
                    Picker("Layout", selection: layoutBinding(for: scene)) {
                        ForEach(SceneLayout.allCases, id: \.self) { layout in
                            Text(layout.displayName).tag(layout)
                        }
                    }
                    if scene.layout == .screenPlusCam {
                        Picker("Camera corner", selection: pipCornerBinding(for: scene)) {
                            Text("Top Left").tag(PIPCorner.topLeft)
                            Text("Top Right").tag(PIPCorner.topRight)
                            Text("Bottom Left").tag(PIPCorner.bottomLeft)
                            Text("Bottom Right").tag(PIPCorner.bottomRight)
                        }
                        Slider(value: pipScaleBinding(for: scene), in: 0.10...0.40) {
                            Text("Camera size")
                        }
                    }
                }
            }
            // S08 (issue #99): the staged scene's media entry/exit policy
            // and opt-in audio snapshot — applied when it becomes program.
            SceneBehaviorSectionView()
            // S09 (issue #100): the staged scene's transition override —
            // rendered only on Take (program). The project default is in
            // Settings › Transitions.
            TransitionSettingsSectionView(scope: .stagedScene)
            // G02 (issue #110): text/title editing for the selected text
            // layer — content, the full style surface, timed/fly-in
            // visibility, templates, and reusable title-style presets.
            TextLayerSectionView()
            // G08 (issue #115): browser/local-HTML widget configuration for
            // the selected web layer — URL or asset, viewport/fps, CSS
            // overrides, audio route, scene-entry refresh, runtime state.
            WebOverlaySectionView()
            // G01 (issue #81): image/logo layers — add from a file sheet or
            // a Finder drop, replace the selected image layer's asset, and
            // the fit/fill content mode. P03 asset registration/usage is
            // live once the shared AssetLibraryStore is injected.
            ImageLayerSectionView(coordinator: imageLayers)
            // G03 (issue #106): layer styling for the selected layer —
            // masks, borders, shadows, opacity, perspective (staged scene
            // content), plus reusable style presets.
            LayerStyleSectionView()
            // E01 (issue #101): per-source framing/picture adjustments for
            // the selected layer — layer overrides (staged scene content)
            // versus bound-source defaults (project-level), plus presets.
            SourceEffectsSectionView()
            // E03 (issue #164): capability-gated person-segmentation
            // background blur/replacement for the selected camera layer —
            // same override/defaults scopes, plus live segmentation status.
            BackgroundEffectsSectionView()
            // E05 (issue #109): capability-gated hardware camera controls
            // (focus/exposure/white-balance modes) and macOS reactions.
            CameraControlsSectionView()
        }
        .formStyle(.grouped)
    }

    private func layoutBinding(for scene: Scene) -> Binding<SceneLayout> {
        Binding(
            get: { scene.layout },
            set: { newLayout in
                var updated = scene
                updated.layout = newLayout
                dispatcher.execute(.updateScene(updated))
            })
    }

    private func pipCornerBinding(for scene: Scene) -> Binding<PIPCorner> {
        Binding(
            get: { scene.pipCorner },
            set: { corner in
                var updated = scene
                updated.pipCorner = corner
                dispatcher.execute(.updateScene(updated))
            })
    }

    private func pipScaleBinding(for scene: Scene) -> Binding<Double> {
        Binding(
            get: { scene.pipScale },
            set: { scale in
                var updated = scene
                updated.pipScale = scale
                dispatcher.execute(.updateScene(updated))
            })
    }

    // MARK: - Transport bar

    /// Every button routes through the W05 dispatcher and every label reads
    /// the published `StudioState` — this bar is the reference subscriber.
    private var transportBar: some View {
        StudioControlRow(accessibilityLabel: "Recording and streaming controls") {
            // Record, Preview and Go Live carry titles; the secondary
            // recording controls are icons so the bar fits the narrowest
            // canvas without scrolling.
            HStack(spacing: 12) {
                Button {
                    dispatcher.execute(recorder.canStop
                                       ? .stopRecording : .startRecording)
                } label: {
                    Label(recorder.canStop ? "Stop Recording"
                          : dispatcher.state.recording == .stopping ? "Stopping…" : "Record",
                          systemImage: dispatcher.state.recording.isRecording ? "stop.circle.fill" : "record.circle")
                }
                .tint(dispatcher.state.recording.isRecording ? .red : nil)
                .disabled(dispatcher.state.recording == .stopping)

                Button {
                    dispatcher.execute(recorder.state == .paused ? .resumeRecording : .pauseRecording)
                } label: {
                    Label(recorder.state == .paused ? "Resume" : "Pause", systemImage: recorder.state == .paused ? "play.fill" : "pause.fill")
                }
                .labelStyle(.iconOnly)
                .help(recorder.state == .paused ? "Resume recording" : "Pause recording")
                .disabled(recorder.state != .recording && recorder.state != .paused)

                Button("New File", systemImage: "doc.badge.plus") {
                    dispatcher.execute(.startNewRecordingFile)
                }
                .labelStyle(.iconOnly)
                .help("Continue recording in a new file")
                .disabled(!dispatcher.canExecute(.startNewRecordingFile))

                RecordingOptionsView(recorder: recorder)
                RecordingLibraryView(recorder: recorder, openRequest: $workspace.showRecordingLibrary) { title in
                    dispatcher.execute(.addRecordingMarker(title))
                }

                Button {
                    dispatcher.execute(dispatcher.state.preview == .active
                                       ? .stopPreview : .startPreview)
                } label: {
                    Label(dispatcher.state.preview == .active ? "Stop Preview" : "Preview",
                          systemImage: dispatcher.state.preview == .active ? "eye.slash" : "eye")
                }
                .help(dispatcher.state.preview == .active
                      ? "Stop the on-screen preview (an active stream or recording keeps running)"
                      : "Start the on-screen preview")

                Spacer()

                streamStatusBadge
                if controller.isRehearsing {
                    Label("LOCAL REHEARSAL", systemImage: "record.circle").foregroundStyle(.orange)
                }
                goLiveButton
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .animation(reduceMotion ? nil : .default, value: dispatcher.state.stream)
        }
    }

    /// The streaming session status: LIVE only on an acknowledged publish;
    /// connecting / reconnecting / stopping / failed are each distinct (W02).
    @ViewBuilder
    private var streamStatusBadge: some View {
        switch dispatcher.state.stream {
        case .idle:
            EmptyView()
        case .live:
            badge("LIVE", color: .red)
        case .connecting:
            badge("CONNECTING", color: .yellow)
        case .reconnecting(let reason):
            badge("RECONNECTING", color: .orange)
                .help("Connection lost — \(reason)")
        case .stopping:
            badge("STOPPING", color: .secondary)
        case .failed(let message):
            badge("FAILED", color: .red)
                .help(message)
        }
    }

    private func badge(_ text: String, color: Color) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(text)
                .studioTextStyle(.headline)
                .foregroundStyle(color)
        }
        .transition(.opacity)
    }

    /// One button per streaming session state: Go Live from idle/failed,
    /// cancel while connecting, End Stream while live/reconnecting.
    @ViewBuilder
    private var goLiveButton: some View {
        Group {
            switch dispatcher.state.stream {
            case .idle, .failed:
                Button {
                    dispatcher.execute(.startStream)
                } label: {
                    Text(dispatcher.state.stream == .idle ? "Public Go Live" : "Retry Public Go Live")
                }
                .tint(.green)
            case .connecting:
                Button {
                    dispatcher.execute(.stopStream)
                } label: {
                    Text("Cancel")
                }
                .tint(.orange)
            case .live, .reconnecting:
                Button {
                    dispatcher.execute(.stopStream)
                } label: {
                    Text("End Stream")
                }
                .tint(.red)
            case .stopping:
                Button {} label: {
                    Text("Stopping…")
                }
                .disabled(true)
            }
        }
        .studioTextStyle(.headline)
        .frame(minWidth: 120)
        .modifier(StudioGlassButtonStyle(prominent: true))
        .controlSize(.large)
        .disabled(controller.isRehearsing)
    }
}

// MARK: - Layer editor resize grip

/// The draggable edge between the monitors and the layer editor. An AppKit
/// view tracks the mouse itself, so the drag keeps following the pointer
/// outside the 7-point strip and the resize cursor comes from cursor rects.
private struct LayerEditorResizeGrip: NSViewRepresentable {
    /// Points dragged upward from where the drag began.
    var onChanged: (CGFloat) -> Void
    var onEnded: () -> Void

    func makeNSView(context: Context) -> GripView { GripView() }
    func updateNSView(_ view: GripView, context: Context) {
        view.onChanged = onChanged
        view.onEnded = onEnded
    }

    final class GripView: NSView {
        var onChanged: (CGFloat) -> Void = { _ in }
        var onEnded: () -> Void = {}
        private var startY: CGFloat?

        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeUpDown) }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { startY = event.locationInWindow.y }
        override func mouseDragged(with event: NSEvent) {
            guard let startY else { return }
            onChanged(event.locationInWindow.y - startY)
        }
        override func mouseUp(with event: NSEvent) {
            startY = nil
            onEnded()
        }
    }
}

// MARK: - Transition settings (S09, issue #100)

@MainActor private struct ManagedStartSheetHost: View {
    @ObservedObject var controller: StreamController
    let willPresent: () -> Void
    let didDismiss: () -> Void
    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .studioSheet(isPresented: Binding(
                get: { controller.managedStartHasEntries },
                set: { if !$0 { controller.managedStart?.cancelAll() } }), onDismiss: {
                    controller.managedStart?.cancelAll(); didDismiss()
                }) {
                    if let coordinator = controller.managedStart { ManagedYouTubeStartReviewView(coordinator: coordinator) }
                }
            .onChange(of: controller.managedStartHasEntries) { _, presented in
                if presented { willPresent() }
            }
    }
}

/// The transition pickers: the PROJECT default transition (Settings ›
/// Transitions) and the STAGED scene's override in the layer editor
/// ("Inherit Default" = none).
/// Every edit routes through the dispatcher — the override is staged scene
/// content (Takes/reverts/undoes like any edit), the default is
/// project-level and applies immediately. Transitions render only on Take
/// (program); the preview monitor always cuts to the staged scene.
struct TransitionSettingsSectionView: View {
    /// Which of the two transition configurations this section edits.
    enum Scope { case projectDefault, stagedScene }
    let scope: Scope
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher
    @EnvironmentObject private var sceneStore: SceneStore
    @EnvironmentObject private var previewProgram: PreviewProgramModel

    /// The scene-override picker's inherit sentinel (an optional
    /// `SceneTransitionStyle` tag: nil = inherit the project default).
    var body: some View {
        if scope == .projectDefault {
            Section {
                transitionEditor(defaultTransitionBinding, includeStyle: true)
            } header: {
                Text("Default Transition")
            } footer: {
                Text("Used when switching scenes by every scene without its own transition. Override it per scene in the layer editor.")
            }
        } else if let scene = previewProgram.stagedScene {
            Section("Scene Transition") {
                Picker("Type", selection: overrideStyleBinding(for: scene)) {
                    Text("Default (\(sceneStore.defaultTransition.style.displayName))")
                        .tag(SceneTransitionStyle?.none)
                    ForEach(SceneTransitionStyle.allCases, id: \.self) { style in
                        Text(style.displayName).tag(SceneTransitionStyle?.some(style))
                    }
                }
                if scene.transition != nil {
                    transitionEditor(sceneTransitionBinding(for: scene),
                                     includeStyle: false)
                }
            }
        }
    }

    // MARK: Bindings

    private var defaultTransitionBinding: Binding<SceneTransition> {
        Binding(
            get: { sceneStore.defaultTransition },
            set: { dispatcher.execute(.setDefaultTransition($0)) })
    }

    /// The staged scene's override STYLE: nil tag = inherit (clears the
    /// override); a style keeps the existing override's settings when the
    /// style is unchanged, else seeds from the project default so the
    /// override starts from familiar values.
    private func overrideStyleBinding(for scene: Scene) -> Binding<SceneTransitionStyle?> {
        Binding(
            get: { scene.transition?.style },
            set: { style in
                guard let style else {
                    dispatcher.execute(.setSceneTransition(nil, in: nil))
                    return
                }
                if let existing = scene.transition, existing.style == style { return }
                let fallback = sceneStore.defaultTransition
                var transition = SceneTransition(style: style,
                                                 durationSeconds: fallback.durationSeconds,
                                                 direction: fallback.direction,
                                                 dipColorHex: fallback.dipColorHex)
                if style == .stinger {
                    transition.stingerCutPointSeconds = fallback.stingerCutPointSeconds
                    transition.stingerVolume = fallback.stingerVolume
                }
                dispatcher.execute(.setSceneTransition(transition, in: nil))
            })
    }

    private func sceneTransitionBinding(for scene: Scene) -> Binding<SceneTransition> {
        Binding(
            get: { scene.transition ?? sceneStore.defaultTransition },
            set: { dispatcher.execute(.setSceneTransition($0, in: nil)) })
    }

    // MARK: Editor

    /// The style-specific options for one transition configuration.
    @ViewBuilder
    private func transitionEditor(_ transition: Binding<SceneTransition>,
                                  includeStyle: Bool) -> some View {
        if includeStyle {
            Picker("Type", selection: transition.style) {
                ForEach(SceneTransitionStyle.allCases, id: \.self) { style in
                    Text(style.displayName).tag(style)
                }
            }
        }
        switch transition.wrappedValue.style {
        case .cut:
            EmptyView()
        case .layerMotion:
            durationSlider(transition)
            Picker("Easing", selection: transition.motionEasing) {
                ForEach(MotionEasing.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Picker("Unmatched Layers", selection: transition.motionFallback) {
                Text("Cut").tag(MotionFallback.cut)
                Text("Dissolve").tag(MotionFallback.dissolve)
            }
            Text("Duplicate a layer or share its Motion ID across scenes. Ambiguous identities and incompatible source/mask changes use the selected fallback.")
                .studioTextStyle(.caption).foregroundStyle(.studioSecondary)
        case .dissolve, .dipToColor, .wipe, .slide:
            durationSlider(transition)
            if transition.wrappedValue.style == .dipToColor {
                ColorPicker("Dip Color", selection: dipColorBinding(transition),
                            supportsOpacity: false)
            }
            if transition.wrappedValue.style == .wipe
                || transition.wrappedValue.style == .slide {
                Picker("Direction", selection: transition.direction) {
                    ForEach(TransitionDirection.allCases, id: \.self) { direction in
                        Text(direction.displayName).tag(direction)
                    }
                }
            }
        case .stinger:
            stingerEditor(transition)
        }
    }

    private func durationSlider(_ transition: Binding<SceneTransition>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Slider(value: transition.durationSeconds, in: 0.1...3.0, step: 0.05) {
                Text("Duration")
            }
            Text("Duration: \(transition.wrappedValue.durationSeconds, format: .number.precision(.fractionLength(2))) s")
                .studioTextStyle(.caption)
                .foregroundStyle(.studioSecondary)
        }
    }

    private func dipColorBinding(_ transition: Binding<SceneTransition>) -> Binding<Color> {
        Binding(
            get: {
                let components = HexColor.components(transition.wrappedValue.dipColorHex)
                return Color(NSColor(calibratedRed: components.red,
                                     green: components.green,
                                     blue: components.blue,
                                     alpha: 1))
            },
            set: { color in
                let nsColor = NSColor(color).usingColorSpace(.deviceRGB) ?? .black
                transition.wrappedValue.dipColorHex =
                    HexColor.string(red: Double(nsColor.redComponent),
                                    green: Double(nsColor.greenComponent),
                                    blue: Double(nsColor.blueComponent))
            })
    }

    /// The stinger options: the video file (security-scoped bookmark, the
    /// A02 media-source pattern), the cut point (seconds from playback
    /// start at which the scene swaps under the mask), and its audio
    /// volume in the mix.
    @ViewBuilder
    private func stingerEditor(_ transition: Binding<SceneTransition>) -> some View {
        HStack {
            Text(transition.wrappedValue.stingerFileName ?? "No stinger file")
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(transition.wrappedValue.stingerFileName == nil
                                 ? .secondary : .primary)
            Spacer()
            Button("Choose…") { pickStingerFile(transition) }
            if transition.wrappedValue.hasStingerMedia {
                Button("Clear") {
                    var updated = transition.wrappedValue
                    updated.clearStingerMedia()
                    transition.wrappedValue = updated
                }
            }
        }
        VStack(alignment: .leading, spacing: 2) {
            Slider(value: transition.stingerCutPointSeconds, in: 0...5.0, step: 0.1) {
                Text("Cut Point")
            }
            Text("Cut point: \(transition.wrappedValue.stingerCutPointSeconds, format: .number.precision(.fractionLength(1))) s into the stinger")
                .studioTextStyle(.caption)
                .foregroundStyle(.studioSecondary)
        }
        VStack(alignment: .leading, spacing: 2) {
            Slider(value: transition.stingerVolume, in: 0...2.0, step: 0.05) {
                Text("Stinger Volume")
            }
            Text("Stinger volume: \(transition.wrappedValue.stingerVolume, format: .number.precision(.fractionLength(2)))")
                .studioTextStyle(.caption)
                .foregroundStyle(.studioSecondary)
        }
        if !transition.wrappedValue.hasStingerMedia {
            Text("Without a stinger file the Take falls back to a plain dissolve.")
                .studioTextStyle(.caption)
                .foregroundStyle(.orange)
        }
    }

    /// Picks the stinger video and stores its security-scoped bookmark (the
    /// sandboxed access grant), exactly like A02 media sources.
    private func pickStingerFile(_ transition: Binding<SceneTransition>) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .video, .quickTimeMovie, .mpeg4Movie]
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Stinger"
        guard panel.runModal() == .OK, let url = panel.url,
              let payload = MediaSourceFactory.payload(forPickedFile: url) else { return }
        var updated = transition.wrappedValue
        updated.stingerBookmarkData = payload.bookmarkData
        updated.stingerAssetIdentifier = nil
        updated.stingerFileName = payload.fileName
        transition.wrappedValue = updated
    }
}
