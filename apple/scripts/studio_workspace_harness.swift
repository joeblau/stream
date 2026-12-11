import AppKit
import Foundation
import StreamCore
import SwiftUI

// Generated runner boundaries use this suite and machine folder rather than
// importing or changing an operator's credentials, preferences or recordings.
enum WorkspaceFixtureDefaults {
    static let name = "stream.workspace-validation.\(UUID())"
    // Share one thread-safe instance so AppStorage observes native control
    // changes made through the fixture's isolated default store.
    nonisolated(unsafe) static let value = UserDefaults(suiteName: name)!
}
enum WorkspaceFixtureStorage {
    static let root = FileManager.default.temporaryDirectory.appendingPathComponent("stream-workspace-\(UUID())")
    static let machineDirectory = root.appendingPathComponent("Machine", isDirectory: true)
    static let recordingsDirectory = machineDirectory.appendingPathComponent("Recordings", isDirectory: true)
}
@MainActor enum WorkspaceFixtureAudio {
    static weak var latest: AudioMixEngine?
    static func makeEngine() -> AudioMixEngine {
        let engine = AudioMixEngine(); latest = engine; return engine
    }
}
@MainActor enum WorkspaceViewReceipts {
    static var appeared: [ObjectIdentifier: Int] = [:]
    static var disappeared: [ObjectIdentifier: Int] = [:]
    static var previewSuppressed: [ObjectIdentifier: Int] = [:]
}

