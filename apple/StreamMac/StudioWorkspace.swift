import AppKit
import Combine
import Foundation
import StreamCore

@MainActor
final class StudioRuntime {
    let sceneStore: SceneStore
    let previewProgram: PreviewProgramModel
    let permissions: PermissionsManager
    let controller: StreamController
    let settings: SettingsSession
    let recorder: RecordingController
    let diagnostics: StudioDiagnosticsMonitor
    let localControl: StudioLocalControlServer
    let dispatcher: StudioCommandDispatcher
    let controllers: StudioControllerManager
    let chat: StudioChatCoordinator
    let providerAccounts: ProviderAccountSession
    /// What the menu bar shows, deduplicated (see `StudioMenuState`).
    lazy var menuState = StudioMenuState(dispatcher: dispatcher, store: sceneStore)
    var recoveryBinding: SessionRecoveryRuntimeBinding?
    let adapters: StudioAdapterManager
    let interviews: NativeInterviewManager

    init() {
        localControl = StudioLocalControlServer()
        sceneStore = SceneStore()
        previewProgram = PreviewProgramModel(selected: sceneStore.selected)
        permissions = PermissionsManager()
        controller = StreamController(sceneStore: sceneStore, previewProgram: previewProgram, permissions: permissions)
        settings = SettingsSession(controller: controller)
        recorder = RecordingController()
        recorder.loadPreferences(directory: DesktopStorage.projectDirectory)
        RecordingTerminationDelegate.recorder = recorder
        controller.stopRecordingForLifecycle = { [weak recorder] in recorder?.stop() }
        controller.maximumPublishingEncoders = { [weak recorder] in recorder?.maximumPublishingEncodersWhileRecording }
        diagnostics = StudioDiagnosticsMonitor(controller: controller, recorder: recorder)
        dispatcher = StudioCommandDispatcher(controller: controller, sceneStore: sceneStore,
            session: settings, recorder: recorder, previewProgram: previewProgram)
        controllers = StudioControllerManager()
        controllers.interactionBlocked = { true }
        controllers.bind(to: dispatcher)
        chat = StudioChatCoordinator(dispatcher: dispatcher, previewProgram: previewProgram)
        dispatcher.bindChatCoordinator(chat)
        recorder.bindChat(chat)
        controller.bindSecondaryRecordingChat(chat)
        providerAccounts = ProviderAccountSession(restream: chat.restream, pendingDirectory: DesktopStorage.projectDirectory)
        controller.bindManagedStart(accounts: providerAccounts)
        chat.bindAccounts(providerAccounts)
        controller.bindEnding(accounts: providerAccounts, dispatcher: dispatcher, previewProgram: previewProgram)
        interviews = NativeInterviewManager(controller: controller)
        interviews.bindPublicChat(chat)
        dispatcher.bindInterviewManager(interviews)
        adapters = StudioAdapterManager()
        adapters.bind(to: localControl)
        StudioAutomationEndpoint.shared.bind(dispatcher: dispatcher, permissions: permissions,
            stagedLayers: { [weak previewProgram] in previewProgram?.stagedScene?.layers ?? [] })
    }

    func flush() {
        sceneStore.flushPendingWrites()
        settings.flushPendingWrites()
        dispatcher.assetLibrary.flushPendingWrites()
        dispatcher.soundboardStore.flushPendingWrites()
        dispatcher.annotations.flushPendingWrites()
        dispatcher.pdfDecks.flushPendingWrites()
        dispatcher.ptzStore.flushPendingWrites()
    }
}

@MainActor
final class StudioWorkspace: ObservableObject {
    @Published private(set) var runtime: StudioRuntime
    @Published var error: String?
    @Published private(set) var isSwitching = false
    @Published var sceneRecovery: Backup?
    @Published var showRecordingLibrary = false
    var permissionChoicePending = false
    let recovery: SessionRecoveryCoordinator
    private let directory: URL
    // Preserve the identifiers used by existing recovery journals and recordings.
    let projectID: UUID
    let profileID: UUID
    private var stateObservation: AnyCancellable?
    var canSwitch: Bool { !runtime.controller.outputSessionActive && !runtime.recorder.state.isActive && !isSwitching }

