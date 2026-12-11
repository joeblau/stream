import AppKit
import CryptoKit
import Foundation
import StreamCore
import UniformTypeIdentifiers

extension UTType {
    static let streamShow = UTType(exportedAs: "com.joeblau.stream.show", conformingTo: .package)
}

enum ShowImportConflictMode: String, CaseIterable, Identifiable, Sendable {
    case mergeScenes
    case replaceShow

    var id: String { rawValue }

    var title: String {
        switch self {
        case .mergeScenes: "Merge into Current Show"
        case .replaceShow: "Replace Current Show (keeps backup)"
        }
    }

    var summary: String {
        switch self {
        case .mergeScenes:
            "Appends imported scenes, sources, assets, LUTs, styles, and macros without overwriting existing scenes."
        case .replaceShow:
            "Backs up the current show first, replaces the workspace with the imported show, and reloads Studio."
        }
    }
}

struct ShowImportRepairSummary: Equatable, Identifiable, Sendable {
    var id = UUID()
    let packageName: String
    let mode: ShowImportConflictMode
    let importedSceneCount: Int
    let missingAssetNames: [String]
    let missingLUTNames: [String]
    let unavailableSourceNames: [String]

    var needsAssetRepair: Bool { !missingAssetNames.isEmpty || !missingLUTNames.isEmpty }
    var needsSourceRepair: Bool { !unavailableSourceNames.isEmpty }
    var hasRepairItems: Bool { needsAssetRepair || needsSourceRepair }
}

struct ShowPackagePreview: Identifiable, Sendable {
    var id = UUID()
    let url: URL
    let name: String
    let sceneNames: [String]
    let includedMedia: Bool
    let fileCount: Int
    let manifest: PortableShowManifest

    private static let fullShowDocuments: Set<String> = [
        "desktop.settings.v1.json", "destinations.json", "stream.soundboard.v1.json",
        "stream.shortcuts.v1.json", "stream.macros.v1.json", "studio-rundown.json",
        "recording-preferences.json", "secondary-recording-preferences.json", "resilience.json"
    ]

    var isScenePackage: Bool {
        !manifest.files.contains(where: { Self.fullShowDocuments.contains($0.path) })
    }

    var defaultImportMode: ShowImportConflictMode {
        isScenePackage ? .mergeScenes : .replaceShow
    }
}

enum ShowPackageIO {
    struct Media: Sendable {
        let access: ResolvedAssetAccess
        let relativePath: String
    }

