// Composed after package_read_harness.swift's exact IO probes and helpers by
// generate_package_read_methods.py --transaction. No StudioRuntime exists.
@main @MainActor struct PackageImportTransactionHarness {
    static func main() async {
        setbuf(stdout, nil)
        defer { PackageReadProbe.releaseAll() }
        do { try await run(); print("PASS: durable single-workspace package import transactions and exact owned rollback") }
        catch { print("FAIL: \(String(describing: error))"); exit(1) }
    }

    static func wait(_ message: String, until predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while !predicate() {
            try require(ContinuousClock.now < deadline, message)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    static func assetEntries(_ directory: URL) -> Set<String> {
        let folder = directory.appendingPathComponent("Assets", isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return [] }
        return Set(items.map(\.lastPathComponent))
    }

    static func preview(_ url: URL, in workspace: StudioWorkspace) async throws {
        workspace.error = nil
        workspace.previewPackage(url)
        try await wait("Actual package preview missing") { workspace.importPreview?.url == url && !workspace.packageBusy }
    }

    static func verifyCatalogReads(_ root: URL, seed: StudioProjectCatalog) throws {
        let manager = FileManager.default
        let folder = root.appendingPathComponent("OwnedCatalogReadCases", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let absent = folder.appendingPathComponent("absent.json")
        try require(StudioCatalogRead.load(at: absent).recoveryFile == nil && !manager.fileExists(atPath: absent.path),
            "Confirmed absent catalog did not retain first-launch behavior")
        let url = folder.appendingPathComponent("catalog.json")
        let bytes = try JSONEncoder().encode(seed)
        try bytes.write(to: url)
        try require(StudioCatalogRead.load(at: url).catalog == seed && StudioCatalogRead.load(at: url).recoveryFile == nil,
            "Valid catalog did not reload exactly")
        try Data("invalid original catalog bytes".utf8).write(to: url)
        try require(StudioCatalogRead.load(at: url).recoveryFile == url &&
            (try Data(contentsOf: url)) == Data("invalid original catalog bytes".utf8),
            "Invalid catalog was replaced or not marked for explicit recovery")
        let backup = folder.appendingPathComponent("History/catalog.json", isDirectory: true)
        try manager.createDirectory(at: backup, withIntermediateDirectories: true)
        try bytes.write(to: backup.appendingPathComponent("owned-valid.json"))
        try bytes.write(to: url)
        do {
            defer { try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
            try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
            try require((try? Data(contentsOf: url)) == nil, "Owned unreadable-file control did not deny read")
            let load = StudioCatalogRead.load(at: url)
            try require(load.recoveryFile == url && load.catalog == seed,
                "Unreadable existing catalog was treated as fresh or lost valid-backup fallback")
        }
        try require(try Data(contentsOf: url) == bytes, "Unreadable original catalog bytes changed")
        let link = folder.appendingPathComponent("dangling-catalog.json")
        try manager.createSymbolicLink(at: link, withDestinationURL: folder.appendingPathComponent("missing-target.json"))
        try require(StudioCatalogRead.load(at: link).recoveryFile == link &&
            (try manager.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType) == .typeSymbolicLink,
            "Dangling existing catalog path was treated as absence")
        print("PASS: actual absent/valid/invalid/unreadable/backed-up/dangling legacy catalog reads preserve original bytes")
    }

    static func run() async throws {
        let manager = FileManager.default
        let root = GuestFixtureStorage.machineDirectory
        let studioDirectory = root.appendingPathComponent("Studio", isDirectory: true)
        let scenesURL = studioDirectory.appendingPathComponent("stream.scenes.v2.json")
        let assetsURL = studioDirectory.appendingPathComponent("stream.assets.v1.json")
        let history = studioDirectory.appendingPathComponent("History/stream.scenes.v2.json", isDirectory: true)
        try manager.createDirectory(at: studioDirectory, withIntermediateDirectories: true)

        try verifyCatalogReads(root, seed: StudioProjectCatalog())

        let initialScene = Scene(id: SceneID(), name: "Existing Studio Scene", layers: [])
        let initialDocument = SceneDocument(sources: [], scenes: [initialScene], selectedID: initialScene.id)
        try JSONEncoder().encode(initialDocument).write(to: scenesURL, options: .atomic)
        let protected = studioDirectory.appendingPathComponent("Assets/existing-sentinel", isDirectory: true)
            .appendingPathComponent("preserve.txt")
        try manager.createDirectory(at: protected.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("preserve existing studio asset".utf8).write(to: protected)

        let lutID = AssetID()
        let cube = Data((["LUT_3D_SIZE 2"] + (0..<8).map { "\($0 % 2) \(($0 / 2) % 2) \($0 / 4)" }).joined(separator: "\n").utf8)
        let cubeSourceURL = root.appendingPathComponent("tx-look.cube")
        try cube.write(to: cubeSourceURL)
        let cubePath = "Assets/\(lutID)/tx-look.cube"
        var layer = LayerNode(name: "Graded layer", payload: .text(TextSourcePayload(text: "TX")), transform: .fullscreen)
        var fx = SourceEffects(); fx.lut.assetID = lutID; layer.effectOverrides = fx
        let txScene = Scene(id: SceneID(), name: "Owned transaction scene", layers: [layer])
        let txDocument = SceneDocument(sources: [], scenes: [txScene], selectedID: txScene.id)
        let txAssets = AssetLibraryDocument(assets: [
            LibraryAsset(id: lutID, name: "TX LUT", kind: .other, storage: .projectCopy,
                         relativePath: cubePath, fileName: "tx-look.cube", lastKnownPath: "")
        ])
        let package = root.appendingPathComponent("Transaction.streamshow", isDirectory: true)
        try ShowPackageIO.export(
            documents: [
                "stream.scenes.v2.json": JSONEncoder().encode(txDocument),
                "stream.assets.v1.json": JSONEncoder().encode(txAssets),
                "desktop.settings.v1.json": Data("{}".utf8)
            ],
            media: [.init(access: ResolvedAssetAccess(url: cubeSourceURL, needsSecurityScope: false), relativePath: cubePath)],
            name: "Owned transaction show", includeMedia: true, to: package
        )

        let workspace = StudioWorkspace()

        // 1. Unresolved scene recovery must refuse before copying any package files.
        try await preview(package, in: workspace)
        let recoveryPreview = workspace.importPreview?.id
        let recoveryBytes = try Data(contentsOf: scenesURL)
        let recoveryAssets = assetEntries(studioDirectory)
        let recoveryReads = PackageReadProbe.count("import", package)
        workspace.sceneRecovery = StudioWorkspace.Backup(url: scenesURL, document: initialDocument)
        await workspace.importPreviewedPackage(mode: .replaceShow)
        try require(workspace.importPreview?.id == recoveryPreview,
            "Unresolved scene recovery dismissed retry preview")
        try require((try Data(contentsOf: scenesURL)) == recoveryBytes && assetEntries(studioDirectory) == recoveryAssets,
            "Recovery refusal mutated durable scenes or copied new assets")
        try require(PackageReadProbe.count("import", package) == recoveryReads && workspace.error != nil,
            "Recovery refusal copied a package or omitted actionable error")
        workspace.sceneRecovery = nil
        print("PASS: unresolved scene recovery refuses before copy and retains preview")

        // 2. A regular file blocks history preparation before atomic scenes write.
        try manager.createDirectory(at: history.deletingLastPathComponent(), withIntermediateDirectories: true)
        if manager.fileExists(atPath: history.path) { try manager.removeItem(at: history) }
        try Data("owned history blocker".utf8).write(to: history)
        do {
            defer { try? manager.removeItem(at: history) }
            let before = try Data(contentsOf: scenesURL)
            let beforeAssets = assetEntries(studioDirectory)
            workspace.error = nil
            await workspace.importPreviewedPackage(mode: .replaceShow)
            try require(workspace.importPreview?.id == recoveryPreview,
                "Failed precommit import dismissed its retry preview")
            try require((try Data(contentsOf: scenesURL)) == before && assetEntries(studioDirectory) == beforeAssets,
                "Verified precommit failure changed scenes or retained newly copied LUT assets")
            try require(!manager.fileExists(atPath: assetsURL.path),
                "Precommit rollback failed to remove newly created stream.assets.v1.json")
            try require((try Data(contentsOf: protected)) == Data("preserve existing studio asset".utf8) && workspace.error != nil,
                "Import rollback touched existing show asset or omitted the write failure")
        }
        await workspace.importPreviewedPackage(mode: .replaceShow)
        try require(workspace.importPreview == nil && workspace.error == nil,
            "Explicit retry after verified precommit rollback did not commit")
        let committedScenes = try JSONDecoder().decode(SceneDocument.self, from: Data(contentsOf: scenesURL))
        let committedAssets = try JSONDecoder().decode(AssetLibraryDocument.self, from: Data(contentsOf: assetsURL))
        let copiedLUT = try committedAssets.assets.first.unwrap("Committed LUT asset missing")
        let copiedLUTPath = try copiedLUT.relativePath.unwrap("Committed LUT relative path missing")
        try require(committedScenes.scenes.map(\.name) == ["Owned transaction scene"]
            && (try Data(contentsOf: studioDirectory.appendingPathComponent(copiedLUTPath))) == cube,
            "Committed show lost remapped scene or copied .cube LUT bytes")
        print("PASS: actual precommit failure rolls back only new assets; explicit retry persists scenes and .cube LUT")

        // 3. Legitimate intervening scene edit finishes while detached copy waits in mergeScenes.
        try await preview(package, in: workspace)
        let entered = PackageReadProbe.count("import", package)
        PackageReadProbe.hold("import", package)
        let merging = Task { await workspace.importPreviewedPackage(mode: .mergeScenes) }
        try await wait("Concurrent-edit package copy did not enter") { PackageReadProbe.count("import", package) == entered + 1 }
        var editedDocument = committedScenes
        editedDocument.scenes.append(Scene(id: SceneID(), name: "Intervening Live Edit", layers: []))
        try require(workspace.saveSceneDocument(editedDocument), "Actual concurrent scene save failed")
        PackageReadProbe.release("import", package)
        await merging.value
        let mergedAfterEdit = try JSONDecoder().decode(SceneDocument.self, from: Data(contentsOf: scenesURL))
        try require(mergedAfterEdit.scenes.map(\.name) == [
            "Owned transaction scene", "Intervening Live Edit", "Owned transaction scene (Imported)"
        ], "mergeScenes overwrote an intervening scene edit or failed to deduplicate conflicting scene name")
        print("PASS: mergeScenes preserves legitimate intervening edit and deduplicates conflicting scene name")

        // 4. Post-commit history pruning failure confirms durable show & retains copied LUT assets.
        try manager.createDirectory(at: history, withIntermediateDirectories: true)
        let immutable = history.appendingPathComponent("0000-owned-pruning.json")
        var ownedHistory: [URL] = []
        do {
            defer {
                try? manager.setAttributes([.immutable: false], ofItemAtPath: immutable.path)
                for url in ownedHistory { try? manager.removeItem(at: url) }
            }
            for index in 0..<21 {
                let url = index == 0 ? immutable : history.appendingPathComponent(String(format: "1000-owned-%02d.json", index))
                try Data("{}".utf8).write(to: url)
                ownedHistory.append(url)
            }
            try manager.setAttributes([.immutable: true], ofItemAtPath: immutable.path)
            try await preview(package, in: workspace)
            await workspace.importPreviewedPackage(mode: .replaceShow)
            let saved = try JSONDecoder().decode(SceneDocument.self, from: Data(contentsOf: scenesURL))
            let savedAssets = try JSONDecoder().decode(AssetLibraryDocument.self, from: Data(contentsOf: assetsURL))
            let savedLUTPath = try (savedAssets.assets.first?.relativePath).unwrap("Postcommit LUT path missing")
            try require(saved.scenes.map(\.name) == ["Owned transaction scene"] && workspace.importPreview == nil,
                "Postcommit pruning error rolled back durable scenes or kept preview open")
            try require(workspace.error?.contains("saved") == true && manager.fileExists(atPath: immutable.path),
                "Actual postcommit history failure was not retained as a saved-show warning")
            try require((try Data(contentsOf: studioDirectory.appendingPathComponent(savedLUTPath))) == cube,
                "Postcommit cleanup deleted referenced .cube LUT bytes")
        }
        print("PASS: actual pruning exception after atomic save confirms durable show and retains copied LUT bytes")

        // 5. Throwing actual package IO respects retired canceled-preview UI authority.
        try await preview(package, in: workspace)
        let manifestURL = package.appendingPathComponent("manifest.json")
        let manifest = try Data(contentsOf: manifestURL)
        try Data("{}".utf8).write(to: manifestURL)
        let priorBytes = try Data(contentsOf: scenesURL)
        let thrownCount = PackageReadProbe.count("import", package)
        PackageReadProbe.hold("import", package)
        let throwing = Task { await workspace.importPreviewedPackage(mode: .replaceShow) }
        try await wait("Actual throwing package IO did not enter hold") { PackageReadProbe.count("import", package) == thrownCount + 1 }
        workspace.importPreview = nil
        workspace.error = "Newer UI intent sentinel"
        try require(workspace.packageBusy, "Canceled throwing IO prematurely released capacity")
        PackageReadProbe.release("import", package)
        await throwing.value
        try manifest.write(to: manifestURL)
        try require(!workspace.packageBusy && workspace.error == "Newer UI intent sentinel",
            "Retired throwing copy replaced current UI error")
        try require((try Data(contentsOf: scenesURL)) == priorBytes, "Canceled throwing copy changed durable scenes")
        print("PASS: late real import error cannot overwrite newer canceled-preview UI authority")

        // 6. Ambiguous readback retains copied assets and blocks stale writes/retries until reload.
        var active = workspace
        for reply in [PackageShowReadProbe.Reply.unavailable, .unexpected] {
            try await preview(package, in: active)
            let importsBefore = PackageReadProbe.count("import", package)
            PackageShowReadProbe.nextReply = reply
            await active.importPreviewedPackage(mode: .mergeScenes)
            try require(active.importPreview != nil && active.error?.contains("could not be confirmed") == true,
                "Ambiguous readback cleared preview or omitted uncertainty error")
            let durableAfterAmbiguous = try Data(contentsOf: scenesURL)
            let durableDoc = try JSONDecoder().decode(SceneDocument.self, from: durableAfterAmbiguous)
            let durableAssets = try JSONDecoder().decode(AssetLibraryDocument.self, from: Data(contentsOf: assetsURL))
            try require(durableDoc.scenes.count >= 2 && durableAssets.assets.allSatisfy { asset in
                guard let rel = asset.relativePath else { return true }
                return manager.fileExists(atPath: studioDirectory.appendingPathComponent(rel).path)
            }, "Ambiguous commit deleted potentially referenced LUT files")
            var staleEdit = durableDoc
            staleEdit.scenes.append(Scene(id: SceneID(), name: "Blocked Stale Edit", layers: []))
            try require(!active.saveSceneDocument(staleEdit), "Uncertain write allowed stale scene save")
            await active.importPreviewedPackage(mode: .mergeScenes)
            try require((try Data(contentsOf: scenesURL)) == durableAfterAmbiguous,
                "Uncertain write mutated durable scenes")
            try require(PackageReadProbe.count("import", package) == importsBefore + 1,
                "Uncertain write admitted a duplicate import retry")
            active = StudioWorkspace()
            let reopened = try JSONDecoder().decode(SceneDocument.self, from: Data(contentsOf: scenesURL))
            try require(reopened == durableDoc && active.sceneRecovery == nil,
                "Explicit reopen did not recover durable single-workspace state")
        }
        print("PASS: unreadable/unexpected readback retains LUT assets and blocks stale saves/imports until reload")
        try require((try Data(contentsOf: protected)) == Data("preserve existing studio asset".utf8),
            "Existing protected asset changed")
        try require(!workspace.runtime.controller.outputSessionActive && !workspace.runtime.recorder.state.isActive,
            "Package fixture allocated an output")
    }
}

private extension Optional {
    func unwrap(_ message: String) throws -> Wrapped {
        guard let value = self else { throw NSError(domain: "PackageImportTransactionHarness", code: 2, userInfo: [NSLocalizedDescriptionKey: message]) }
        return value
    }
}