    init(root: URL = DesktopStorage.machineDirectory) {
        recovery = SessionRecoveryCoordinator(directory: root.appendingPathComponent("SessionRecovery"))
        let catalogURL = root.appendingPathComponent("projects.v1.json")
        let studioDirectory = root.appendingPathComponent("Studio", isDirectory: true)
        // Reuse the last active directory in place, including its Keychain namespace.
        // New installations use one permanent directory and never create a catalog.
        if !FileManager.default.fileExists(atPath: studioDirectory.path),
           FileManager.default.fileExists(atPath: catalogURL.path),
           let legacy = StudioCatalogRead.load(at: catalogURL).savedCatalog {
            projectID = legacy.selectedProjectID
            profileID = legacy.selectedProfileID
            directory = root.appendingPathComponent(StudioProjectCatalog.relativeDirectory(project: projectID, profile: profileID))
        } else {
            directory = studioDirectory
            projectID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
            profileID = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!
        }
        let firstLaunch = !FileManager.default.fileExists(atPath: directory.path)
        try? DesktopStorage.prepare(directory)
        if firstLaunch { Self.copyLegacyFiles(to: directory) }
        DesktopSettingsStore().migrateLegacyIfNeeded()
        sceneRecovery = Self.recoveryCandidate(in: directory)
        runtime = StudioRuntime()
        runtime.sceneStore.setProjectIdentity(projectID, name: "Studio")
        observeRuntime()
    }

    struct Backup: Identifiable {
        let url: URL
        let document: SceneDocument
        var id: String { url.path }
        var label: String {
            let milliseconds = Double(url.lastPathComponent.split(separator: "-")[0]) ?? 0
            let date = Date(timeIntervalSince1970: milliseconds / 1000)
            return date.formatted(date: .abbreviated, time: .standard)
        }
    }

    /// Inspect before SceneStore quarantines unreadable bytes. Loading never
    /// silently restores a backup; the producer previews and accepts it first.
    private static func recoveryCandidate(in directory: URL) -> Backup? {
        let current = directory.appendingPathComponent("stream.scenes.v2.json")
        guard let data = try? Data(contentsOf: current) else { return nil }
        if case .success(let migrated) = SceneDocumentMigration.migrateToCurrent(data),
           let document = try? JSONDecoder().decode(SceneDocument.self, from: migrated), !document.scenes.isEmpty { return nil }
        return ((try? ProjectDocumentHistory.validBackups(for: current)) ?? []).compactMap { candidate -> Backup? in
            guard let data = try? Data(contentsOf: candidate), case .success(let migrated) = SceneDocumentMigration.migrateToCurrent(data),
                  let document = try? JSONDecoder().decode(SceneDocument.self, from: migrated), !document.scenes.isEmpty else { return nil }
            return Backup(url: candidate, document: document)
        }.first
    }

    var sceneBackups: [Backup] {
        let url = directory.appendingPathComponent("stream.scenes.v2.json")
        return ((try? ProjectDocumentHistory.validBackups(for: url)) ?? []).compactMap { candidate -> Backup? in
            guard let data = try? Data(contentsOf: candidate), case .success(let migrated) = SceneDocumentMigration.migrateToCurrent(data),
                  let document = try? JSONDecoder().decode(SceneDocument.self, from: migrated), !document.scenes.isEmpty else { return nil }
            return Backup(url: candidate, document: document)
        }
    }

    func restore(_ backup: Backup) async {
        guard canSwitch else { return }
        isSwitching = true
        StudioAutomationEndpoint.shared.unbind()
        recovery.remoteReview.invalidate()
        runtime.recoveryBinding?.shutdown()
        runtime.controllers.shutdown()
        runtime.diagnostics.shutdown()
        runtime.controller.shutdownManagedStart()
        runtime.interviews.shutdown()
        runtime.controller.retireGuestMedia()
        runtime.controller.ending.shutdown(); runtime.providerAccounts.shutdown(); runtime.chat.shutdown()
        runtime.localControl.shutdown()
        runtime.dispatcher.macros.cancel()
        runtime.dispatcher.rundown.stop()
        runtime.dispatcher.soundboard.shutdown()
        runtime.flush()
        await runtime.controller.prepareForProjectChange()
        do {
            let url = directory.appendingPathComponent("stream.scenes.v2.json")
            try ProjectDocumentHistory.write(JSONEncoder().encode(backup.document), to: url)
            runtime = StudioRuntime()
            observeRuntime()
            runtime.sceneStore.setProjectIdentity(projectID, name: "Studio")
            sceneRecovery = nil
            error = nil
        } catch {
            // The previous runtime has already retired its account and controller sessions.
            // Reopen the selected context so a failed filesystem operation remains recoverable.
            runtime = StudioRuntime()
            observeRuntime()
            runtime.sceneStore.setProjectIdentity(projectID, name: "Studio")
            self.error = error.localizedDescription
        }
        isSwitching = false
    }

