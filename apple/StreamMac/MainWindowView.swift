import AppKit
import SwiftUI
import StreamCore
import UniformTypeIdentifiers

/// The studio window shows the scene browser, Program monitor, and inspector.
/// Each scene's disclosure opens its layer list and actions in the sidebar.
/// Selecting a scene sends it to Program through the command dispatcher.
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
    /// Corner radius of the program screen.
    private static let monitorCornerRadius: CGFloat = 12
    @State private var noticeText: String?
    @State private var noticeID = UUID()

    private enum InspectorTab: String, CaseIterable {
        case chat = "Chat"
        case video = "Video"
        case audio = "Audio"
        case library = "Library"
    }
    @State private var inspectorTab = InspectorTab.chat
    @Namespace private var inspectorTabSelection
    @FocusState private var focusedInspectorTab: InspectorTab?
    @FocusState private var goLiveFocused: Bool
    /// The scene / selected-layer properties popover of the layer editor.
    @State private var showLayerProperties = false
    @State private var imagePickerPresented = false
    @State private var monitorDropTargeted = false

    /// Keyboard-focus tracking per panel, so dismissing settings returns
    /// focus to wherever it was (W04 acceptance).
    private enum StudioPanel: Hashable {
        case scenes, canvas, chat, settings
    }
    @FocusState private var focusedPanel: StudioPanel?
    private enum StreamConfirmation {
        case start, end

        var title: String { self == .start ? "Go live?" : "End the stream?" }
        var actionTitle: String { self == .start ? "Go Live" : "End Stream" }
        var message: String {
            self == .start ? "Studio will start publishing to your enabled destinations."
                           : "Studio will stop sending your live feed to all active destinations."
        }
    }
    @State private var streamConfirmation: StreamConfirmation?
    @State private var showLayerEditor = false
    @State private var panelBeforeSettings: StudioPanel?

    var body: some View {
        studioPanels
        .alert(streamConfirmation?.title ?? "", isPresented: Binding(
            get: { streamConfirmation != nil },
            set: { if !$0 { streamConfirmation = nil } }
        ), presenting: streamConfirmation) { confirmation in
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
            Button(confirmation.actionTitle, role: confirmation == .end ? .destructive : nil) {
                dispatcher.execute(confirmation == .start ? .startStream : .stopStream)
            }
        } message: { confirmation in
            Text(confirmation.message)
        }
        .background(StudioFocusAttachment(coordinator: nativeFocus))
        .background(ManagedStartSheetHost(controller: controller, willPresent: {
            panelBeforeSheet = focusedPanel; nativeFocus.remember("controller-sheet")
        }, didDismiss: {
            let panel = panelBeforeSheet; panelBeforeSheet = nil
            nativeFocus.restore("controller-sheet", fallback: { focusedPanel = panel })
        }))
        .background(StudioControllerEndingReview(coordinator: controller.ending, willPresent: {
            panelBeforeSheet = focusedPanel; nativeFocus.remember("controller-sheet")
        }, didDismiss: {
            let panel = panelBeforeSheet; panelBeforeSheet = nil
            nativeFocus.restore("controller-sheet", fallback: { focusedPanel = panel })
        }))

    }

    private var studioPanels: some View {
        StudioWindowSplit(
            scenesVisible: panelVisibility(.scenes),
            inspectorVisible: panelVisibility(.chat),
            newScene: {
                dispatcher.execute(.addScene)
            },
            newFolder: { dispatcher.execute(.addSceneFolder(named: nil)) },
            sidebar: SceneBrowserView(openLayerEditor: { showLayerEditor = true },
                                      openProperties: { showLayerProperties = true },
                                      importImage: { url, id in await addImageLayer(from: url, to: id) })
                .studioPanelSurface()
                .focusable()
                .focused($focusedPanel, equals: .scenes)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Scenes panel")
                .accessibilitySortPriority(5),
            canvas: canvasPanel
                .studioPanelSurface()
                .focusable()
                .focused($focusedPanel, equals: .canvas)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Program panel")
                .accessibilitySortPriority(4),
            inspector: inspectorContent
                .studioPanelSurface()
                .focusable()
                .focused($focusedPanel, equals: .chat)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Studio inspector")
                .accessibilitySortPriority(3),
            transport: transportControls,
            onVisibilityTransitionFinished: {
                // Child text/slider controls can own native focus while the
                // container FocusState is nil. Preserve a surviving native control,
                // or deliberately choose the canvas if that control was collapsed.
                nativeFocus.restore("panel-change", fallback: { focusedPanel = .canvas })
            }
        )
        .ignoresSafeArea(.container, edges: .top)
        .onDrop(of: [.streamShow, .fileURL], isTargeted: nil) { workspace.acceptPackageDrop($0) }
        .studioSheet(isPresented: $showLayerEditor) {
            VStack(alignment: .trailing) {
                LayerPanelView { imagePickerPresented = true }
                    .fileImporter(isPresented: $imagePickerPresented, allowedContentTypes: ImageAssetClassifier.allowedContentTypes) { result in
                        if case .success(let url) = result { Task { await addImageLayer(from: url) } }
                    }
                Button("Done") { showLayerEditor = false }.padding(12)
            }
            .frame(width: 420, height: 520)
        }
        .studioSheet(isPresented: $showLayerProperties) {
            VStack(alignment: .trailing) {
                layerInspector
                Button("Done") { showLayerProperties = false }.padding(12)
            }
            .frame(width: 420, height: 520)
        }
        .background(StudioShortcutWindowAttachment(shortcuts: shortcuts))
        .background(settingsWindowBackground)
        .studioSheet(isPresented: mainPalettePresented, onDismiss: paletteDidDismiss) {
            StudioCommandPalette(shortcuts: shortcuts, actions: commandActions)
        }
        .studioSheet(isPresented: mainEditorPresented, onDismiss: restoreCommandFocus) {
            StudioShortcutEditor(shortcuts: shortcuts, actions: commandActions)
        }
        .onChange(of: shortcuts.palettePresented) { _, presented in
            if presented {
                shortcuts.rememberCommandFocus()
                if shortcuts.commandSheetTarget == .main { panelBeforeCommands = focusedPanel }
            }
        }
        .onChange(of: shortcuts.editorPresented) { _, presented in
            if presented {
                shortcuts.rememberCommandFocus()
                if shortcuts.commandSheetTarget == .main && panelBeforeCommands == nil { panelBeforeCommands = focusedPanel }
            }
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
        .onAppear {
            workspace.runtime.chat.restream.autoConnect()
            if !controller.ending.isBound {
                controller.bindEnding(accounts: workspace.runtime.providerAccounts, dispatcher: dispatcher, previewProgram: previewProgram)
            }
            if controller.managedStart == nil { controller.bindManagedStart(accounts: workspace.runtime.providerAccounts) }
            shortcuts.actions = { commandActions }
            shortcuts.onExecute = { action in
                if let command = action.command { performStudioCommand(command) }
            }
            let currentWorkspace = workspace
            localControl.interactionBlocked = { [weak currentWorkspace] in
                guard let currentWorkspace else { return true }
                return !UserDefaults.standard.bool(forKey: "onboarding.hasCompletedFirstRun") || currentWorkspace.permissionChoicePending || currentWorkspace.isSwitching || currentWorkspace.packageBusy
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
            else {
                let panel = panelBeforeSheet; panelBeforeSheet = nil
                nativeFocus.restore("permission", fallback: { focusedPanel = panel })
            }
        }
        .onChange(of: firstRunCompleted) { _, complete in
            if complete { focusedPanel = .canvas }
        }
        .onChange(of: showScenesPanel) { _, visible in
            if !visible && focusedPanel == .scenes { focusedPanel = .canvas }
        }
        .onChange(of: workspace.showRecordingLibrary, initial: true) { _, requested in
            if requested {
                inspectorTab = .library
                showChatPanel = true
                workspace.showRecordingLibrary = false
            }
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
            // Remember the originating control before the Settings window takes key focus.
            // Restoration runs from StudioSettingsWindow.onDidClose after the window closes
            // and the main Studio window regains key status.
            if presented {
                panelBeforeSettings = focusedPanel
                nativeFocus.remember("settings")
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

    private var mainPalettePresented: Binding<Bool> {
        Binding(
            get: { shortcuts.commandSheetTarget == .main && shortcuts.palettePresented },
            set: { shortcuts.palettePresented = $0 }
        )
    }

    private var mainEditorPresented: Binding<Bool> {
        Binding(
            get: { shortcuts.commandSheetTarget == .main && shortcuts.editorPresented },
            set: { shortcuts.editorPresented = $0 }
        )
    }

    private var settingsWindowBackground: some View {
        StudioSettingsWindow(isPresented: $session.isPresented, onWillOpen: {
            panelBeforeSettings = focusedPanel
            nativeFocus.remember("settings")
        }, onDidClose: {
            shortcuts.dismissSettingsSheets()
            let panel = panelBeforeSettings
            panelBeforeSettings = nil
            nativeFocus.restore("settings", fallback: { focusedPanel = panel })
        }) {
            settingsPane
                .frame(minWidth: 720, minHeight: 460)
                .environmentObject(workspace)
                .environmentObject(sceneStore)
                .environmentObject(controller)
                .environmentObject(controller.capturePool)
                .environmentObject(controller.deviceMonitor)
                .environmentObject(session)
                .environmentObject(permissions)
                .environmentObject(recorder)
                .environmentObject(dispatcher)
                .environmentObject(previewProgram)
                .environmentObject(localControl)
                .environmentObject(dispatcher.assetLibrary)
                .environment(\.assetLibraryStore, dispatcher.assetLibrary)
                .environment(\.providerAccounts, workspace.runtime.providerAccounts)
                .modifier(StudioInterfaceModifier())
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
        // not compete with the native control restored below, and never mutate
        // main-window panel focus while dismissing a Settings-window palette.
        if shortcuts.commandSheetTarget == .main {
            focusedPanel = panelBeforeCommands
            panelBeforeCommands = nil
        }
        shortcuts.restoreCommandFocus()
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
            switch panel {
            case .scenes:
                guard showScenesPanel != visible else { return }
                nativeFocus.remember("panel-change")
                showScenesPanel = visible
            case .chat:
                guard showChatPanel != visible else { return }
                nativeFocus.remember("panel-change")
                showChatPanel = visible
            case .settings:
                guard session.isPresented != visible else { return }
                nativeFocus.remember("panel-change")
                session.isPresented = visible
                nativeFocus.restore("panel-change", fallback: { focusedPanel = .canvas })
            case .canvas:
                break
            }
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

    private var settingsPane: some View {
        StudioSettingsHostContent(
            session: session,
            shortcuts: shortcuts,
            chat: chat,
            showStatusStrip: $showDiagnostics,
            onClose: { dispatcher.execute(.closeSettings) },
            onResetLayout: resetPanelLayout,
            addGuestLayout: { scene in
                if let error = dispatcher.execute(.insertScene(scene)).error {
                    shortcuts.message = error.description
                }
            },
            paletteDidDismiss: paletteDidDismiss,
            restoreCommandFocus: restoreCommandFocus
        )
    }

    /// General group action: back to the default studio layout.
    private func resetPanelLayout() {
        showScenesPanel = true
        showChatPanel = true
        inspectorTab = .chat
        showDiagnostics = true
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

    /// The program canvas and its transient notices.
    private var canvasPanel: some View {
        GeometryReader { proxy in
            monitorPanel
            .frame(width: proxy.size.width, height: proxy.size.height)
            .overlay(alignment: .top) {
                VStack(spacing: 8) {
                    if let summary = workspace.importRepairSummary, summary.hasRepairItems {
                        ShowImportRepairBanner(
                            summary: summary,
                            openAssets: { dispatcher.execute(.openSettings(.assets)) },
                            openSources: { dispatcher.execute(.openSettings(.sources)) },
                            dismiss: { workspace.importRepairSummary = nil }
                        )
                    }
                    if workspace.importPreview == nil, workspace.sceneRecovery == nil,
                       let workspaceError = workspace.error {
                        HStack(spacing: 8) {
                            Label(workspaceError, systemImage: "exclamationmark.triangle.fill")
                                .studioTextStyle(.callout)
                                .foregroundStyle(.orange)
                            Spacer(minLength: 8)
                            Button("Dismiss") { workspace.error = nil }
                                .controlSize(.small)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background { StudioGlassBackdrop(shape: RoundedRectangle(cornerRadius: StudioChromeMetrics.cardRadius, style: .continuous)) }
                    }
                }
                .padding(10)
            }
            .overlay(alignment: .bottomLeading) {
                if showDiagnostics { StatsHUDView(stream: controller).padding(10) }
            }
            .overlay(alignment: .bottomTrailing) {
                if let noticeText {
                    Label(noticeText, systemImage: "exclamationmark.triangle.fill")
                        .studioTextStyle(.callout)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background { StudioGlassBackdrop(shape: RoundedRectangle(cornerRadius: 10)) }
                        .padding(10)
                        .allowsHitTesting(false)
                }
            }
            .clipped()
        }
        .onReceive(recorder.$lastError) { if let error = $0 { presentNotice(error) } }
        .onReceive(recorder.$warning) { if let warning = $0 { presentNotice(warning) } }
        .onChange(of: dispatcher.lastRejection?.sequence) { _, _ in
            if let rejection = dispatcher.lastRejection {
                presentNotice("\(rejection.command): \(rejection.message)")
            }
        }
        .task(id: noticeID) {
            guard noticeText != nil else { return }
            do {
                try await Task.sleep(for: .seconds(5))
                noticeText = nil
            } catch { }
        }
    }

    private func presentNotice(_ message: String) {
        noticeText = message
        noticeID = UUID()
    }

    /// The screen, as large as the column allows, with the canvas format
    /// under its bottom-left corner.
    private var monitorPanel: some View {
        let profile = dispatcher.state.activeProfile
        let canvas = profile.canvasSize
        return monitorsRow
            .aspectRatio(canvas.width / max(1, canvas.height), contentMode: .fit)
            .overlay(alignment: .bottomLeading) {
                HStack(spacing: 10) {
                    Button {
                        dispatcher.execute(.openSettings(.video))
                    } label: {
                        Text(canvasLabel(for: profile))
                    }
                    .help("Change the final Program frame size and orientation")
                }
                .buttonStyle(.plain)
                .studioTextStyle(.caption)
                .foregroundStyle(.studioSecondary)
                .fixedSize()
                .alignmentGuide(.bottom) { $0[.top] - 8 }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 34)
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
            // Accept both Finder image/PDF drops (adds an image layer) and
            // dragged Chat messages (shows the message on the active comment overlay).
            .onDrop(of: [.image, .pdf, .utf8PlainText], isTargeted: $monitorDropTargeted) { providers in
                handleMonitorDrop(providers)
            }
            .overlay {
                if monitorDropTargeted {
                    RoundedRectangle(cornerRadius: Self.monitorCornerRadius, style: .continuous)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .allowsHitTesting(false)
                }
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
            frames: controller.monitorFrames,
            channel: annotatingOffAir ? .preview : .program,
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
        .monitorChrome(cornerRadius: Self.monitorCornerRadius, labelAlignment: .topTrailing, showsBorder: false)
        .onAppear { controller.setPreviewMonitorDemand(annotatingOffAir) }
        .onChange(of: annotatingOffAir) { _, needed in controller.setPreviewMonitorDemand(needed) }
    }

    // MARK: - G01 image drops (issue #81)

    /// Adds an image layer to the staged scene from a dropped image file.
    /// The import pipeline validates the format (an unsupported/undecodable
    /// file surfaces its reason in the window's error alert, never reaches a
    /// scene); the new layer lands as a bottom-right logo-style bug the user
    /// repositions on canvas.
    private func handleMonitorDrop(_ providers: [NSItemProvider]) -> Bool {
        if handleImageFileDrop(providers) { return true }
        guard let provider = providers.first(where: {
            $0.hasItemConformingToTypeIdentifier(UTType.utf8PlainText.identifier)
                || $0.canLoadObject(ofClass: NSString.self)
        }) else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let id = object as? String, !id.isEmpty else { return }
            Task { @MainActor in
                _ = workspace.runtime.chat.dropMessage(id)
            }
        }
        return true
    }

    private func handleImageFileDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }) else { return false }
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            guard let url else { return }
            Task { @MainActor in await addImageLayer(from: url) }
        }
        return true
    }

    @MainActor private func addImageLayer(from url: URL, to target: SceneID? = nil) async {
        guard let sceneID = target ?? previewProgram.stagedScene?.id else { return }
        switch await imageLayers.importImage(at: url) {
        case .failure(let error):
            controller.errorMessage = error.message
        case .success(let payload):
            if dispatcher.execute(.insertSceneLayer(.image(payload), sourceID: nil, in: sceneID)).error == nil,
               let scene = previewProgram.stagedScene?.id == sceneID ? previewProgram.stagedScene : sceneStore.scene(withID: sceneID),
               let layer = scene.layers.last {
                imageLayers.noteUsage(of: payload, from: layer.id)
            }
        }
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

    // MARK: - Transport (window toolbar)

    /// Go Live and Record, centered above the screen. Every button routes
    /// through the W05 dispatcher and every label reads the published
    /// `StudioState` — this is the reference subscriber. The quieter
    /// recording and preview controls sit in the inspector's Video tab.
    private var transportControls: some View {
        StudioGlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                streamStatusBadge
                if controller.isRehearsing {
                    Label("LOCAL REHEARSAL", systemImage: "record.circle")
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(.orange)
                }
                goLiveButton
                recordButton
            }
        }
        .animation(reduceMotion ? nil : .default, value: dispatcher.state.stream)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Recording and streaming controls")
    }

    private var recordButton: some View {
        let title = recorder.state == .stopping ? "Stopping…" : "Record"
        let recording = Binding(
            get: { recorder.state.isActive },
            set: { enabled in
                dispatcher.execute(enabled ? .startRecording : .stopRecording)
            }
        )
        return HStack(spacing: 8) {
            Text(title)
                .studioTextStyle(.headline)
                .onTapGesture { recording.wrappedValue.toggle() }
                .accessibilityHidden(true)
            Toggle(title, isOn: recording)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(.red)
        }
        .fixedSize()
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .studioInteractiveGlass(in: Capsule())
        .disabled(recorder.state == .stopping)
        .help(recorder.canStop ? "Stop recording" : "Start recording")
    }

    private var inspectorTabBar: some View {
        StudioControlRow(accessibilityLabel: "Inspector tabs") {
            HStack(spacing: 2) {
                ForEach(InspectorTab.allCases, id: \.self) { tab in
                    let selected = inspectorTab == tab
                    Button {
                        inspectorTab = tab
                    } label: {
                        Text(tab.rawValue)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .frame(maxWidth: .infinity)
                            .background {
                                if selected {
                                    Capsule()
                                        .fill(Color.primary.opacity(0.15))
                                        .matchedGeometryEffect(id: "selectedTab", in: inspectorTabSelection)
                                }
                            }
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .focused($focusedInspectorTab, equals: tab)
                    .focusEffectDisabled(true)
                    .studioKeyboardFocusRing(isFocused: focusedInspectorTab == tab, cornerRadius: 12)
                    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                }
            }
            .padding(2)
            .studioInteractiveGlass(in: Capsule())
            .animation(reduceMotion ? nil : .snappy(duration: 0.25, extraBounce: 0), value: inspectorTab)
        }
        .padding(10)
    }

    private var inspectorContent: some View {
        VStack(spacing: 0) {
            inspectorTabBar

            switch inspectorTab {
            case .chat:
                ChatSidebarView(coordinator: workspace.runtime.chat)
            case .video:
                RecordingVideoTab(recorder: recorder)
            case .audio:
                RecordingAudioTab(recorder: recorder)
            case .library:
                RecordingLibraryView(recorder: recorder) { title in
                    dispatcher.execute(.addRecordingMarker(title))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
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
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(color)
        }
        .transition(.opacity)
    }

    private func performStudioCommand(_ command: StudioCommand) {
        switch command {
        case .startStream: streamConfirmation = .start
        case .stopStream: streamConfirmation = .end
        default: dispatcher.execute(command)
        }
    }

    /// One button per streaming session state: Go Live from idle/failed,
    /// cancel while connecting, End Stream while live/reconnecting.
    @ViewBuilder
    private var goLiveButton: some View {
        Group {
            switch dispatcher.state.stream {
            case .idle, .failed:
                Button {
                    performStudioCommand(.startStream)
                } label: {
                    Text(dispatcher.state.stream == .idle ? "Go Live" : "Retry Go Live")
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 5)
                        .studioInteractiveGlass(in: Capsule(), tint: .green.opacity(0.38))
                        .contentShape(Capsule())
                }
                .accessibilityLabel(dispatcher.state.stream == .idle ? "Public Go Live" : "Retry Public Go Live")
                .buttonStyle(.plain)
                .focused($goLiveFocused)
                .focusEffectDisabled(true)
                .studioKeyboardFocusRing(isFocused: goLiveFocused, cornerRadius: 16)
            case .connecting:
                Button {
                    dispatcher.execute(.stopStream)
                } label: {
                    Text("Cancel")
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .modifier(StudioGlassButtonStyle(prominent: true))
                .tint(.orange)
            case .live, .reconnecting:
                Button {
                    performStudioCommand(.stopStream)
                } label: {
                    Text("End Stream")
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .modifier(StudioGlassButtonStyle(prominent: true))
                .tint(.red)
            case .stopping:
                Button {} label: {
                    Text("Stopping…")
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .modifier(StudioGlassButtonStyle(prominent: false))
                .disabled(true)
            }
        }
        .studioTextStyle(.headline)
        .frame(minWidth: 84)
        .controlSize(.large)
        .disabled(controller.isRehearsing)
    }
}

// MARK: - Transition settings (S09, issue #100)

@MainActor private struct StudioSettingsHostContent: View {
    @AppStorage("studio.settingsPane") private var settingsPaneID = StudioSettingsPane.general.rawValue
    let session: SettingsSession
    @ObservedObject var shortcuts: StudioShortcutController
    let chat: RestreamChat
    @Binding var showStatusStrip: Bool
    let onClose: () -> Void
    let onResetLayout: () -> Void
    let addGuestLayout: (Scene) -> Void
    let paletteDidDismiss: () -> Void
    let restoreCommandFocus: () -> Void

    private var selection: Binding<StudioSettingsPane> {
        Binding(get: { StudioSettingsPane(rawValue: settingsPaneID) ?? .general },
                set: { settingsPaneID = $0.rawValue })
    }

    var body: some View {
        StudioSettingsPage(selection: selection,
                           session: session,
                           shortcuts: shortcuts,
                           chat: chat,
                           showStatusStrip: $showStatusStrip,
                           onClose: onClose,
                           onResetLayout: onResetLayout,
                           addGuestLayout: addGuestLayout)
            .studioSheet(isPresented: Binding(
                get: { shortcuts.commandSheetTarget == .settings && shortcuts.palettePresented },
                set: { shortcuts.palettePresented = $0 }), onDismiss: paletteDidDismiss) {
                StudioCommandPalette(shortcuts: shortcuts, actions: shortcuts.actions())
            }
            .studioSheet(isPresented: Binding(
                get: { shortcuts.commandSheetTarget == .settings && shortcuts.editorPresented },
                set: { shortcuts.editorPresented = $0 }), onDismiss: restoreCommandFocus) {
                StudioShortcutEditor(shortcuts: shortcuts, actions: shortcuts.actions())
            }
    }
}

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
            SettingsSection("Default Transition",
                            footer: "Used whenever you switch to a scene that has no transition of its own. Set a scene's own transition in its Properties.") {
                transitionEditor(defaultTransitionBinding, includeStyle: true)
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
        let seconds = transition.wrappedValue.durationSeconds
        return SettingsSliderRow(title: "Duration", accessibilityLabel: "Transition duration",
                                 value: transition.durationSeconds, range: 0.1...3.0, step: 0.05,
                                 valueText: String(format: "%.2f s", seconds),
                                 accessibilityValue: String(format: "%.2f seconds", seconds))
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