    static func export(documents: [String: Data], media: [Media], name: String,
                       includeMedia: Bool, to destination: URL) throws {
        let grant = destination.startAccessingSecurityScopedResource()
        defer { if grant { destination.stopAccessingSecurityScopedResource() } }
        let manager = FileManager.default
        guard !manager.fileExists(atPath: destination.path) else { throw PortableShow.Failure.invalid("Choose a new package name; an existing package is preserved.") }
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".stream-export-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: staging) }
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        var paths: [String] = []
        for (name, data) in documents {
            guard PortableShow.documentNames.contains(name) else { continue }
            var map: [String: String] = [:]
            let cleaned = try PortableShow.redact(data, idMap: &map)
            try cleaned.write(to: PortableShow.safeURL(name, under: staging), options: .atomic)
            paths.append(name)
        }
        if includeMedia {
            func copyMedia(_ source: URL, path: String) throws {
                let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
                guard values.isSymbolicLink != true else {
                    throw PortableShow.Failure.invalid("Media contains a symbolic link. Replace it with a file copy before exporting.")
                }
                let target = try PortableShow.safeURL(path, under: staging)
                if values.isDirectory == true {
                    let children = try manager.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
                    guard !children.isEmpty else {
                        throw PortableShow.Failure.invalid("Empty asset folders cannot be transferred. Use the relink-media policy instead.")
                    }
                    for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                        try copyMedia(child, path: path + "/" + child.lastPathComponent)
                    }
                } else {
                    guard values.isRegularFile == true else { throw PortableShow.Failure.invalid("Media must contain regular files only.") }
                    guard paths.count < 2000 else { throw PortableShow.Failure.invalid("A show package can contain at most 2,000 files.") }
                    try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try manager.copyItem(at: source, to: target)
                    paths.append(path)
                }
            }
            for item in media {
                guard item.access.isAccessible else { throw PortableShow.Failure.invalid("An included asset is no longer accessible. Relink it and export again.") }
                try copyMedia(item.access.url, path: item.relativePath)
                withExtendedLifetime(item.access) {}
            }
        }
        let files = try paths.sorted().map { try PortableShow.fileDescription(path: $0, root: staging) }
        let manifest = PortableShowManifest(name: name, includesMedia: includeMedia, files: files)
        try JSONEncoder().encode(manifest).write(to: staging.appendingPathComponent("manifest.json"), options: .atomic)
        _ = try PortableShow.validate(at: staging)
        try manager.moveItem(at: staging, to: destination)
    }

    static func preview(_ url: URL) throws -> ShowPackagePreview {
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        let manifest = try PortableShow.validate(at: url)
        guard let sceneFile = manifest.files.first(where: { $0.path == "stream.scenes.v2.json" }) else {
            throw PortableShow.Failure.invalid("The package has no scene document.")
        }
        let sceneData = try readVerifiedDocument(sceneFile, root: url)
        guard case .success(let migrated) = SceneDocumentMigration.migrateToCurrent(sceneData) else {
            throw PortableShow.Failure.invalid("The package scene version is not supported.")
        }
        let document = try JSONDecoder().decode(SceneDocument.self, from: migrated)
        guard !document.scenes.isEmpty, document.scenes.count <= 1000,
              Set(document.scenes.map(\.id)).count == document.scenes.count,
              document.sources.count <= 2000, Set(document.sources.map(\.id)).count == document.sources.count else {
            throw PortableShow.Failure.invalid("The package contains invalid or duplicate scene/source IDs.")
        }
        if let assets = manifest.files.first(where: { $0.path == "stream.assets.v1.json" }) {
            try validateAssetReferences(readVerifiedDocument(assets, root: url), manifest: manifest, root: url)
        }
        return ShowPackagePreview(url: url, name: manifest.name, sceneNames: document.scenes.map(\.name),
            includedMedia: manifest.includesMedia, fileCount: manifest.files.count, manifest: manifest)
    }

    static func importFiles(from source: URL, to destination: URL, previewedManifest: PortableShowManifest? = nil) throws {
        let grant = source.startAccessingSecurityScopedResource()
        defer { if grant { source.stopAccessingSecurityScopedResource() } }
        let manifest = try PortableShow.validate(at: source)
        guard previewedManifest == nil || manifest == previewedManifest else {
            throw PortableShow.Failure.invalid("The package changed after its preview. Open it again before importing.")
        }
        let manager = FileManager.default
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".stream-import-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: staging) }
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        var mapping: [String: String] = [:]
        for file in manifest.files.sorted(by: { $0.path < $1.path }) {
            let from = try PortableShow.safeURL(file.path, under: source)
            let importedPath = PortableShow.remapIDReferences(file.path, idMap: &mapping)
            let to = try PortableShow.safeURL(importedPath, under: staging)
            try manager.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            if PortableShow.documentNames.contains(file.path) {
                let raw = try readVerifiedDocument(file, root: source)
                if file.path == "stream.assets.v1.json" { try validateAssetReferences(raw, manifest: manifest, root: source) }
                let data = try PortableShow.redact(raw, remappingIDs: true, idMap: &mapping)
                try data.write(to: to, options: .atomic)
            } else {
                try manager.copyItem(at: from, to: to)
                let copied = try PortableShow.fileDescription(path: importedPath, root: staging)
                guard copied.bytes == file.bytes, copied.sha256 == file.sha256 else {
                    throw PortableShow.Failure.invalid("The package changed while importing. Open it again before importing.")
                }
            }
        }
        // Every imported destination needs an explicit credentials/enable step.
        let destinations = staging.appendingPathComponent("destinations.json")
        if let data = try? Data(contentsOf: destinations), var entries = try? JSONDecoder().decode([StreamDestination].self, from: data) {
            for i in entries.indices { entries[i].isEnabled = false }
            try JSONEncoder().encode(entries).write(to: destinations, options: .atomic)
        }
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.moveItem(at: staging, to: destination)
    }

    private static func readVerifiedDocument(_ file: PortableShowManifest.File, root: URL) throws -> Data {
        let raw = try PortableShow.readDocument(at: PortableShow.safeURL(file.path, under: root))
        let checksum = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        guard Int64(raw.count) == file.bytes, checksum == file.sha256 else {
            throw PortableShow.Failure.invalid("The package changed while reading. Open it again before importing.")
        }
        return raw
    }

    private static func validateAssetReferences(_ data: Data, manifest: PortableShowManifest, root: URL) throws {
        let library = try JSONDecoder().decode(AssetLibraryDocument.self, from: data)
        guard library.version == AssetLibraryDocument.currentVersion, library.assets.count <= 2000,
              Set(library.assets.map(\.id)).count == library.assets.count else {
            throw PortableShow.Failure.invalid("The package contains an unsupported asset library or duplicate asset IDs.")
        }
        for asset in library.assets where asset.storage == .projectCopy {
            guard manifest.includesMedia, let path = asset.relativePath, path.hasPrefix("Assets/") else {
                throw PortableShow.Failure.invalid("A copied asset must reference included package media.")
            }
            _ = try PortableShow.safeURL(path, under: root)
            guard manifest.files.contains(where: { $0.path == path || (asset.kind == .folder && $0.path.hasPrefix(path + "/")) }) else {
                throw PortableShow.Failure.invalid("A copied asset is missing from the package manifest: \(asset.fileName)")
            }
        }
    }
}