    private func observeRuntime() {
        runtime.dispatcher.interactions.bind(workspace: self)
        let interactionIsBlocked: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return true }
            return !UserDefaults.standard.bool(forKey: "onboarding.hasCompletedFirstRun") || self.permissionChoicePending || self.isSwitching
        }
        runtime.controllers.interactionBlocked = interactionIsBlocked
        StudioAutomationEndpoint.shared.interactionIsBlocked = interactionIsBlocked
        let projectID = self.projectID, profileID = self.profileID
        runtime.recoveryBinding = SessionRecoveryRuntimeBinding(coordinator: recovery,
            projectID: projectID, profileID: profileID, sceneStore: runtime.sceneStore,
            previewProgram: runtime.previewProgram, controller: runtime.controller, pdfDecks: runtime.dispatcher.pdfDecks,
            recordingActivity: Publishers.CombineLatest(runtime.recorder.$state, runtime.controller.secondaryRecorder.$state)
                .map { $0.0.isActive || $0.1.isActive }.eraseToAnyPublisher(),
            remoteEvents: { [weak controller = runtime.controller] ids in
                guard let controller else { return ids.map { SessionRecoveryRemoteEvent(outputID: $0) } }
                return controller.destinationOutputs.recoveryRemoteEvents
            },
            recordings: { [weak recorder = runtime.recorder, weak controller = runtime.controller] in
                guard let recorder else { throw SessionRecoveryDiskStore.Failure.invalid }
                let access = try recorder.libraryAccess()
                return try await SessionRecordingJournalReader.read(
                    grant: SessionRecoveryDirectoryGrant(url: access.url, retaining: access),
                    projectID: projectID, profileID: profileID,
                    activeFiles: Set(recorder.activeOutputURLs.union(controller?.secondaryRecordingActiveOutputURLs ?? []).map(\.lastPathComponent)))
            })
        recovery.remoteReview.bindAccounts(runtime.providerAccounts)
        recovery.contextLabel = { project, profile in
            project == projectID && profile == profileID ? "Studio" : nil
        }
        recovery.reviewRecordings = { [weak self] in self?.showRecordingLibrary = true }
        recovery.restoreLocalContext = { [weak self] snapshot in
            guard let self, self.canSwitch, snapshot.projectID == projectID, snapshot.profileID == profileID,
                  let binding = self.runtime.recoveryBinding else {
                self?.recovery.reportError("The saved session is unavailable or outputs are still active.")
                return
            }
            self.runtime.interviews.endForRecovery()
            do { try binding.restoreLocal(snapshot) }
            catch { self.recovery.reportError("Local recovery could not be applied. Review project backups and relink missing media.") }
        }
        RecordingTerminationDelegate.finishSession = { [weak self] in
            guard let self else { return }
            self.recovery.remoteReview.shutdown()
            self.runtime.controller.shutdownManagedStart()
            self.runtime.interviews.shutdown()
            self.runtime.controller.retireGuestMedia()
            self.runtime.diagnostics.shutdown()
            self.runtime.controllers.shutdown(); self.runtime.controller.ending.shutdown(); self.runtime.providerAccounts.shutdown(); self.runtime.chat.shutdown(); self.runtime.localControl.shutdown()
            self.runtime.dispatcher.macros.cancel(); self.runtime.dispatcher.rundown.stop(); self.runtime.dispatcher.soundboard.shutdown()
            self.runtime.controller.stopStream(); self.runtime.controller.stopSecondaryRecording(); self.runtime.controller.stopExternalDisplayOutput(); self.runtime.controller.stopVirtualCameraOutput()
            self.runtime.flush()
            for _ in 0..<150 {
                if !self.runtime.controller.outputSessionActive { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            await self.runtime.recoveryBinding?.refreshRecordings()
            self.runtime.recoveryBinding?.shutdown()
            await self.recovery.finishCurrentSession()
        }
        StudioAutomationEndpoint.shared.bind(dispatcher: runtime.dispatcher, permissions: runtime.permissions,
            stagedLayers: { [weak previewProgram = runtime.previewProgram] in previewProgram?.stagedScene?.layers ?? [] })
        runtime.recorder.context = RecordingContext(projectID: projectID.uuidString, profileID: profileID.uuidString,
            projectName: nil, profileName: nil)
        stateObservation = runtime.controller.$streamState.combineLatest(runtime.recorder.$state)
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    private static func copyLegacyFiles(to directory: URL) {
        guard let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AppGroup.identifier),
              let contents = try? FileManager.default.contentsOfDirectory(at: group, includingPropertiesForKeys: nil) else { return }
        for url in contents where (url.lastPathComponent.hasPrefix("stream.") && url.pathExtension == "json" && url.lastPathComponent != "\(AppGroup.settingsKey).json") || url.lastPathComponent == "Assets" {
            let target = directory.appendingPathComponent(url.lastPathComponent)
            if !FileManager.default.fileExists(atPath: target.path) { try? FileManager.default.copyItem(at: url, to: target) }
        }
    }
}