private func require(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !value() { throw NSError(domain: "WorkspaceHarness", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
}

@main @MainActor struct WorkspaceHarness {
    static func main() {
        setbuf(stdout, nil)
        guard CGSessionCopyCurrentDictionary() != nil else {
            print("UNQUALIFIED: shipping MainWindow lifecycle needs a logged-in WindowServer session")
            exit(77)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory); app.finishLaunching()
        Task { @MainActor in
            do { try await run(); exit(0) }
            catch {
                let unqualified = (error as NSError).code == 77
                print("\(unqualified ? "UNQUALIFIED" : "FAIL"): \(error.localizedDescription)")
                exit(unqualified ? 77 : 1)
            }
        }
        app.run()
    }
    static func waitForView(_ workspace: StudioWorkspace, retired: StudioRuntime? = nil, afterDisappearance: Int = 0) async throws {
        let runtime = workspace.runtime, id = ObjectIdentifier(runtime)
        var ready = false
        for _ in 0..<600 {
            if WorkspaceViewReceipts.appeared[id, default: 0] > 0
                && WorkspaceViewReceipts.previewSuppressed[ObjectIdentifier(runtime.controller), default: 0] > 0
                && (retired == nil || WorkspaceViewReceipts.disappeared[ObjectIdentifier(retired!), default: 0] > afterDisappearance) {
                ready = true; break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(ready, "Shipping MainWindow did not appear/retire its actual root within six seconds")
        try await Task.sleep(for: .milliseconds(100))
        try require(runtime.providerAccounts.canRequest(.youtube) && runtime.providerAccounts.canRequest(.twitch),
            "Old MainWindow disappearance permanently closed the current account session")
        try require(runtime.controller.ending.isBound, "MainWindow did not retain/rebind the current ending coordinator (new appear=\(WorkspaceViewReceipts.appeared[id, default: 0]), old disappear=\(retired.map { WorkspaceViewReceipts.disappeared[ObjectIdentifier($0), default: 0] } ?? 0), old ending=\(retired?.controller.ending.isBound ?? false), current accounts=\(runtime.providerAccounts.canRequest(.youtube)))")
        try require(!runtime.controller.isPreviewing && !runtime.controller.outputSessionActive && !runtime.recorder.state.isActive,
            "UI fixture allocated real capture or output")
        let managed = try runtime.controller.managedStart.unwrap("Current runtime has no managed-start binding")
        var unsupported = StreamDestination(name: "Lifecycle-only unsupported provider")
        unsupported.providerBinding = .init(provider: .twitch, channelID: "fixture")
        _ = managed.request(.init(destination: unsupported, settings: .default))
        try require(managed.entries.contains { $0.id == unsupported.id && $0.phase == .blocked }
            && runtime.controller.managedStartHasEntries,
            "MainWindow permanently retired the bound managed-start coordinator/observer")
        managed.cancel(unsupported.id)
        // Local read-only eligibility only: never call Verify or authorize.
        let output = UUID()
        var snapshot = SessionRecoverySnapshot(projectID: workspace.projectID, profileID: workspace.profileID)
        snapshot.remoteEvents = [.init(outputID: output, eventID: "fixture-event", provider: .youtube,
            channelID: "fixture-channel", publisherSessionID: UUID(), capturedAt: Date())]
        workspace.recovery.remoteReview.load(snapshot, context: .init(projectID: workspace.projectID,
            profileID: workspace.profileID, generation: UUID()))
        try require(workspace.recovery.remoteReview.canVerify(output), "UI disappearance retired the current recovery review gate")
        workspace.recovery.remoteReview.load(nil, context: nil)
    }
    static func waitForDiagnostics(_ runtime: StudioRuntime, after time: Date) async throws {
        for _ in 0..<300 {
            if runtime.diagnostics.snapshot.time > time && runtime.diagnostics.snapshot.targetFPS > 0 { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(domain: "WorkspaceHarness", code: 3,
            userInfo: [NSLocalizedDescriptionKey: "Runtime diagnostics did not sample within three seconds"])
    }
    static func run() async throws {
        let root = WorkspaceFixtureStorage.root
        defer {
            try? FileManager.default.removeItem(at: root)
            WorkspaceFixtureDefaults.value.removePersistentDomain(forName: WorkspaceFixtureDefaults.name)
        }
        if CommandLine.arguments.contains("--accessibility-contrast") {
            try await StudioAccessibilityHarness.runContrastOnly()
            return
        }
        // Provision only our own catalog/profile before startup so the app's
        // first-launch legacy copy never reads the operator's App Group files.
        let seededCatalog = StudioProjectCatalog()
        let seededDirectory = root.appendingPathComponent(StudioProjectCatalog.relativeDirectory(
            project: seededCatalog.selectedProjectID, profile: seededCatalog.selectedProfileID))
        try FileManager.default.createDirectory(at: seededDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(seededCatalog).write(to: root.appendingPathComponent("projects.v1.json"))
        let workspace = StudioWorkspace(root: root)
        if CommandLine.arguments.contains("--layer-geometry") {
            try await LayerGeometryHarness.run(workspace: workspace)
            workspace.runtime.providerAccounts.shutdown()
            return
        }
        if CommandLine.arguments.contains("--scene-reordering") {
            try SceneBrowserReorderingHarness.run(runtime: workspace.runtime, directory: seededDirectory)
            try await SceneBrowserReorderingHarness.menuOwnership(workspace: workspace)
            workspace.runtime.providerAccounts.shutdown()
            return
        }
        if CommandLine.arguments.contains("--viewer-freshness") {
            try await ProviderViewerUIFixture.run()
            workspace.runtime.providerAccounts.shutdown()
            return
        }
        if CommandLine.arguments.contains("--show-scheduling") {
            try await StudioAccessibilityHarness.showScheduling(workspace: workspace)
            workspace.runtime.providerAccounts.shutdown()
            return
        }
        // No view has ever been attached: counters still belong to the live
        // runtime rather than depending on the diagnostics panel's visibility.
        try await waitForDiagnostics(workspace.runtime, after: Date())
        WorkspaceFixtureDefaults.value.set(true, forKey: "onboarding.hasCompletedFirstRun")
        WorkspaceFixtureDefaults.value.set(false, forKey: "studio.showDiagnostics")
        try require(!StudioAutomationEndpoint.shared.interactionIsBlocked(), "Idle studio unexpectedly blocks automation")
        workspace.permissionChoicePending = true
        try require(StudioAutomationEndpoint.shared.interactionIsBlocked(), "Automation bypassed the workspace permission choice")
        workspace.permissionChoicePending = false
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1440, height: 900),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: WorkspaceApplicationRoot(workspace: workspace))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.contentView = nil; window.close() }
        try await waitForView(workspace)
        if CommandLine.arguments.contains("--accessibility-native-controls") {
            try await StudioAccessibilityHarness.runNativeControls(workspace: workspace, window: window)
            return
        }
        if CommandLine.arguments.contains("--accessibility") || CommandLine.arguments.contains("--accessibility-local") {
            try await StudioAccessibilityHarness.run(workspace: workspace, window: window)
            return
        }
        let initialRuntime = workspace.runtime
        let firstAppear = WorkspaceViewReceipts.appeared[ObjectIdentifier(initialRuntime), default: 0]
        let firstDisappear = WorkspaceViewReceipts.disappeared[ObjectIdentifier(initialRuntime), default: 0]
        window.contentView = nil
        for _ in 0..<600 {
            if WorkspaceViewReceipts.disappeared[ObjectIdentifier(initialRuntime), default: 0] > firstDisappear { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(WorkspaceViewReceipts.disappeared[ObjectIdentifier(initialRuntime), default: 0] > firstDisappear,
            "Owned window detachment did not trigger actual MainWindow disappearance")
        try require(initialRuntime.providerAccounts.canRequest(.youtube), "Window detach closed current accounts")
        try await waitForDiagnostics(initialRuntime, after: Date())
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        for _ in 0..<600 {
            if WorkspaceViewReceipts.appeared[ObjectIdentifier(initialRuntime), default: 0] > firstAppear { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(workspace.runtime === initialRuntime && WorkspaceViewReceipts.appeared[ObjectIdentifier(initialRuntime), default: 0] > firstAppear,
            "Window reattachment did not reopen the actual same-runtime MainWindow")
        try await waitForView(workspace)
        print("PASS: actual shipping MainWindow owned window detach/reattach retains accounts, rebinds ending and keeps managed-start/recovery gates open; capture explicitly suppressed")
        print("PASS: runtime diagnostics update before any view exists and while diagnostics are hidden or the window is detached")
        for starter in StudioStarter.allCases {
            let scene = starter.scene(camera: nil, screen: nil, profile: .default)
            let decoded = try JSONDecoder().decode(Scene.self, from: JSONEncoder().encode(scene))
            try require(decoded == scene && Set(scene.layers.map(\.id)).count == scene.layers.count, "Starter scene did not round trip with unique editable IDs")
        }
        let privacy = ProgramPrivacyGate()
        let hidden = LayerNode(name: "Private overlay", payload: .text(TextSourcePayload(text: "Private content")), transform: .fullscreen)
        let overlayContext = OverlayContext(overlays: [hidden], defaultBackground: nil)
        ProjectOverlayStore.shared.publish(overlayContext)
        privacy.setScene(Scene(name: "Offline", layers: []))
        try require(privacy.overlays().overlays.isEmpty && privacy.sceneSnapshot()?.name == "Offline", "Offline hold leaked a new project overlay")
        privacy.setScene(nil)
        try require(privacy.overlays().overlays.count == 1, "Explicit privacy restore lost overlays")
        ProjectOverlayStore.shared.publish(.empty)
        try require(DesktopStorage.projectDirectory.standardizedFileURL.path == seededDirectory.standardizedFileURL.path,
                    "Studio did not preserve the previously active workspace directory")
        let dispatcher = workspace.runtime.dispatcher
        dispatcher.execute(.openSettings(nil))
        // Settings has its own window, found by the identifier the app gives it.
        func settingsWindow() -> NSWindow? {
            NSApp.windows.first { $0.identifier?.rawValue == "studio.settings" && $0.isVisible }
        }
        for _ in 0..<100 where settingsWindow() == nil { try await Task.sleep(for: .milliseconds(20)) }
        try require(settingsWindow() != nil, "Settings did not open in its own window")
        dispatcher.execute(.closeSettings)
        for _ in 0..<100 where settingsWindow() != nil { try await Task.sleep(for: .milliseconds(20)) }
        try require(settingsWindow() == nil, "Settings window did not close")
        print("PASS: legacy workspace opens in place and Settings opens and closes in its own window")
        dispatcher.execute(.setDirectLiveEditing(true))
        let layerCount = workspace.runtime.previewProgram.stagedScene!.layers.count
        let added = dispatcher.execute(.addLayer(.shape(ShapeSourcePayload()), in: nil))
        try require(added.error == nil, "Add Layer rejected a shape in the active scene")
        let newLayer = try (workspace.runtime.previewProgram.stagedScene?.layers.last).unwrap("Added layer is missing")
        try await Task.sleep(for: .milliseconds(250))
        try require(workspace.runtime.previewProgram.stagedScene?.layers.count == layerCount + 1, "Staged layer was lost")
        try require(workspace.runtime.sceneStore.selected?.layers.last?.id == newLayer.id, "Live scene did not retain added layer")
        try require(workspace.runtime.sceneStore.selectedLayerIDs == [newLayer.id], "Outline deselected added layer")
        dispatcher.execute(.undo)
        print("PASS: Add Layer persists and selects the new shape across live outline updates")
        let runtime = workspace.runtime
        runtime.previewProgram.setDirectLiveEditing(false)
        let publicEvent = try JSONSerialization.data(withJSONObject: ["action": "event", "timestamp": 1_800_000_000,
            "payload": ["connectionIdentifier": "fixture/channel", "eventTypeId": 5,
                "eventPayload": ["liveChatMessageId": "fixture", "text": "Hello 世界", "author": ["displayName": "Producer"]]]])
        runtime.chat.receive(publicEvent)
        let message = try runtime.chat.queue.messages.first.unwrap("Shared chat did not ingest public message")
        runtime.chat.enqueue(message.id); runtime.chat.createSlot()
        let slot = try runtime.chat.selectedSlot.unwrap("Comment slot was not created in staged scene")
        let programBefore = runtime.previewProgram.programScene
        runtime.chat.show(message.id)
        try require(runtime.previewProgram.programScene == programBefore, "Showing a staged comment changed Program before Take")
        try require(runtime.previewProgram.stagedScene?.layers.first(where: { $0.id == slot })?.isVisible == true, "Queued comment was not shown in staged scene")
        _ = runtime.dispatcher.execute(.take)
        try require(runtime.previewProgram.programScene?.layers.first(where: { $0.id == slot })?.isVisible == true, "Take did not publish the selected comment")
        runtime.chat.hide()
        try require(runtime.previewProgram.stagedScene?.layers.first(where: { $0.id == slot })?.isVisible == false, "Comment Hide missed the staged slot")
        try require(runtime.previewProgram.programScene?.layers.first(where: { $0.id == slot })?.isVisible == true, "Comment Hide changed Program without Take")
        runtime.recoveryBinding?.checkpoint()
        await workspace.recovery.flush()
        let recoveryURL = root.appendingPathComponent("SessionRecovery/current.v1.json")
        let snapshot = try JSONDecoder().decode(SessionRecoverySnapshot.self, from: Data(contentsOf: recoveryURL))
        try require(snapshot.projectID == workspace.projectID && snapshot.profileID == workspace.profileID, "Recovery checkpoint captured wrong context")
        var altered = runtime.previewProgram.stagedScene!
        altered.layers[0].isVisible.toggle(); runtime.previewProgram.stage(altered)
        await workspace.recovery.restoreLocalContext?(snapshot)
        try require(runtime.previewProgram.stagedScene?.layers.first?.isVisible == snapshot.stagedLayers.first?.isVisible, "Explicit recovery failed to restore staged geometry/visibility")
        try require(!runtime.controller.outputSessionActive && !runtime.recorder.state.isActive, "Recovery started an output")
        workspace.recovery.reviewRecordings?()
        try require(workspace.showRecordingLibrary, "Recovery did not open attached recording library")

        // Portable show + .cube LUT export/import verification (#155 + #108 AC 3).
        let lutCubeBytes = Data((["LUT_3D_SIZE 2"] + (0..<8).map { "\($0 % 2) \(($0 / 2) % 2) \($0 / 4)" }).joined(separator: "\n").utf8)
        let lutFileURL = root.appendingPathComponent("workspace-look.cube")
        try lutCubeBytes.write(to: lutFileURL)
        let unusedFileURL = root.appendingPathComponent("unused-asset.png")
        let unusedPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a1p8AAAAASUVORK5CYII=")!
        try unusedPNG.write(to: unusedFileURL)
        let lutAsset = try (await workspace.runtime.dispatcher.assetLibrary.importFile(at: lutFileURL, mode: .copy)).unwrap("LUT asset import failed")
        let unusedAsset = try (await workspace.runtime.dispatcher.assetLibrary.importFile(at: unusedFileURL, mode: .copy)).unwrap("Unused asset import failed")
        let selectedSceneBeforeExport = try workspace.runtime.sceneStore.selected.unwrap("Selected scene missing")
        let firstLayerID = try (selectedSceneBeforeExport.layers.first?.id).unwrap("First layer missing")
        var gradedEffects = SourceEffects()
        gradedEffects.lut.assetID = lutAsset.id
        gradedEffects.lut.intensity = 0.85
        let setLUTResult = workspace.runtime.dispatcher.execute(.setLayerSourceEffects(firstLayerID, gradedEffects, in: selectedSceneBeforeExport.id))
        try require(setLUTResult.error == nil, "Applying LUT to layer failed: \(setLUTResult.error?.description ?? "")")
        if !workspace.runtime.previewProgram.directLiveEditing {
            _ = workspace.runtime.dispatcher.execute(.take)
        }
        for _ in 0..<300 {
            if LUTTableStore.shared.entry(lutAsset.id)?.cube.dimension == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(LUTTableStore.shared.entry(lutAsset.id)?.cube.dimension == 2, "Original .cube LUT did not load in LUTTableStore")

        let scenePackageURL = root.appendingPathComponent("SelectedSceneLUT.streamshow", isDirectory: true)
        let refPackageURL = root.appendingPathComponent("SelectedSceneLUTRef.streamshow", isDirectory: true)
        let fullPackageURL = root.appendingPathComponent("FullShowLUT.streamshow", isDirectory: true)
        try await workspace.exportPackage(name: "Selected Scene LUT", includeMedia: true, selectedSceneOnly: true, to: scenePackageURL)
        try await workspace.exportPackage(name: "Selected Scene LUT Ref", includeMedia: false, selectedSceneOnly: true, to: refPackageURL)
        try await workspace.exportPackage(name: "Full Show LUT", includeMedia: true, selectedSceneOnly: false, to: fullPackageURL)

        let scenePkgPreview = try ShowPackageIO.preview(scenePackageURL)
        try require(scenePkgPreview.defaultImportMode == .mergeScenes && scenePkgPreview.includedMedia,
            "Selected-scene package did not report mergeScenes default with included media")
        try require(scenePkgPreview.manifest.files.contains(where: { $0.path.hasSuffix("/workspace-look.cube") }),
            "Selected-scene export omitted referenced .cube LUT")
        try require(!scenePkgPreview.manifest.files.contains(where: { $0.path.hasSuffix("/unused-asset.png") }),
            "Selected-scene export leaked unreferenced asset")
        let fullPkgPreview = try ShowPackageIO.preview(fullPackageURL)
        try require(fullPkgPreview.defaultImportMode == .replaceShow
            && fullPkgPreview.manifest.files.contains(where: { $0.path.hasSuffix("/workspace-look.cube") })
            && fullPkgPreview.manifest.files.contains(where: { $0.path.hasSuffix("/unused-asset.png") }),
            "Full-show export did not default to replaceShow or include show assets")

        // Merge selected-scene package and verify remapped .cube LUT reloads cleanly.
        let beforeMergeCount = workspace.runtime.sceneStore.scenes.count
        let retiredBeforeMerge = workspace.runtime
        workspace.previewPackage(scenePackageURL)
        for _ in 0..<300 {
            if !workspace.packageBusy && workspace.importPreview?.url == scenePackageURL { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(workspace.importPreview?.url == scenePackageURL, "Scene LUT package preview failed")
        await workspace.importPreviewedPackage(mode: .mergeScenes)
        try await waitForView(workspace, retired: retiredBeforeMerge)
        try require(workspace.runtime.sceneStore.scenes.count == beforeMergeCount + 1,
            "mergeScenes did not append imported LUT scene")
        let mergedScene = try workspace.runtime.sceneStore.scenes.last.unwrap("Merged scene missing")
        try require(mergedScene.name == "\(selectedSceneBeforeExport.name) (Imported)",
            "mergeScenes did not deduplicate conflicting scene name")
        let mergedLUTID = try mergedScene.layers.compactMap({ $0.effectOverrides?.lut.assetID }).first.unwrap("Merged scene lost LUT assetID")
        try require(mergedLUTID != lutAsset.id, "Merged scene did not remap LUT assetID")
        for _ in 0..<300 {
            if LUTTableStore.shared.entry(mergedLUTID)?.cube.dimension == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(LUTTableStore.shared.entry(mergedLUTID)?.cube.dimension == 2,
            "Imported copied .cube LUT did not reload into LUTTableStore after mergeScenes")

        // Merge references-only LUT package and verify repair summary flags missing LUT.
        let retiredBeforeRef = workspace.runtime
        workspace.previewPackage(refPackageURL)
        for _ in 0..<300 {
            if !workspace.packageBusy && workspace.importPreview?.url == refPackageURL { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await workspace.importPreviewedPackage(mode: .mergeScenes)
        try await waitForView(workspace, retired: retiredBeforeRef)
        try require(workspace.importRepairSummary?.missingLUTNames.contains("workspace-look") == true,
            "References-only LUT import did not flag missing LUT in importRepairSummary")

        // Replace full show and verify backup history + reloaded .cube LUT.
        let retiredBeforeReplace = workspace.runtime
        workspace.previewPackage(fullPackageURL)
        for _ in 0..<300 {
            if !workspace.packageBusy && workspace.importPreview?.url == fullPackageURL { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await workspace.importPreviewedPackage(mode: .replaceShow)
        try await waitForView(workspace, retired: retiredBeforeReplace)
        try require(!workspace.sceneBackups.isEmpty, "replaceShow did not retain a pre-import scene backup")
        let replacedLUTID = try workspace.runtime.sceneStore.scenes.flatMap(\.layers).compactMap({ $0.effectOverrides?.lut.assetID }).first.unwrap("Replaced show lost LUT assetID")
        try require(replacedLUTID != lutAsset.id && replacedLUTID != mergedLUTID, "replaceShow did not remap LUT assetID")
        for _ in 0..<300 {
            if LUTTableStore.shared.entry(replacedLUTID)?.cube.dimension == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(LUTTableStore.shared.entry(replacedLUTID)?.cube.dimension == 2,
            "Imported copied .cube LUT did not reload into LUTTableStore after replaceShow")
        _ = unusedAsset
        print("PASS: portable show + .cube LUT export (full & selected-scene), mergeScenes deduplication/reload, missing-LUT repair summary, and replaceShow backup/reload")

        // A truncated current scene file must offer explicit recovery, retain
        // the unreadable original, and never start an output after relaunch.
        workspace.runtime.flush()
        let selectedDirectory = DesktopStorage.projectDirectory
        let currentURL = selectedDirectory.appendingPathComponent("stream.scenes.v2.json")
        _ = workspace.runtime.dispatcher.execute(.renameScene(workspace.runtime.sceneStore.scenes[0].id, to: "Last Saved"))
        workspace.runtime.flush()
        try Data("truncated-scene-document".utf8).write(to: currentURL)
        let restarted = StudioWorkspace(root: root)
        let retiredRestart = restarted.runtime
        host.rootView = WorkspaceApplicationRoot(workspace: restarted)
        try await waitForView(restarted)
        let recovery = try restarted.sceneRecovery.unwrap("Corrupt scenes did not offer backup recovery")
        try require(!restarted.runtime.controller.streamState.isActive && !restarted.runtime.recorder.state.isActive, "Recovery started an output")
        let preserved = try FileManager.default.contentsOfDirectory(at: selectedDirectory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.contains("corrupt") }
        try require(preserved.contains { (try? Data(contentsOf: $0)) == Data("truncated-scene-document".utf8) }, "Corrupt original was not preserved")
        restarted.error = "Fixture previous restore error"
        await restarted.restore(recovery)
        try await waitForView(restarted, retired: retiredRestart)
        try require(restarted.sceneRecovery == nil, "Successful restore kept recovery pending")
        try require(restarted.error == nil, "Successful restore kept the previous error banner")
        try require(restarted.runtime.sceneStore.scenes.map(\.name) == recovery.document.scenes.map(\.name), "Accepted backup did not restore scenes")
        print("PASS: actual shipping App root identity/environment chain recreates MainWindow after backup restore; old disappear cannot retire new accounts/managed start")
        await RecordingTerminationDelegate.finishSession?()
        print("PASS: shared chat staging/Take, recovery binding and attached library")
        print("Qualification: shipping Workspace switching/recovery logic; temporary machine/project/preferences and generated credential/microphone/legacy-migration boundaries; no operator credentials, real capture or provider calls")
    }
}

private extension Optional {
    func unwrap(_ message: String) throws -> Wrapped {
        guard let value = self else { throw NSError(domain: "WorkspaceHarness", code: 2, userInfo: [NSLocalizedDescriptionKey: message]) }
        return value
    }
}