/// Pure single-workspace portable show merge, filtering, and repair helpers.
enum ShowPackageMerger {
    static func filterSelectedScene(from document: SceneDocument) -> SceneDocument {
        var filtered = document
        var required: Set<SceneID> = [document.selectedID]
        var changed = true
        while changed {
            let previous = required
            for scene in document.scenes where required.contains(scene.id) {
                for layer in scene.layers {
                    if case .scene(let reference) = layer.payload {
                        required.insert(reference.sceneID)
                    }
                }
            }
            changed = previous != required
        }
        filtered.scenes.removeAll { !required.contains($0.id) }
        filtered.overlays = []
        filtered.effectPresets = []
        filtered.stylePresets = []
        filtered.textStylePresets = []
        filtered.guestSlots = document.guestSlots.filter { slot in
            filtered.scenes.contains { slot.isReferenced(by: $0) }
        }
        var sourceIDs = Set(filtered.scenes.flatMap(\.layers).compactMap(\.sourceID))
        for slot in filtered.guestSlots {
            sourceIDs.insert(slot.cameraSourceID)
            sourceIDs.insert(slot.screenSourceID)
        }
        filtered.sources.removeAll { !sourceIDs.contains($0.id) }
        return filtered
    }

    static func referencedAssetIDs(in documents: [String: Data], among assets: [LibraryAsset]) -> Set<AssetID> {
        guard !assets.isEmpty else { return [] }
        let byUUID = Dictionary(uniqueKeysWithValues: assets.map { ($0.id.rawValue.uuidString.uppercased(), $0.id) })
        let pattern = "(?i)[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
        let regex = try! NSRegularExpression(pattern: pattern)
        var referenced: Set<AssetID> = []
        for (name, data) in documents where name != "stream.assets.v1.json" {
            guard let text = String(data: data, encoding: .utf8) else { continue }
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range, in: text) else { continue }
                let token = String(text[range]).uppercased()
                if let assetID = byUUID[token] { referenced.insert(assetID) }
            }
        }
        return referenced
    }

    static func deduplicatedName(_ base: String, existing: inout Set<String>) -> String {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidateBase = trimmed.isEmpty ? "Scene" : trimmed
        if existing.insert(candidateBase.lowercased()).inserted {
            return candidateBase
        }
        var suffix = 1
        while true {
            let candidate = suffix == 1 ? "\(candidateBase) (Imported)" : "\(candidateBase) (Imported \(suffix))"
            if existing.insert(candidate.lowercased()).inserted {
                return candidate
            }
            suffix += 1
        }
    }

    static func mergeScenes(current: SceneDocument, imported: SceneDocument) throws -> SceneDocument {
        var merged = current
        var existingSceneIDs = Set(merged.scenes.map(\.id))
        var existingNames = Set(merged.scenes.map { $0.name.lowercased() })
        for var scene in imported.scenes {
            guard existingSceneIDs.insert(scene.id).inserted else { continue }
            guard merged.scenes.count < 1000 else {
                throw PortableShow.Failure.invalid("Merging exceeds the 1,000-scene studio limit.")
            }
            scene.name = deduplicatedName(scene.name, existing: &existingNames)
            merged.scenes.append(scene)
        }
        var existingSourceIDs = Set(merged.sources.map(\.id))
        for source in imported.sources {
            guard existingSourceIDs.insert(source.id).inserted else { continue }
            guard merged.sources.count < 2000 else {
                throw PortableShow.Failure.invalid("Merging exceeds the 2,000-source studio limit.")
            }
            merged.sources.append(source)
        }
        var existingEffectPresetIDs = Set(merged.effectPresets.map(\.id))
        for preset in imported.effectPresets where existingEffectPresetIDs.insert(preset.id).inserted {
            merged.effectPresets.append(preset)
        }
        var existingStylePresetIDs = Set(merged.stylePresets.map(\.id))
        for preset in imported.stylePresets where existingStylePresetIDs.insert(preset.id).inserted {
            merged.stylePresets.append(preset)
        }
        var existingTextPresetIDs = Set(merged.textStylePresets.map(\.id))
        for preset in imported.textStylePresets where existingTextPresetIDs.insert(preset.id).inserted {
            merged.textStylePresets.append(preset)
        }
        var existingGuestIDs = Set(merged.guestSlots.map(\.id))
        let mergedSourceIDs = Set(merged.sources.map(\.id))
        for slot in imported.guestSlots where merged.guestSlots.count < 16 {
            guard existingGuestIDs.insert(slot.id).inserted,
                  mergedSourceIDs.contains(slot.cameraSourceID),
                  mergedSourceIDs.contains(slot.screenSourceID) else { continue }
            merged.guestSlots.append(slot)
        }
        if !merged.scenes.contains(where: { $0.id == merged.selectedID }), let first = merged.scenes.first {
            merged.selectedID = first.id
        }
        return merged
    }

    static func mergeAssets(current: AssetLibraryDocument, imported: AssetLibraryDocument) throws -> AssetLibraryDocument {
        var merged = current
        var existingIDs = Set(merged.assets.map(\.id))
        for asset in imported.assets {
            guard existingIDs.insert(asset.id).inserted else { continue }
            guard merged.assets.count < 2000 else {
                throw PortableShow.Failure.invalid("Merging exceeds the 2,000-asset library limit.")
            }
            merged.assets.append(asset)
        }
        for (site, ids) in imported.usage {
            for id in ids { merged.recordUsage(site: site, assetID: id) }
        }
        merged.pruneUsage()
        return merged
    }

    static func mergeAuxiliaryDocuments(from staged: URL, into directory: URL) {
        mergeArrayDocument(fileName: "stream.macros.v1.json", arrayKey: "macros", limit: 100, from: staged, into: directory)
        mergeArrayDocument(fileName: "chat-presets.json", arrayKey: "presets", limit: 32, from: staged, into: directory)
        mergeSoundboardDocument(from: staged, into: directory)
        mergeDictionaryDocument(fileName: "audience-styles.json", mapKey: "styles", from: staged, into: directory)
        mergeDictionaryDocument(fileName: "stream.presentations.v1.json", mapKey: "decks", from: staged, into: directory)
    }

    private static func mergeArrayDocument(fileName: String, arrayKey: String, limit: Int, from staged: URL, into directory: URL) {
        let importedURL = staged.appendingPathComponent(fileName)
        guard let importedData = try? PortableShow.readDocument(at: importedURL),
              let importedObj = try? JSONSerialization.jsonObject(with: importedData) as? [String: Any],
              (importedObj["version"] as? Int) == 1,
              let importedItems = importedObj[arrayKey] as? [[String: Any]], !importedItems.isEmpty else { return }
        let targetURL = directory.appendingPathComponent(fileName)
        var baseObj: [String: Any]
        if let existingData = try? PortableShow.readDocument(at: targetURL),
           let existingObj = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any],
           (existingObj["version"] as? Int) == 1 {
            baseObj = existingObj
        } else {
            baseObj = ["version": 1, arrayKey: []]
        }
        var items = (baseObj[arrayKey] as? [[String: Any]]) ?? []
        var existingIDs = Set(items.compactMap { ($0["id"] as? String)?.uppercased() })
        var existingNames = Set(items.compactMap { ($0["name"] as? String)?.lowercased() })
        for var item in importedItems where items.count < limit {
            if let id = (item["id"] as? String)?.uppercased(), !existingIDs.insert(id).inserted { continue }
            if let name = item["name"] as? String {
                item["name"] = deduplicatedName(name, existing: &existingNames)
            }
            items.append(item)
        }
        baseObj[arrayKey] = items
        if let encoded = try? JSONSerialization.data(withJSONObject: baseObj, options: [.sortedKeys]) {
            try? ProjectDocumentHistory.write(encoded, to: targetURL)
        }
    }

    private static func mergeSoundboardDocument(from staged: URL, into directory: URL) {
        let importedURL = staged.appendingPathComponent("stream.soundboard.v1.json")
        guard let importedData = try? PortableShow.readDocument(at: importedURL),
              let importedObj = try? JSONSerialization.jsonObject(with: importedData) as? [String: Any],
              (importedObj["version"] as? Int) == 1 else { return }
        let importedPads = (importedObj["pads"] as? [[String: Any]]) ?? []
        let importedPlaylists = (importedObj["playlists"] as? [[String: Any]]) ?? []
        guard !importedPads.isEmpty || !importedPlaylists.isEmpty else { return }
        let targetURL = directory.appendingPathComponent("stream.soundboard.v1.json")
        var baseObj: [String: Any]
        if let existingData = try? PortableShow.readDocument(at: targetURL),
           let existingObj = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any],
           (existingObj["version"] as? Int) == 1 {
            baseObj = existingObj
        } else {
            baseObj = ["version": 1, "pads": [], "playlists": []]
        }
        for key in ["pads", "playlists"] {
            var current = (baseObj[key] as? [[String: Any]]) ?? []
            var existingIDs = Set(current.compactMap { ($0["id"] as? String)?.uppercased() })
            for item in (importedObj[key] as? [[String: Any]]) ?? [] {
                if let id = (item["id"] as? String)?.uppercased(), !existingIDs.insert(id).inserted { continue }
                current.append(item)
            }
            baseObj[key] = current
        }
        if let encoded = try? JSONSerialization.data(withJSONObject: baseObj, options: [.sortedKeys]) {
            try? ProjectDocumentHistory.write(encoded, to: targetURL)
        }
    }

    private static func mergeDictionaryDocument(fileName: String, mapKey: String, from staged: URL, into directory: URL) {
        let importedURL = staged.appendingPathComponent(fileName)
        guard let importedData = try? PortableShow.readDocument(at: importedURL),
              let importedObj = try? JSONSerialization.jsonObject(with: importedData) as? [String: Any],
              (importedObj["version"] as? Int) == 1,
              let importedMap = importedObj[mapKey] as? [String: Any], !importedMap.isEmpty else { return }
        let targetURL = directory.appendingPathComponent(fileName)
        var baseObj: [String: Any]
        if let existingData = try? PortableShow.readDocument(at: targetURL),
           let existingObj = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any],
           (existingObj["version"] as? Int) == 1 {
            baseObj = existingObj
        } else {
            baseObj = ["version": 1, mapKey: [:]]
        }
        var currentMap = (baseObj[mapKey] as? [String: Any]) ?? [:]
        for (key, value) in importedMap where currentMap[key] == nil {
            currentMap[key] = value
        }
        baseObj[mapKey] = currentMap
        if let encoded = try? JSONSerialization.data(withJSONObject: baseObj, options: [.sortedKeys]) {
            try? ProjectDocumentHistory.write(encoded, to: targetURL)
        }
    }

    static func repairSummary(packageName: String,
                              mode: ShowImportConflictMode,
                              importedScenes: SceneDocument,
                              importedAssets: AssetLibraryDocument,
                              isAssetAccessible: (LibraryAsset) -> Bool,
                              hasAsset: (AssetID) -> Bool,
                              connectedCameraIDs: Set<String>?,
                              connectedDisplayIDs: Set<CGDirectDisplayID>?) -> ShowImportRepairSummary {
        let effects = importedScenes.sources.compactMap(\.effectDefaults)
            + importedScenes.effectPresets.map(\.effects)
            + (importedScenes.scenes.flatMap(\.layers) + importedScenes.overlays).compactMap(\.effectOverrides)
        let referencedLUTIDs = Set(effects.compactMap { $0.lut.assetID })

        var missingAssets: [String] = []
        var missingLUTs: [String] = []
        var seenAssets = Set<String>()
        var seenLUTs = Set<String>()
        for asset in importedAssets.assets {
            guard !isAssetAccessible(asset) else { continue }
            let label = asset.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? asset.fileName : asset.name
            if referencedLUTIDs.contains(asset.id) || asset.fileName.lowercased().hasSuffix(".cube") {
                if seenLUTs.insert(label).inserted { missingLUTs.append(label) }
            } else {
                if seenAssets.insert(label).inserted { missingAssets.append(label) }
            }
        }
        for lutID in referencedLUTIDs.sorted(by: { $0.description < $1.description }) {
            if !importedAssets.assets.contains(where: { $0.id == lutID }) && !hasAsset(lutID) {
                let label = "LUT (\(lutID.rawValue.uuidString.prefix(8)))"
                if seenLUTs.insert(label).inserted { missingLUTs.append(label) }
            }
        }

        var unavailableSources: [String] = []
        var seenSources = Set<String>()
        func noteSource(_ name: String) {
            let label = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Source" : name
            if seenSources.insert(label).inserted { unavailableSources.append(label) }
        }
        func checkPayload(_ payload: LayerPayload, name: String) {
            switch payload {
            case .camera(let camera):
                if let deviceID = camera.deviceID {
                    if let connected = connectedCameraIDs, !connected.contains(deviceID) { noteSource(name) }
                } else {
                    noteSource(name)
                }
            case .screen(let screen):
                if let targetID = screen.targetIdentifier {
                    if screen.target == .display, let connected = connectedDisplayIDs,
                       let displayID = UInt32(targetID), !connected.contains(displayID) {
                        noteSource(name)
                    }
                } else {
                    noteSource(name)
                }
            case .appAudio(let audio):
                if audio.mode == .application && audio.bundleID == nil { noteSource(name) }
            case .web(let web):
                if web.url == nil && web.configuration.urlString == nil && web.configuration.localHTMLAssetIdentifier == nil {
                    noteSource(name)
                }
            default:
                break
            }
        }
        for source in importedScenes.sources {
            checkPayload(source.payload, name: source.name)
        }
        for layer in importedScenes.scenes.flatMap(\.layers) where layer.sourceID == nil {
            checkPayload(layer.payload, name: layer.name)
        }

        return ShowImportRepairSummary(
            packageName: packageName,
            mode: mode,
            importedSceneCount: importedScenes.scenes.count,
            missingAssetNames: missingAssets,
            missingLUTNames: missingLUTs,
            unavailableSourceNames: unavailableSources
        )
    }
}
