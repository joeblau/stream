import AppKit
import Combine
import Foundation
import StreamCore
import UniformTypeIdentifiers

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
    @Published var importPreview: ShowPackagePreview? {
        didSet {
            // The sheet's Cancel binding closes preview authority.
            // A canceled IO worker retains its capacity until it returns.
            if importPreview == nil {
                latestPackageRead = nil
                pendingPackageDrop = nil
                refreshPackageBusy()
            }
        }
    }
    @Published private(set) var packageBusy = false
    @Published var importRepairSummary: ShowImportRepairSummary?
    @Published var showRecordingLibrary = false
    var permissionChoicePending = false
    let recovery: SessionRecoveryCoordinator
    let directory: URL
    // Preserve the identifiers used by existing recovery journals and recordings.
    let projectID: UUID
    let profileID: UUID
    private var stateObservation: AnyCancellable?
    private var occupiedPackageReads: Set<UUID> = []
    private var latestPackageRead: UUID?
    private var packageWrite: UUID?
    private var showWriteUncertain = false
    private let maximumPackageReads = 4
    private struct PackageDropRead {
        let id: UUID
        var remaining: Int
        var urls: [URL] = []
        var failed = false
    }
    private var pendingPackageDrop: PackageDropRead?
    private var occupiedPackageDrops: [UUID: Int] = [:]
    private let maximumPackageDropFiles = 8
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
            directory = root.appendingPathComponent(StudioProjectCatalog.relativeDirectory(project: projectID, profile: profileID), isDirectory: true)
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
    static func recoveryCandidate(in directory: URL) -> Backup? {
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

    private func allowShowWrite() -> Bool {
        guard !showWriteUncertain else {
            error = "The show save status is uncertain. Reopen Stream to reload the saved show before editing or importing."
            return false
        }
        return true
    }

    @discardableResult
    func saveSceneDocument(_ document: SceneDocument) -> Bool {
        guard allowShowWrite() else { return false }
        guard sceneRecovery == nil else {
            error = "Review and resolve scene recovery before saving scenes."
            return false
        }
        do {
            try ProjectDocumentHistory.write(JSONEncoder().encode(document),
                                             to: directory.appendingPathComponent("stream.scenes.v2.json"))
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func restore(_ backup: Backup) async {
        guard allowShowWrite() else { return }
        guard canSwitch else { return }
        isSwitching = true
        await retireCurrentRuntime(flushBeforeShutdown: true)
        do {
            let url = directory.appendingPathComponent("stream.scenes.v2.json")
            try ProjectDocumentHistory.write(JSONEncoder().encode(backup.document), to: url)
            runtime = StudioRuntime()
            observeRuntime()
            runtime.sceneStore.setProjectIdentity(projectID, name: "Studio")
            sceneRecovery = nil
            importRepairSummary = nil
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

    private func retireCurrentRuntime(flushBeforeShutdown: Bool) async {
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
        if flushBeforeShutdown {
            runtime.flush()
        }
        await runtime.controller.prepareForProjectChange()
    }

    private func observeRuntime() {
        runtime.dispatcher.interactions.bind(workspace: self)
        let interactionIsBlocked: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return true }
            return !UserDefaults.standard.bool(forKey: "onboarding.hasCompletedFirstRun") || self.permissionChoicePending || self.isSwitching || self.packageBusy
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

    // MARK: - Portable show packages (#155 / #108 AC 3)

    func choosePackage() {
        guard canSwitch else {
            error = "Stop streaming and recording before opening a show package."
            return
        }
        pendingPackageDrop = nil
        latestPackageRead = nil
        refreshPackageBusy()
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.streamShow]
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = false
        if panel.runModal() == .OK, let url = panel.url { previewPackage(url) }
    }

    func acceptPackageDrop(_ providers: [NSItemProvider]) -> Bool {
        let files = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                || $0.hasItemConformingToTypeIdentifier(UTType.streamShow.identifier)
        }
        guard !files.isEmpty else { return false }
        pendingPackageDrop = nil
        guard files.count <= maximumPackageDropFiles else {
            error = "Open one show package at a time."
            return true
        }
        guard packageWrite == nil else {
            error = "Wait for the current package import or export to finish before opening another package."
            return true
        }
        guard canSwitch else {
            error = "Stop streaming and recording before opening a show package."
            return true
        }
        guard occupiedPackageDrops.count < maximumPackageReads else {
            error = "Wait for the existing dropped files to finish, or use File › Import Show Package."
            return true
        }
        let request = UUID()
        latestPackageRead = nil
        refreshPackageBusy()
        pendingPackageDrop = PackageDropRead(id: request, remaining: files.count)
        occupiedPackageDrops[request] = files.count
        for provider in files {
            let identifier = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                ? UTType.fileURL.identifier
                : UTType.streamShow.identifier
            provider.loadItem(forTypeIdentifier: identifier, options: nil) { [weak self] item, _ in
                let url: URL?
                if let data = item as? Data { url = URL(dataRepresentation: data, relativeTo: nil) }
                else { url = item as? URL }
                Task { @MainActor [weak self] in self?.receivePackageDrop(url, request: request) }
            }
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, self.pendingPackageDrop?.id == request else { return }
            self.pendingPackageDrop = nil
            self.error = "The dropped files could not be read. Try File › Import Show Package instead."
        }
        return true
    }

    private func receivePackageDrop(_ url: URL?, request: UUID) {
        // Retired callbacks still own their capacity until the provider replies.
        guard let remaining = occupiedPackageDrops[request] else { return }
        if remaining == 1 { occupiedPackageDrops.removeValue(forKey: request) }
        else { occupiedPackageDrops[request] = remaining - 1 }
        guard var read = pendingPackageDrop, read.id == request else { return }
        read.remaining -= 1
        if let url, url.isFileURL { read.urls.append(url) }
        else { read.failed = true }
        pendingPackageDrop = read
        guard read.remaining == 0 else { return }
        pendingPackageDrop = nil
        let packages = read.urls.filter { $0.pathExtension.lowercased() == "streamshow" }
        guard !read.failed else {
            error = "The dropped files could not be read. Try File › Import Show Package instead."
            return
        }
        guard packages.count == 1 else {
            error = packages.isEmpty ? "Drop a .streamshow package, or use File › Import Show Package." : "Open one show package at a time."
            return
        }
        previewPackage(packages[0])
    }

    func previewPackage(_ url: URL) {
        guard url.isFileURL, url.pathExtension.lowercased() == "streamshow" else { return }
        // A delayed drop must never replace a newer explicit file selection.
        pendingPackageDrop = nil
        guard packageWrite == nil else {
            error = "Wait for the current package import or export to finish before opening another package."
            return
        }
        guard canSwitch else {
            error = "Stop streaming and recording before opening a show package."
            return
        }
        guard occupiedPackageReads.count < maximumPackageReads else {
            error = "Wait for the existing package reads to finish before opening another package."
            return
        }
        let request = UUID()
        occupiedPackageReads.insert(request)
        latestPackageRead = request
        refreshPackageBusy()
        Task { [weak self] in
            let result = await Task.detached { Result { try ShowPackageIO.preview(url) } }.value
            guard let self else { return }
            self.occupiedPackageReads.remove(request)
            guard self.latestPackageRead == request else { return }
            self.latestPackageRead = nil
            switch result {
            case .success(let preview):
                self.importPreview = preview
                self.error = nil
            case .failure(let failure):
                self.importPreview = nil
                self.error = String(describing: failure)
            }
            self.refreshPackageBusy()
        }
    }

    func importPreviewedPackage(mode: ShowImportConflictMode? = nil) async {
        guard let preview = importPreview, !packageBusy else { return }
        guard allowShowWrite() else { return }
        guard canSwitch else {
            error = "Stop streaming and recording before importing a show package."
            return
        }
        guard sceneRecovery == nil else {
            error = "Review and resolve scene recovery before importing a show package."
            return
        }
        guard let operation = beginPackageWrite() else { return }
        defer { finishPackageWrite(operation) }

        let resolvedMode = mode ?? preview.defaultImportMode
        let manager = FileManager.default
        let scenesURL = directory.appendingPathComponent("stream.scenes.v2.json")
        let assetsURL = directory.appendingPathComponent("stream.assets.v1.json")
        let destination = directory.deletingLastPathComponent().appendingPathComponent(".stream-stage-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: destination) }

        var copiedAssetURLs: [URL] = []
        var previousAssetsBytes: Data?
        var assetsFileExisted = false
        var touchedAssetsFile = false
        var mayRollback = true
        var attemptedScenesWrite = false

        do {
            try await Task.detached { try ShowPackageIO.importFiles(from: preview.url, to: destination, previewedManifest: preview.manifest) }.value
            // Cancel revokes commit authority while busy stays held through cleanup.
            guard packageWrite == operation, !Task.isCancelled,
                  importPreview?.id == preview.id else { throw CancellationError() }
            guard canSwitch else {
                throw PortableShow.Failure.invalid("Stop streaming and recording before importing a show package.")
            }
            guard sceneRecovery == nil else {
                throw PortableShow.Failure.invalid("Review and resolve scene recovery before importing a show package.")
            }

            let rawImportedScenes = try PortableShow.readDocument(at: destination.appendingPathComponent("stream.scenes.v2.json"))
            guard case .success(let migratedImportedScenes) = SceneDocumentMigration.migrateToCurrent(rawImportedScenes) else {
                throw PortableShow.Failure.invalid("The package scene version is not supported.")
            }
            let importedScenes = try JSONDecoder().decode(SceneDocument.self, from: migratedImportedScenes)
            guard !importedScenes.scenes.isEmpty else {
                throw PortableShow.Failure.invalid("The package has no scenes to import.")
            }
            let importedAssets: AssetLibraryDocument
            let stagedAssetsURL = destination.appendingPathComponent("stream.assets.v1.json")
            if manager.fileExists(atPath: stagedAssetsURL.path) {
                importedAssets = try JSONDecoder().decode(AssetLibraryDocument.self, from: PortableShow.readDocument(at: stagedAssetsURL))
            } else {
                importedAssets = AssetLibraryDocument()
            }

            // Flush live stores after detached IO so legitimate intervening edits
            // are preserved in the durable current show before merging/backing up.
            flushForPackageCommit()

            let previousScenesBytes = try? Data(contentsOf: scenesURL)
            assetsFileExisted = manager.fileExists(atPath: assetsURL.path)
            previousAssetsBytes = try? Data(contentsOf: assetsURL)

            let currentScenes: SceneDocument
            if let previousScenesBytes,
               case .success(let migratedCurrent) = SceneDocumentMigration.migrateToCurrent(previousScenesBytes),
               let decoded = try? JSONDecoder().decode(SceneDocument.self, from: migratedCurrent),
               !decoded.scenes.isEmpty {
                currentScenes = decoded
            } else {
                currentScenes = SceneDocument.makeDefault()
            }
            let currentAssets: AssetLibraryDocument
            if let previousAssetsBytes,
               let decoded = try? JSONDecoder().decode(AssetLibraryDocument.self, from: previousAssetsBytes) {
                currentAssets = decoded
            } else {
                currentAssets = AssetLibraryDocument()
            }

            let candidateScenes: SceneDocument
            let precommitAssets: AssetLibraryDocument
            let finalAssets: AssetLibraryDocument
            switch resolvedMode {
            case .mergeScenes:
                candidateScenes = try ShowPackageMerger.mergeScenes(current: currentScenes, imported: importedScenes)
                let mergedAssets = try ShowPackageMerger.mergeAssets(current: currentAssets, imported: importedAssets)
                precommitAssets = mergedAssets
                finalAssets = mergedAssets
            case .replaceShow:
                candidateScenes = importedScenes
                // Retain both old and new asset entries across the scenes write so
                // an ambiguous readback leaves every possible surviving show intact.
                precommitAssets = try ShowPackageMerger.mergeAssets(current: currentAssets, imported: importedAssets)
                finalAssets = importedAssets
            }

            let candidateScenesBytes = try JSONEncoder().encode(candidateScenes)
            let precommitAssetsBytes = try JSONEncoder().encode(precommitAssets)
            let finalAssetsBytes = try JSONEncoder().encode(finalAssets)

            // Copy freshly remapped asset directories before committing scenes.
            // Because every imported asset has a fresh UUID, copies never overwrite
            // existing assets and can be rolled back cleanly on precommit failure.
            let stagedAssetsFolder = destination.appendingPathComponent("Assets", isDirectory: true)
            if manager.fileExists(atPath: stagedAssetsFolder.path) {
                let targetAssetsFolder = directory.appendingPathComponent("Assets", isDirectory: true)
                try manager.createDirectory(at: targetAssetsFolder, withIntermediateDirectories: true)
                let entries = try manager.contentsOfDirectory(at: stagedAssetsFolder, includingPropertiesForKeys: nil)
                for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    let targetEntry = targetAssetsFolder.appendingPathComponent(entry.lastPathComponent)
                    guard !manager.fileExists(atPath: targetEntry.path) else {
                        throw PortableShow.Failure.invalid("An imported asset folder conflicted with an existing asset.")
                    }
                    try manager.copyItem(at: entry, to: targetEntry)
                    copiedAssetURLs.append(targetEntry)
                }
            }

            // Stage precommit asset registry before atomic scene write; restored on verified precommit rollback.
            try precommitAssetsBytes.write(to: assetsURL, options: .atomic)
            touchedAssetsFile = true

            var writeFailure: Error?
            // History maintenance may throw AFTER its atomic scenes write.
            // Once writing is attempted, only exact readback decides whether
            // the new assets are unreferenced and safe to roll back.
            mayRollback = false
            attemptedScenesWrite = true
            do { try ProjectDocumentHistory.write(candidateScenesBytes, to: scenesURL) }
            catch { writeFailure = error }

            let readback = try? Data(contentsOf: scenesURL)
            guard readback == candidateScenesBytes else {
                if let writeFailure, readback == previousScenesBytes {
                    mayRollback = true
                    throw writeFailure
                }
                showWriteUncertain = true
                throw PortableShow.Failure.invalid("The show save could not be confirmed. Imported files were retained. Reopen Stream and review your scenes before retrying.")
            }

            // Scenes are durably committed. Finalize assets and companion documents.
            do {
                if finalAssetsBytes != precommitAssetsBytes {
                    try ProjectDocumentHistory.write(finalAssetsBytes, to: assetsURL)
                } else {
                    try ProjectDocumentHistory.write(precommitAssetsBytes, to: assetsURL)
                }
            } catch {
                if writeFailure == nil { writeFailure = error }
            }
            switch resolvedMode {
            case .mergeScenes:
                ShowPackageMerger.mergeAuxiliaryDocuments(from: destination, into: directory)
            case .replaceShow:
                installReplacementDocuments(from: destination, recordingWarning: &writeFailure)
            }

            await reloadRuntimeAfterPackageImport(packageName: preview.name, mode: resolvedMode,
                                                  importedScenes: importedScenes, importedAssets: importedAssets)
            importPreview = nil
            if let writeFailure {
                error = "The imported show is saved, but backup history maintenance reported: \(writeFailure.localizedDescription)"
            } else {
                error = nil
            }
        } catch {
            var cleanupFailure: Error?
            if mayRollback {
                if touchedAssetsFile {
                    do {
                        if let previousAssetsBytes {
                            try previousAssetsBytes.write(to: assetsURL, options: .atomic)
                        } else if !assetsFileExisted, manager.fileExists(atPath: assetsURL.path) {
                            try manager.removeItem(at: assetsURL)
                        }
                    } catch { cleanupFailure = error }
                }
                for copied in copiedAssetURLs.reversed() {
                    do { try manager.removeItem(at: copied) }
                    catch { if cleanupFailure == nil { cleanupFailure = error } }
                }
            }
            let retiredBeforeCommit = !attemptedScenesWrite &&
                (packageWrite != operation || Task.isCancelled || importPreview?.id != preview.id)
            if error is CancellationError || retiredBeforeCommit {
                if let cleanupFailure, self.error == nil,
                   importPreview == nil || importPreview?.id == preview.id {
                    self.error = "Import canceled. Copied files were retained because cleanup failed: \(cleanupFailure.localizedDescription)"
                }
            } else {
                var message = String(describing: error)
                if let cleanupFailure { message += " Imported files were retained because cleanup failed: \(cleanupFailure.localizedDescription)" }
                self.error = message
            }
        }
    }

    private func installReplacementDocuments(from staged: URL, recordingWarning writeFailure: inout Error?) {
        let manager = FileManager.default
        let preserveIfOmitted: Set<String> = [
            "desktop.settings.v1.json", "resilience.json",
            "recording-preferences.json", "secondary-recording-preferences.json", "stream.shortcuts.v1.json"
        ]
        for name in PortableShow.documentNames.sorted()
            where name != "stream.scenes.v2.json" && name != "stream.assets.v1.json" {
            let source = staged.appendingPathComponent(name)
            let target = directory.appendingPathComponent(name)
            if manager.fileExists(atPath: source.path), let data = try? PortableShow.readDocument(at: source) {
                do { try ProjectDocumentHistory.write(data, to: target) }
                catch { if writeFailure == nil { writeFailure = error } }
            } else if !preserveIfOmitted.contains(name), manager.fileExists(atPath: target.path) {
                if let old = try? Data(contentsOf: target), (try? JSONSerialization.jsonObject(with: old)) != nil {
                    let backupDir = directory.appendingPathComponent("History/\(name)", isDirectory: true)
                    try? manager.createDirectory(at: backupDir, withIntermediateDirectories: true)
                    let stamp = "\(Int64(Date().timeIntervalSince1970 * 1000))-\(UUID().uuidString).json"
                    try? old.write(to: backupDir.appendingPathComponent(stamp), options: .atomic)
                }
                try? manager.removeItem(at: target)
            }
        }
    }

    func chooseExportDestination(selectedSceneOnly: Bool, defaultIncludeMedia: Bool = true) {
        // The native save panel runs a nested run loop. Own the write before
        // entering it so a delivered package event cannot replace the preview.
        guard let operation = beginPackageWrite() else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.streamShow]
        panel.canCreateDirectories = true
        let defaultName: String
        if selectedSceneOnly, let selectedName = runtime.sceneStore.selected?.name,
           StudioProjectCatalog.validName(selectedName) {
            defaultName = selectedName
        } else {
            defaultName = "Stream Show"
        }
        panel.nameFieldStringValue = defaultName + ".streamshow"
        let includeMediaToggle = NSButton(
            checkboxWithTitle: "Include media files (copy large media and LUTs into package)",
            target: nil, action: nil)
        includeMediaToggle.state = defaultIncludeMedia ? .on : .off
        let hintLabel = NSTextField(wrappingLabelWithString:
            "When unchecked, links media only (relink on target Mac). Stream keys, tokens, private addresses, and machine bookmarks are always excluded.")
        hintLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hintLabel.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [includeMediaToggle, hintLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        stack.frame = NSRect(x: 0, y: 0, width: 460, height: 64)
        panel.accessoryView = stack
        guard panel.runModal() == .OK, let url = panel.url else { finishPackageWrite(operation); return }
        let includeMedia = includeMediaToggle.state == .on
        let chosenName = url.deletingPathExtension().lastPathComponent
        let packageName = StudioProjectCatalog.validName(chosenName) ? chosenName : defaultName
        let snapshot: ExportSnapshot
        do {
            snapshot = try prepareExportSnapshot(name: packageName, includeMedia: includeMedia, selectedSceneOnly: selectedSceneOnly)
        } catch {
            self.error = String(describing: error)
            finishPackageWrite(operation)
            return
        }
        Task { [weak self] in
            defer { self?.finishPackageWrite(operation) }
            do {
                try await Task.detached {
                    try ShowPackageIO.export(documents: snapshot.documents, media: snapshot.media,
                                             name: snapshot.name, includeMedia: includeMedia, to: url)
                }.value
                self?.error = nil
            } catch { self?.error = String(describing: error) }
        }
    }

    func exportPackage(includeMedia: Bool, selectedSceneOnly: Bool) {
        chooseExportDestination(selectedSceneOnly: selectedSceneOnly, defaultIncludeMedia: includeMedia)
    }

    func exportPackage(name: String? = nil, includeMedia: Bool, selectedSceneOnly: Bool, to url: URL) async throws {
        guard let operation = beginPackageWrite() else {
            throw PortableShow.Failure.invalid(error ?? "Wait for the current package operation to finish.")
        }
        defer { finishPackageWrite(operation) }
        let snapshot = try prepareExportSnapshot(name: name, includeMedia: includeMedia, selectedSceneOnly: selectedSceneOnly)
        try await Task.detached {
            try ShowPackageIO.export(documents: snapshot.documents, media: snapshot.media,
                                     name: snapshot.name, includeMedia: includeMedia, to: url)
        }.value
        error = nil
    }

    private struct ExportSnapshot: Sendable {
        let name: String
        let documents: [String: Data]
        let media: [ShowPackageIO.Media]
    }

    private func prepareExportSnapshot(name: String?, includeMedia: Bool, selectedSceneOnly: Bool) throws -> ExportSnapshot {
        runtime.flush()
        let rawDocument = runtime.sceneStore.document
        let document = selectedSceneOnly ? ShowPackageMerger.filterSelectedScene(from: rawDocument) : rawDocument
        var documents: [String: Data] = [:]
        if !selectedSceneOnly {
            for fileName in PortableShow.documentNames {
                if let data = try? Data(contentsOf: directory.appendingPathComponent(fileName)) {
                    documents[fileName] = data
                }
            }
        }
        documents["stream.scenes.v2.json"] = try JSONEncoder().encode(document)
        let packageAssets = try packageAssetContents(includeMedia: includeMedia, documents: &documents,
                                                     filterToReferencedAssets: selectedSceneOnly)
        documents["stream.assets.v1.json"] = try JSONEncoder().encode(packageAssets.document)
        let fallbackName = selectedSceneOnly ? (runtime.sceneStore.selected?.name ?? "Stream Scene") : "Stream Show"
        let resolvedName = name.flatMap { StudioProjectCatalog.validName($0) ? $0 : nil } ?? fallbackName
        return ExportSnapshot(name: resolvedName, documents: documents, media: packageAssets.media)
    }

    private func beginPackageWrite() -> UUID? {
        guard !packageBusy else {
            error = "Wait for the current package operation to finish."
            return nil
        }
        let operation = UUID()
        pendingPackageDrop = nil
        packageWrite = operation
        refreshPackageBusy()
        return operation
    }

    private func finishPackageWrite(_ operation: UUID) {
        guard packageWrite == operation else { return }
        packageWrite = nil
        refreshPackageBusy()
    }

    private func refreshPackageBusy() {
        let busy = latestPackageRead != nil || packageWrite != nil
        if packageBusy != busy { packageBusy = busy }
    }

    // MARK: - Runtime lifecycle hooks for package commit

    private func flushForPackageCommit() {
        runtime.flush()
    }

    private func reloadRuntimeAfterPackageImport(packageName: String,
                                                 mode: ShowImportConflictMode,
                                                 importedScenes: SceneDocument,
                                                 importedAssets: AssetLibraryDocument) async {
        isSwitching = true
        await retireCurrentRuntime(flushBeforeShutdown: false)
        runtime = StudioRuntime()
        observeRuntime()
        runtime.sceneStore.setProjectIdentity(projectID, name: "Studio")
        sceneRecovery = nil
        let library = runtime.dispatcher.assetLibrary
        let monitor = runtime.controller.deviceMonitor
        let summary = ShowPackageMerger.repairSummary(
            packageName: packageName,
            mode: mode,
            importedScenes: importedScenes,
            importedAssets: importedAssets,
            isAssetAccessible: { asset in library.access(for: asset.id)?.isAccessible == true },
            hasAsset: { id in library.asset(withID: id) != nil },
            connectedCameraIDs: monitor.connectedCameraIDs,
            connectedDisplayIDs: monitor.connectedDisplayIDs
        )
        importRepairSummary = summary.hasRepairItems ? summary : nil
        isSwitching = false
    }

    /// Capture retained security grants together with the registry that will be
    /// exported, so Include Media cannot silently become references-only.
    func packageAssetContents(includeMedia: Bool) throws -> (document: AssetLibraryDocument, media: [ShowPackageIO.Media]) {
        var documents: [String: Data] = [:]
        return try packageAssetContents(includeMedia: includeMedia, documents: &documents, filterToReferencedAssets: false)
    }

    /// Bookmark-backed video, pads and scene sounds predate the asset library.
    /// Give their transfer snapshot a portable library identity without editing
    /// the active show or persisting any machine-bound grant in the package.
    func packageAssetContents(includeMedia: Bool, documents: inout [String: Data],
                              filterToReferencedAssets: Bool = false) throws -> (document: AssetLibraryDocument, media: [ShowPackageIO.Media]) {
        var assets = runtime.dispatcher.assetLibrary.assets
        var media: [ShowPackageIO.Media] = []
        var bookmarks: [Data: AssetID] = [:]
        for asset in assets { if let bookmark = asset.bookmarkData { bookmarks[bookmark] = asset.id } }
        var promotedAccess: [AssetID: ResolvedAssetAccess] = [:]
        func visit(_ value: Any) throws -> Any {
            if var record = value as? [String: Any] {
                if let name = record["stingerFileName"] as? String {
                    var file: [String: Any] = ["fileName": name]
                    file["bookmarkData"] = record["stingerBookmarkData"]
                    file["assetIdentifier"] = record["stingerAssetIdentifier"]
                    if let promoted = try visit(file) as? [String: Any] {
                        record["stingerAssetIdentifier"] = promoted["assetIdentifier"]
                    }
                }
                if let fileName = record["fileName"] as? String, !fileName.isEmpty {
                    let existing = (record["assetIdentifier"] as? String).flatMap(UUID.init(uuidString:)).map(AssetID.init)
                    if existing == nil || !assets.contains(where: { $0.id == existing }) {
                        let bookmark = (record["bookmarkData"] as? String).flatMap { Data(base64Encoded: $0) }
                        let id: AssetID
                        if let bookmark, let known = bookmarks[bookmark] { id = known }
                        else {
                            guard assets.count < 2000 else { throw PortableShow.Failure.invalid("A show package can contain at most 2,000 assets.") }
                            id = AssetID()
                            let file = URL(fileURLWithPath: fileName).lastPathComponent
                            assets.append(LibraryAsset(id: id, name: URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent,
                                kind: AssetKind.inferring(fromExtension: URL(fileURLWithPath: file).pathExtension), storage: .linked,
                                fileName: file, lastKnownPath: ""))
                            if let bookmark { bookmarks[bookmark] = id }
                            if includeMedia {
                                guard let bookmark, let resolved = AssetBookmarkCodec.resolve(bookmark) else {
                                    throw PortableShow.Failure.invalid("Cannot include \(file). Relink the source, pad or scene sound before exporting, or turn off Include media.")
                                }
                                let access = ResolvedAssetAccess(url: resolved.url, needsSecurityScope: true)
                                guard access.isAccessible else {
                                    throw PortableShow.Failure.invalid("Cannot include \(file). Relink the source, pad or scene sound before exporting, or turn off Include media.")
                                }
                                promotedAccess[id] = access
                            }
                        }
                        record["assetIdentifier"] = id.rawValue.uuidString
                    }
                }
                for (key, item) in record { record[key] = try visit(item) }
                return record
            }
            if let items = value as? [Any] { return try items.map(visit) }
            return value
        }
        for name in documents.keys.sorted() where name != "stream.assets.v1.json" {
            guard let data = documents[name], data.count <= PortableShow.maximumDocumentBytes else {
                throw PortableShow.Failure.invalid("A show document exceeds 16 MiB.")
            }
            documents[name] = try JSONSerialization.data(withJSONObject: visit(JSONSerialization.jsonObject(with: data)), options: [.sortedKeys])
        }
        if filterToReferencedAssets {
            let referenced = ShowPackageMerger.referencedAssetIDs(in: documents, among: assets)
            assets.removeAll { !referenced.contains($0.id) }
        }
        for i in assets.indices {
            let path = "Assets/\(assets[i].id)/\(URL(fileURLWithPath: assets[i].fileName).lastPathComponent)"
            if includeMedia {
                guard let access = promotedAccess[assets[i].id] ?? runtime.dispatcher.assetLibrary.access(for: assets[i].id), access.isAccessible else {
                    throw PortableShow.Failure.invalid("Cannot include \(assets[i].name). Relink missing assets in Assets, or turn off Include media to transfer references only.")
                }
                assets[i].storage = .projectCopy
                assets[i].relativePath = path
                media.append(.init(access: access, relativePath: path))
            } else { assets[i].storage = .linked; assets[i].relativePath = nil }
            assets[i].bookmarkData = nil; assets[i].lastKnownPath = ""
        }
        return (AssetLibraryDocument(assets: assets, usage: [:]), media)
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
