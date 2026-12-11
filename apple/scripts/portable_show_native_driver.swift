import AppKit
import CryptoKit
import Foundation
import StreamCore

private func require(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !value() { throw NSError(domain: "PortableNativeDriver", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
}

@main @MainActor struct PortableShowNativeDriver {
    static var ownedApplication: NSRunningApplication?
    static var receiptDirectory: URL!
    static func main() {
        setbuf(stdout, nil)
        guard CGSessionCopyCurrentDictionary() != nil else { print("UNQUALIFIED: native package entry needs a logged-in WindowServer"); exit(77) }
        let app = NSApplication.shared; app.setActivationPolicy(.accessory); app.finishLaunching()
        Task { @MainActor in
            do { try await run(); exit(0) }
            catch { print("FAIL: \(error.localizedDescription)"); ownedApplication?.forceTerminate(); exit(1) }
        }
        app.run()
    }
    static func run() async throws {
        guard CommandLine.arguments.count == 3 else { throw NSError(domain: "PortableNativeDriver", code: 2) }
        let appURL = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).resolvingSymlinksInPath()
        let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: appURL.appendingPathComponent("Contents/Info.plist")), format: nil) as! [String: Any]
        let identifier = info["CFBundleIdentifier"] as! String
        try require(identifier.hasPrefix("com.joeblau.Stream.fixture.portable."), "Refusing to launch an app outside our generated fixture identity")
        // LaunchServices open-file delivery targets the canonical instance.
        // An LS-launched forced-new instance can acknowledge launch while file
        // events go to a different instance; that does not qualify this app.
        for previous in NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            where previous.bundleURL?.resolvingSymlinksInPath() == appURL {
            previous.terminate()
            for _ in 0..<500 {
                if previous.isTerminated { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            if !previous.isTerminated { previous.forceTerminate() }
        }
        receiptDirectory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Containers/\(identifier)/Data/Library/Application Support/StreamPortableFixture", isDirectory: true)
        let outside = root.appendingPathComponent("owned-outside-denied.txt")
        try Data("Owned sandbox denial fixture".utf8).write(to: outside)
        let repair = root.appendingPathComponent("owned-repair.png")
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a1p8AAAAASUVORK5CYII=")!
        try png.write(to: repair)

        let copyID = AssetID(), linkID = AssetID()
        let cameraSource = SourceDefinition(name: "Studio Camera", payload: .camera(.init(deviceID: "fixture-camera-uid")))
        let screenSource = SourceDefinition(name: "Demo Display", payload: .screen(.init(target: .display, targetIdentifier: "12345")))
        let layer = LayerNode(name: "Transferred text", payload: .text(TextSourcePayload(text: "Owned native package")), transform: .fullscreen)
        let cameraLayer = LayerNode(name: "Studio Camera", sourceID: cameraSource.id, payload: cameraSource.payload, transform: .fullscreen)
        let screenLayer = LayerNode(name: "Demo Display", sourceID: screenSource.id, payload: screenSource.payload, transform: .fullscreen)
        var document = SceneDocument.makeDefault()
        document.sources = [cameraSource, screenSource]
        let scene = Scene(name: "Native Imported Scene", layers: [layer, cameraLayer, screenLayer])
        document.scenes = [scene]; document.selectedID = scene.id
        var effects = SourceEffects(); effects.lut.assetID = copyID
        document.scenes[0].layers[0].effectOverrides = effects
        let cube = Data((["LUT_3D_SIZE 2"] + (0..<8).map { "\($0 % 2) \(($0 / 2) % 2) \($0 / 4)" }).joined(separator: "\n").utf8)
        let cubeURL = root.appendingPathComponent("owned-look.cube"); try cube.write(to: cubeURL)
        let cubePath = "Assets/\(copyID)/owned-look.cube"
        let assets = AssetLibraryDocument(assets: [
            LibraryAsset(id: copyID, name: "Owned LUT", kind: .other, storage: .projectCopy, relativePath: cubePath, fileName: "owned-look.cube", lastKnownPath: ""),
            LibraryAsset(id: linkID, name: "Missing linked PNG", kind: .image, storage: .linked,
                bookmarkData: Data("fixture-bookmark-sentinel".utf8), fileName: "owned-repair.png", lastKnownPath: repair.path)
        ])
        let secret = "fixture-secret-must-not-transfer"
        let documents: [String: Data] = [
            "stream.scenes.v2.json": try JSONEncoder().encode(document),
            "stream.assets.v1.json": try JSONEncoder().encode(assets),
            "desktop.settings.v1.json": try JSONSerialization.data(withJSONObject: [
                "streamKey": secret, "rtmpURL": "rtmp://127.0.0.1/private", "token": secret, "bookmarkData": "fixture-bookmark-sentinel"
            ])
        ]
        let package = root.appendingPathComponent("Owned Native.streamshow", isDirectory: true)
        try ShowPackageIO.export(documents: documents,
            media: [.init(access: ResolvedAssetAccess(url: cubeURL, needsSecurityScope: false), relativePath: cubePath)],
            name: "Native Imported Show", includeMedia: true, to: package)
        let initialFiles = try packageBytes(package)
        for (_, bytes) in initialFiles {
            let text = String(decoding: bytes, as: UTF8.self)
            try require(!text.contains(secret) && !text.contains("127.0.0.1") && !text.contains("fixture-bookmark-sentinel") && !text.contains(repair.path)
                && !text.contains("fixture-camera-uid") && !text.contains("\"12345\""),
                "Portable package persisted fixture credentials, private endpoint, hardware device ID, or machine grant")
        }

        let launch = NSWorkspace.OpenConfiguration()
        launch.addsToRecentItems = false
        launch.environment = ["STREAM_PORTABLE_OUTSIDE": outside.path]
        ownedApplication = try await NSWorkspace.shared.openApplication(at: appURL, configuration: launch)
        print("Stage: launched owned shipping sandbox app PID \(ownedApplication!.processIdentifier)")
        try require(ownedApplication?.bundleURL?.resolvingSymlinksInPath() == appURL, "LaunchServices returned another app")
        defer { ownedApplication?.terminate() }
        var ready = try await wait(phase: "ready")
        try require(ready.outsideDenied, "Actual sandbox enforcement was not proved")
        ready = try await command("inspect")
        try require(ready.outputsIdle && ready.rootAppeared, "Shipping App root did not appear without outputs/capture")
        for _ in 0..<300 {
            if ownedApplication?.isFinishedLaunching == true && ready.studioWindowVisible { break }
            ready = try await command("inspect")
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(ownedApplication?.isFinishedLaunching == true && ready.studioWindowVisible && ready.studioWindows == 1,
            "Actual shipping studio window was not visible after native application launch completed")
        print("Stage: actual native launch finished with one visible owned Studio window")

        if ProcessInfo.processInfo.environment["STREAM_PORTABLE_CONTENT_ONLY"] == "1" {
            let content = try await command("mediaContent")
            try require(content.mediaContentQualified && content.assetMetadataQualified, "Focused native media content proof did not finish")
            print("PASS: focused signed-sandbox package content: unsafe asset metadata rejected; normal video/pad/playlist/scene-sound/stinger references remap with grants excluded; copied video decodes and AVAudioFile verifies copied/repaired WAV PCM after originals removed; active workspace unchanged")
            _ = try await command("quit")
            for _ in 0..<500 {
                if ownedApplication?.isTerminated == true { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            try require(ownedApplication?.isTerminated == true, "Focused native content app did not quit")
            print("Focused content proof does not qualify the keyboard picker or full sound-pad AVAssetReader path.")
            return
        }

        let initialSceneIDs = ready.sceneIDs
        let open = NSWorkspace.OpenConfiguration(); open.addsToRecentItems = false
        open.environment = launch.environment

        // 1. LaunchServices delivery + Keyboard Escape cancel qualification.
        print("Stage: sending actual LaunchServices package delivery for keyboard Escape cancel")
        let delivered = try await NSWorkspace.shared.open([package], withApplicationAt: appURL, configuration: open)
        print("Stage: LaunchServices delivery returned PID \(delivered.processIdentifier)")
        try require(delivered.processIdentifier == ownedApplication?.processIdentifier,
            "Open-file delivery targeted another instance of the owned fixture")
        var preview: PortableNativeReport?
        for _ in 0..<100 {
            let state = try await command("inspect")
            if portableSameFile(state.previewPath, package.path) && state.previewName == "Native Imported Show" { preview = state; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let preview else { throw NSError(domain: "PortableNativeDriver", code: 3, userInfo: [NSLocalizedDescriptionKey: "Actual LaunchServices open-file did not reach shipping package receiver/preview"]) }
        try require(preview.sceneIDs == initialSceneIDs && preview.previewDeliveries == 1 && preview.studioWindows == 1
            && preview.previewDefaultMode == "replaceShow",
            "Open-file duplicated preview, imported before confirmation, or picked wrong default mode")
        let canceledByKeyboard = try await command("keyboardCancel")
        try require(canceledByKeyboard.keyboardCancelQualified && canceledByKeyboard.previewPath == nil
            && canceledByKeyboard.sceneIDs == initialSceneIDs && canceledByKeyboard.studioWindows == 1,
            "Keyboard Escape did not cancel ShowPackagePreviewSheet without importing")
        print("PASS: actual ShowPackagePreviewSheet keyboard Escape dismissed preview without importing")

        // 2. LaunchServices delivery + delayed beyond event return + Keyboard Tab/Return confirm qualification.
        print("Stage: sending second LaunchServices delivery for keyboard Tab/Return confirmation")
        _ = try await NSWorkspace.shared.open([package], withApplicationAt: appURL, configuration: open)
        var secondPreview: PortableNativeReport?
        for _ in 0..<100 {
            let state = try await command("inspect")
            if portableSameFile(state.previewPath, package.path) && state.previewDeliveries == 2 { secondPreview = state; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try require(secondPreview != nil, "Second LaunchServices delivery did not reopen ShowPackagePreviewSheet")
        // The event has returned before explicit keyboard confirmation.
        // No fixture package access lease extends the native grant lifetime.
        try await Task.sleep(for: .milliseconds(1_250))
        let confirmedByKeyboard = try await command("keyboardConfirm")
        try require(confirmedByKeyboard.keyboardConfirmQualified && confirmedByKeyboard.outputsIdle
            && confirmedByKeyboard.studioWindows == 1 && confirmedByKeyboard.sceneNames == ["Native Imported Scene"]
            && confirmedByKeyboard.sceneIDs.count == 1 && confirmedByKeyboard.sceneIDs[0] != scene.id.rawValue
            && confirmedByKeyboard.assetIDs.count == 2 && !confirmedByKeyboard.assetIDs.contains(copyID.rawValue)
            && !confirmedByKeyboard.assetIDs.contains(linkID.rawValue) && confirmedByKeyboard.includedBytes == cube
            && confirmedByKeyboard.lutLoadedDimension == 2 && !confirmedByKeyboard.linkedReadable
            && confirmedByKeyboard.backupCount >= 1
            && confirmedByKeyboard.repairMissingAssets.contains("Missing linked PNG")
            && confirmedByKeyboard.repairUnavailableSources.contains("Studio Camera")
            && confirmedByKeyboard.repairUnavailableSources.contains("Demo Display"),
            "Keyboard Return import lost remapped identities, copied .cube LUT load, backup, or repair summary (report=\(confirmedByKeyboard))")
        print("PASS: actual signed sandbox denies owned outside read; LaunchServices→shipping public event intake→ShowPackagePreviewSheet keyboard Tab/Return→replaceShow import with backup, remapped scene/assets/loaded 2³ .cube LUT, repair summary (missing linked PNG + redacted camera/display), private redaction and idle outputs")

        // 3. Rebound delivery after runtime reload + NSItemProvider scene drop with mergeScenes conflict deduplication.
        _ = try await NSWorkspace.shared.open([package], withApplicationAt: appURL, configuration: open)
        var rebound: PortableNativeReport?
        for _ in 0..<100 {
            let state = try await command("inspect")
            if portableSameFile(state.previewPath, package.path) && state.previewDeliveries == 3 { rebound = state; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try require(rebound?.sceneIDs == confirmedByKeyboard.sceneIDs && rebound?.studioWindows == 1,
            "Reloaded runtime root lost native file binding or duplicated its window")
        _ = try await command("cancelPreview")

        let dropped = try await command("drop")
        try require(dropped.previewName == "Native Drop Show" && dropped.previewDefaultMode == "mergeScenes"
            && dropped.sceneIDs == confirmedByKeyboard.sceneIDs,
            "Actual NSItemProvider did not reach shipping drop/preview boundary or default to mergeScenes")
        let merged = try await command("import")
        try require(merged.sceneNames == ["Native Imported Scene", "Native Imported Scene (Imported)"]
            && merged.sceneIDs.first == confirmedByKeyboard.sceneIDs.first
            && merged.assetIDs == confirmedByKeyboard.assetIDs
            && merged.includedBytes == cube && merged.lutLoadedDimension == 2 && !merged.linkedReadable,
            "Default mergeScenes import did not deduplicate conflicting scene name or preserve existing .cube LUT and missing linked asset")
        print("PASS: actual NSItemProvider scene-package drop defaults to mergeScenes, deduplicates conflicting scene name, and preserves existing .cube LUT and assets")

        let multipleDrop = try await command("dropMultiple")
        try require(multipleDrop.error == "Open one show package at a time." && multipleDrop.previewPath == nil
            && multipleDrop.sceneIDs == merged.sceneIDs, "Multiple typed package drop did not preserve current show")
        let mixedDrop = try await command("dropMixed")
        try require(mixedDrop.previewName == "Native Mixed Drop Show" && mixedDrop.sceneIDs == merged.sceneIDs,
            "Nonpackage first item hid the actual dropped package")
        _ = try await command("cancelPreview")
        let latestDrop = try await command("dropThenOpen")
        try require(latestDrop.previewName == "Latest Explicit Preview" && latestDrop.sceneIDs == merged.sceneIDs,
            "Delayed drop replaced explicit preview")
        _ = try await command("cancelPreview")
        let changed = try await command("changedPreview")
        try require(changed.error == "The package changed after its preview. Open it again before importing."
            && changed.sceneIDs == merged.sceneIDs,
            "Changed preview imported unconfirmed package or modified the active show")
        _ = try await command("cancelPreview")
        print("PASS: actual NSItemProvider mixed/multiple/deferred drop intake preserves current show and latest preview; changed package confirmation rejects without mutation")

        // 4. Honest real shipping NSOpenPanel attempt (never fabricated).
        let chooser = try await command("chooser", path: package.path)
        let chooserQualified = chooser.phase == "ack" && portableSameFile(chooser.previewPath, package.path)
        print(chooserQualified ? "PASS: real shipping NSOpenPanel selected the owned package via local event dispatch" : "UNQUALIFIED: remote native NSOpenPanel Powerbox selection; actual panel cancelled/aborted, no fabricated success (in-process ShowPackagePreviewSheet keyboard Escape/Tab/Return PASSED)")
        _ = try await command("cancelPreview")

        // 5. Missing linked asset repair via LaunchServices grant -> persisted app-scope bookmark.
        _ = try await NSWorkspace.shared.open([repair], withApplicationAt: appURL, configuration: open)
        let linked = try await command("relinkOpened", path: repair.path)
        try require(linked.scopeGranted && linked.linkedReadable && linked.sceneIDs == merged.sceneIDs,
            "Shipping relink could not persist/read a real LaunchServices user-selected grant")
        print("PASS: actual native file grant→shipping missing-linked-asset repair→app-scope bookmark")

        // 6. Media portability & production AVAudioFile sound-pad PCM + nonzero Program mix.
        let mediaProof = try await command("mediaPortable")
        try require(mediaProof.mediaQualified && mediaProof.assetMetadataQualified, "Native package media/metadata qualification did not finish")
        print("PASS: actual sandbox package metadata rejects unsafe/undeclared/duplicate assets; normal video/pad/playlist/scene-sound/stinger portability, copied video decode and production sound-pad PCM/nonzero Program mix after original removal, same-ID missing-reference Assets repair, and unchanged live show")

        // 7. Repeated non-package delivery preserves current show & single Studio window.
        for _ in 0..<2 { _ = try await NSWorkspace.shared.open([repair], withApplicationAt: appURL, configuration: open) }
        var ignored = linked
        for _ in 0..<100 {
            ignored = try await command("inspect")
            if ignored.repairDeliveries == 3 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try require(ignored.repairDeliveries == 3 && ignored.previewPath == nil && ignored.studioWindows == 1
            && ignored.sceneIDs == merged.sceneIDs && ignored.outputsIdle,
            "Repeated actual non-package events closed the studio or opened a package preview")

        // 8. Normal Quit + Cold sandbox restart persistence check.
        _ = try await command("quit")
        for _ in 0..<500 {
            if ownedApplication?.isTerminated == true { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(ownedApplication?.isTerminated == true, "Owned fixture app did not quit within five seconds")
        ownedApplication = try await NSWorkspace.shared.openApplication(at: appURL, configuration: launch)
        let restart = try await wait(phase: "ready")
        try require(restart.outsideDenied, "Cold sandbox restart unexpectedly read an unrelated ungranted sibling")
        let restored = try await command("inspect")
        try require(restored.sceneNames == merged.sceneNames && restored.sceneIDs == merged.sceneIDs
            && restored.assetIDs == merged.assetIDs && restored.linkedReadable
            && restored.includedBytes == cube && restored.lutLoadedDimension == 2 && restored.outputsIdle,
            "Cold restart lost persisted scenes, remapped IDs, copied/loaded .cube LUT or actual scoped bookmark")
        try require(try packageBytes(package) == initialFiles, "Native import/relink modified the transferred source package")
        _ = try await command("quit")
        print("PASS: real sandbox cold restart reopens persisted scenes, copied/loaded 2³ .cube LUT, and readable app-scope linked bookmark; source package byte-identical")
        for _ in 0..<500 {
            if ownedApplication?.isTerminated == true { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(ownedApplication?.isTerminated == true, "Restarted owned app did not finish native Quit")

        // 9. Cold LaunchServices open-file launch + multi-package rejection.
        ownedApplication = try await NSWorkspace.shared.open([package], withApplicationAt: appURL, configuration: launch)
        _ = try await wait(phase: "ready")
        var coldPreview: PortableNativeReport?
        for _ in 0..<100 {
            let state = try await command("inspect")
            if portableSameFile(state.previewPath, package.path) { coldPreview = state; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try require(coldPreview?.sceneIDs == merged.sceneIDs && coldPreview?.previewDeliveries == 1
            && coldPreview?.studioWindows == 1 && coldPreview?.outputsIdle == true,
            "Actual cold LaunchServices open-file did not reach one preview in the current workspace without implicit import")
        _ = try await command("cancelPreview")
        let secondPackage = root.appendingPathComponent("Second Owned.streamshow", isDirectory: true)
        try FileManager.default.copyItem(at: package, to: secondPackage)
        _ = try await NSWorkspace.shared.open([package, secondPackage], withApplicationAt: appURL, configuration: launch)
        var rejected = try await command("inspect")
        for _ in 0..<100 {
            if rejected.error == "Open one show package at a time." { break }
            try await Task.sleep(for: .milliseconds(20))
            rejected = try await command("inspect")
        }
        try require(rejected.error == "Open one show package at a time." && rejected.previewPath == nil
            && rejected.sceneIDs == merged.sceneIDs && rejected.studioWindows == 1,
            "Actual multi-package delivery was not bounded/rejected without changing current show")
        _ = try await command("quit")
        for _ in 0..<500 {
            if ownedApplication?.isTerminated == true { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(ownedApplication?.isTerminated == true, "Cold open-file app did not finish native Quit")
        print("PASS: actual NSWorkspace cold open-file launch reaches one preview in the current workspace and one owned Studio window")
        print("PASS: actual new-runtime binding, repeated non-package delivery and multi-package rejection preserve one studio/current show")
        print("Owned app container retained: \(receiptDirectory.path)")
    }
    static func command(_ action: String, path: String? = nil) async throws -> PortableNativeReport {
        let request = PortableNativeCommand(id: UUID(), action: action, path: path)
        if action != "inspect" { print("Stage: native command \(action), \(request.id)") }
        try JSONEncoder().encode(request).write(to: receiptDirectory.appendingPathComponent("command.json"), options: .atomic)
        return try await wait(id: request.id, attempts: ["mediaPortable", "mediaContent"].contains(action) ? 3_500 : 1_200)
    }
    static func wait(id: UUID? = nil, phase: String? = nil, attempts: Int = 1_200) async throws -> PortableNativeReport {
        for _ in 0..<attempts {
            try require(ownedApplication?.isTerminated != true, "Owned app terminated before its native receipt")
            if let data = try? Data(contentsOf: receiptDirectory.appendingPathComponent("report.json")),
               let report = try? JSONDecoder().decode(PortableNativeReport.self, from: data), report.pid == ownedApplication?.processIdentifier {
                try require(report.phase != "failed", report.error ?? "Owned native app failed")
                if (phase == nil || phase == report.phase), (id == nil || report.id == id) { return report }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let latest = (try? Data(contentsOf: receiptDirectory.appendingPathComponent("report.json")))
            .flatMap { try? JSONDecoder().decode(PortableNativeReport.self, from: $0) }
        let mediaStage = (try? Data(contentsOf: receiptDirectory.appendingPathComponent("media-progress.json")))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "none"
        throw NSError(domain: "PortableNativeDriver", code: 4, userInfo: [NSLocalizedDescriptionKey:
            "Owned app receipt exceeded \(attempts / 100)-second bound (latest phase=\(latest?.phase ?? "none"), busy=\(latest?.packageBusy ?? false), error=\(latest?.error ?? "none"), media=\(mediaStage))"])
    }
    static func packageBytes(_ root: URL) throws -> [String: Data] {
        var values: [String: Data] = [:]
        let urls = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])!
        for case let url as URL in urls where (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true {
            values[String(url.path.dropFirst(root.path.count + 1))] = try Data(contentsOf: url)
        }
        return values
    }
}
