import StreamCore
import SwiftUI

@main
@MainActor
struct StreamMacApp: App {
    @NSApplicationDelegateAdaptor(RecordingTerminationDelegate.self) private var applicationDelegate
    @StateObject private var workspace = StudioWorkspace()
    private var sceneStore: SceneStore { workspace.runtime.sceneStore }
    private var previewProgram: PreviewProgramModel { workspace.runtime.previewProgram }
    private var streamController: StreamController { workspace.runtime.controller }
    private var settingsSession: SettingsSession { workspace.runtime.settings }
    private var permissions: PermissionsManager { workspace.runtime.permissions }
    private var recorder: RecordingController { workspace.runtime.recorder }
    private var dispatcher: StudioCommandDispatcher { workspace.runtime.dispatcher }
    @State private var showStarterScenes = false
    @State private var showBackups = false
    @State private var pluginInstallError: String?
    @AppStorage("onboarding.hasCompletedFirstRun") private var hasCompletedFirstRun = false

    // `SwiftUI.Scene` is qualified because the module also defines a `Scene`
    // model type (SceneModel.swift).
    var body: some SwiftUI.Scene {
        // One persistent studio window per running app: `Window` (unlike
        // `WindowGroup`) never opens a second copy — File > New Window and a
        // relaunch while running just focus the existing one. Settings open in a modal window.
        Window("Stream Studio", id: "studio") {
            MainWindowView(firstRunCompleted: $hasCompletedFirstRun)
                .environmentObject(workspace)
                .environment(\.providerAccounts, workspace.runtime.providerAccounts)
                .onOpenURL { workspace.previewPackage($0) }
                .environmentObject(sceneStore)
                .environmentObject(previewProgram)
                .environmentObject(streamController)
                // C10 (issue #79): direct observation of the pool's per-source
                // health (missing badges) and the monitor's device lists
                // (relink pickers) — nested objects don't invalidate views
                // through the controller's own @Published.
                .environmentObject(streamController.capturePool)
                .environmentObject(streamController.deviceMonitor)
                .environmentObject(settingsSession)
                .environmentObject(permissions)
                .environmentObject(recorder)
                .environmentObject(dispatcher)
                .environmentObject(workspace.runtime.localControl)
                .studioSheet(isPresented: $showStarterScenes) { StarterSceneGallery().environmentObject(workspace) }
                .studioSheet(isPresented: $showBackups) { SceneBackupHistoryView().environmentObject(workspace) }
                .studioSheet(item: $workspace.sceneRecovery) { backup in
                    SceneRecoveryView(backup: backup)
                        .environmentObject(workspace)
                }
                .studioSheet(item: $workspace.importPreview) { preview in
                    ShowPackagePreviewSheet(preview: preview)
                        .environmentObject(workspace)
                }
                // P03 (issue #80): the asset library — parked on the
                // dispatcher, injected for the library panel (environment
                // object) and the G01 image-layer views (environment key).
                .environmentObject(dispatcher.assetLibrary)
                .environment(\.assetLibraryStore, dispatcher.assetLibrary)
                .modifier(StudioInterfaceModifier())
                .alert("Stream Deck Plugin", isPresented: Binding(
                    get: { pluginInstallError != nil },
                    set: { if !$0 { pluginInstallError = nil } }
                )) {
                    Button("OK") { pluginInstallError = nil }
                } message: {
                    Text(pluginInstallError ?? "")
                }
                .preferredColorScheme(.dark)
                // The smallest supported production layout (1024×640): all
                // panels stay usable, and any of them can collapse from there.
                .frame(minWidth: 1024, minHeight: 640)
                .onAppear { StudioPackageOpenReceiver.shared.bind(workspace) }
                // Retire the entire injected subtree with its original runtime.
                .id(ObjectIdentifier(workspace.runtime))
        }
        .defaultSize(width: 1440, height: 900)
        .windowResizability(.contentMinSize)
        // Edge to edge: the toolbar carries Go Live and Record, not a title.
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            CommandGroup(after: .newItem) {
                Button("Starter Scenes…") { showStarterScenes = true }
                Button("Scene Backup History…") { showBackups = true }
            }
            let commandRuntime = workspace.runtime
            SceneBrowserReorderingCommands(store: commandRuntime.sceneStore, dispatcher: commandRuntime.dispatcher,
                                           isCurrentRuntime: { workspace.runtime === commandRuntime },
                                           menu: commandRuntime.menuState)
            // Undo/Redo, Settings, Annotate and Present read StudioMenuState,
            // which changes only when something these menus show changes.
            StudioMenuCommands(menu: commandRuntime.menuState, dispatcher: commandRuntime.dispatcher,
                               openSetupGuide: { hasCompletedFirstRun = false },
                               reinstallStreamDeckPlugin: { Task { await installStreamDeckPlugin() } },
                               canImportShowPackage: workspace.canSwitch && !workspace.packageBusy,
                               canExportShowPackage: !workspace.packageBusy,
                               importShowPackage: { workspace.choosePackage() },
                               exportShowPackage: { workspace.chooseExportDestination(selectedSceneOnly: false) },
                               exportSelectedScene: { workspace.chooseExportDestination(selectedSceneOnly: true) })
        }
    }
    private func installStreamDeckPlugin() async {
        guard let package = Bundle.main.url(forResource: "com.joeblau.stream-studio", withExtension: "streamDeckPlugin") else {
            pluginInstallError = "The plugin installer is missing from this copy of Stream. Reinstall Stream and try again."
            return
        }
        guard let streamDeck = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.elgato.StreamDeck") else {
            pluginInstallError = "Install the Elgato Stream Deck app, then choose Reinstall Stream Deck Plugin again."
            return
        }
        do {
            _ = try await NSWorkspace.shared.open([package], withApplicationAt: streamDeck, configuration: .init())
        } catch {
            pluginInstallError = error.localizedDescription
        }
    }
}
