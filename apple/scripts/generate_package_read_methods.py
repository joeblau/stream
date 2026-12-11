"""Copy shipping package transactions into an inert, package-only test shell.

Every copied slice and generated file is hashed before compilation. This is not
a StudioRuntime substitute: runtime/output behavior is explicitly untested.
"""
import argparse
import hashlib
import json
from pathlib import Path

APPLE = Path(__file__).resolve().parents[1]


def sha(text):
    return hashlib.sha256(text.encode()).hexdigest()


def generate(folder, transaction=False):
    folder.mkdir(parents=True, exist_ok=True)
    records = []

    def slice_file(name, start, end=None):
        source = (APPLE / name).read_text()
        if source.count(start) != 1 or (end and source.count(end) != 1):
            raise ValueError(f"Source boundary changed: {name}: {start}")
        first = source.index(start)
        last = source.index(end, first) if end else len(source)
        value = source[first:last]
        records.append(dict(source=name, firstLine=source[:first].count("\n") + 1,
                            start=start, end=end, sha256=sha(value)))
        return value

    ws = "StreamMac/StudioWorkspace.swift"
    properties = []
    for line in ["    @Published var error: String?\n",
                 "    @Published private(set) var isSwitching = false\n",
                 "    @Published var sceneRecovery: Backup?\n"]:
        source = (APPLE / ws).read_text()
        if source.count(line) != 1:
            raise ValueError("Workspace property changed: " + line)
        records.append(dict(source=ws, start=line.rstrip(), end="single line", sha256=sha(line)))
        properties.append(line)
    properties.append(slice_file(ws, "    @Published var importPreview:",
                                  "    @Published var showRecordingLibrary"))
    fields = slice_file(ws, "    let directory: URL", "    var canSwitch: Bool")
    backup_type = slice_file(ws, "    struct Backup: Identifiable {", "    var sceneBackups: [Backup]")
    methods = []
    for start, end in [
        ("    private func allowShowWrite()", "    func restore(_ backup:"),
        ("    func previewPackage(_ url:", "    func chooseExportDestination("),
        ("    private func beginPackageWrite()", "    // MARK: - Runtime lifecycle hooks for package commit"),
    ]:
        methods.append(slice_file(ws, start, end))
    preview = "let result = await Task.detached { Result { try ShowPackageIO.preview(url) } }.value"
    bound = "ShowPackageIO.importFiles(from: preview.url, to: destination, previewedManifest: preview.manifest)"
    body = "".join(methods)
    if body.count(preview) != 1 or body.count(bound) != 1:
        raise ValueError("Actual manifest-bound IO boundary changed")
    body = body.replace(preview, "let result = await Task.detached { await PackageReadProbe.preview(url) }.value")
    body = body.replace(bound, "await " + bound.replace("ShowPackageIO", "PackageReadProbe"))
    readback = "let readback = try? Data(contentsOf: scenesURL)"
    if body.count(readback) != 1:
        raise ValueError("Actual show readback boundary changed")
    body = body.replace(readback, "let readback = try? PackageShowReadProbe.readback(scenesURL)")
    task = "        Task { [weak self] in\n"
    if body.count(task) != 1:
        raise ValueError("Preview completion boundary changed")
    body = body.replace(task, task + "            defer { PackageReadProbe.previewReturned(url) }\n")
    export = slice_file(ws, "    func chooseExportDestination(selectedSceneOnly:", "        let panel = NSSavePanel()")
    export += '        _ = operation\n        preconditionFailure("Package-only fixture reached native export panel boundary")\n    }\n'
    export += slice_file(ws, "    func exportPackage(includeMedia: Bool, selectedSceneOnly: Bool)", "    func exportPackage(name:")
    inert_hooks = """
    var canSwitch: Bool { !isSwitching }

    // Fixture-only single-workspace directory initialization. No StudioRuntime exists here.
    init() {
        directory = GuestFixtureStorage.machineDirectory.appendingPathComponent("Studio", isDirectory: true)
        projectID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
        profileID = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        sceneRecovery = Self.recoveryCandidate(in: directory)
    }

    private func flushForPackageCommit() {}

    private func reloadRuntimeAfterPackageImport(packageName: String,
                                                 mode: ShowImportConflictMode,
                                                 importedScenes: SceneDocument,
                                                 importedAssets: AssetLibraryDocument) async {
        sceneRecovery = nil
        let summary = ShowPackageMerger.repairSummary(
            packageName: packageName,
            mode: mode,
            importedScenes: importedScenes,
            importedAssets: importedAssets,
            isAssetAccessible: { asset in
                guard asset.storage == .projectCopy, let rel = asset.relativePath else { return false }
                return FileManager.default.fileExists(atPath: directory.appendingPathComponent(rel).path)
            },
            hasAsset: { id in importedAssets.assets.contains(where: { $0.id == id }) },
            connectedCameraIDs: nil,
            connectedDisplayIDs: nil
        )
        importRepairSummary = summary.hasRepairItems ? summary : nil
    }
"""
    workspace = (
        "import AppKit\nimport Combine\nimport Foundation\nimport StreamCore\nimport UniformTypeIdentifiers\n\n"
        "@MainActor final class StudioWorkspace: ObservableObject {\n"
        + "".join(properties) + fields + backup_type + inert_hooks + body + export + "}\n"
    )
    dependencies = "import Foundation\nimport Security\nimport StreamCore\n\n"
    dependencies += slice_file("StreamMac/StudioCatalogRead.swift", "import Foundation")
    dependencies += slice_file("StreamMac/AssetLibraryStore.swift", "final class ResolvedAssetAccess:")
    dependencies += slice_file("StreamMac/StudioControlPairingStore.swift", "@MainActor protocol StudioControlCredentials", "@MainActor private struct StudioControlKeychainCredentials")
    dependencies += slice_file("StreamMac/TransitionController.swift", "enum SceneTransitionStyle:", "// MARK: - Take → program-engine hand-off")
    dependencies += slice_file("StreamMac/WebOverlayIntegration.swift", "extension LayerPayload {", "private final class BrowserWidgetIdentity:")
    dependencies += slice_file("StreamMac/MediaSourcePlayback.swift", "enum MediaSourceFactory {", "/// Serializes only sample delivery.")
    dependencies += """
enum GuestFixtureStorage {
    static var machineDirectory: URL {
        precondition(CommandLine.arguments.count == 2, "Owned fixture directory required")
        return URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    }
}
"""
    harness = (APPLE / "scripts/package_read_harness.swift").read_text()
    if transaction:
        harness = harness[:harness.index("@main @MainActor struct PackageReadHarness {")] + (APPLE / "scripts/package_import_transaction_harness.swift").read_text()
    guard = '''        try require(!workspace.runtime.controller.outputSessionActive && !workspace.runtime.recorder.state.isActive,
            "Package fixture allocated an output")'''
    if harness.count(guard) != 1:
        raise ValueError("Full-graph output guard changed")
    harness = harness.replace(guard, '        print("SCOPE: StudioRuntime/controller/recorder not constructed; their behavior not tested")')
    generated = {"WorkspacePackageMethods.swift": workspace,
                 "PackageDependencies.swift": dependencies,
                 "PackageReadHarness.swift": harness}
    for name, source in generated.items():
        (folder / name).write_text(source)
    receipt = dict(scope="Package IO and copied single-workspace StudioWorkspace transactions only; no StudioRuntime/controller/recorder, UI, permissions, devices, preferences or network",
                   slices=records, generated={name: sha(value) for name, value in generated.items()},
                   harnessOmission="Only final full-runtime output predicate; original normal harness retains it",
                   ioProbes="Actual IO, required previewedManifest forwarded unchanged; bounded async completion holds")
    (folder / "generation.json").write_text(json.dumps(receipt, indent=2) + "\n")
    return receipt


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    parser.add_argument("--transaction", action="store_true", help="Execute durable import transaction cases with the same exact method extraction")
    args = parser.parse_args()
    print(json.dumps(generate(args.folder, transaction=args.transaction), indent=2))
