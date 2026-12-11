import AppKit
import SwiftUI
import StreamCore
import UniformTypeIdentifiers

/// P03 (issue #80): the Assets settings group — the inventory of every
/// user-picked file and folder the project references. Each file is a row
/// with its kind, name, storage mode, metadata (size/duration/dimensions),
/// usage count and availability; its actions (reveal, rename, relink a moved
/// file, replace the content under the same identity, remove) sit in the
/// row's action menu and in its context menu.
///
/// Missing assets never fail silently and never block anything: a moved
/// file, a revoked grant, or a disconnected external disk shows as a warning
/// on that row with a "Relink…" repair beside it — the rest of the library
/// (and the program output) is unaffected.
///
/// `StreamMacApp` injects the dispatcher's shared asset library. Registry
/// operations bypass scene undo and Preview/Program staging; runtime asset
/// resolution uses the same store.
struct AssetLibraryPanelView: View {
    @EnvironmentObject private var store: AssetLibraryStore

    @State private var importMode: AssetImportMode?
    @State private var folderImportPresented = false
    @State private var relinkTarget: LibraryAsset?
    @State private var replaceTarget: LibraryAsset?
    @State private var renameTarget: LibraryAsset?
    @State private var removalTarget: LibraryAsset?
    @State private var draftName = ""

    var body: some View {
        SettingsForm {
            SettingsPaneHeader(.assets)
            librarySection
            addSection
            if !store.assets.isEmpty {
                availabilitySection
            }
        }
        // File imports (copy or link — the row that opened the picker).
        .fileImporter(isPresented: fileImportPresented,
                      allowedContentTypes: [.item],
                      allowsMultipleSelection: true) { result in
            guard let mode = importMode, case .success(let urls) = result else { return }
            Task { await store.importFiles(at: urls, mode: mode) }
            importMode = nil
        }
        // Folder picks are always linked references (a folder copy would
        // snapshot a directory tree the user clearly manages elsewhere).
        .fileImporter(isPresented: $folderImportPresented,
                      allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result else { return }
            Task { await store.importFile(at: url, mode: .link) }
        }
        .fileImporter(isPresented: relinkPresented,
                      allowedContentTypes: relinkTarget.pickTypes) { result in
            guard let relinkTarget, case .success(let url) = result else { return }
            Task { await store.relink(relinkTarget.id, to: url) }
            self.relinkTarget = nil
        }
        .fileImporter(isPresented: replacePresented,
                      allowedContentTypes: replaceTarget.pickTypes) { result in
            guard let replaceTarget, case .success(let url) = result else { return }
            Task { await store.replace(replaceTarget.id, with: url) }
            self.replaceTarget = nil
        }
        .alert(renameTitle, isPresented: renamePresented) {
            TextField("Name", text: $draftName)
            Button("Rename") {
                if let renameTarget {
                    store.rename(renameTarget.id, to: draftName)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert(removalTitle, isPresented: removalPresented) {
            Button("Remove", role: .destructive) {
                if let removalTarget {
                    store.remove(removalTarget.id)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let removalTarget {
                Text(removalMessage(for: removalTarget))
            }
        }
    }

    // MARK: - Library

    private var librarySection: some View {
        let missing = store.missingAssets.count
        return SettingsSection("Library", footer: libraryFooter) {
            if missing > 0 {
                SettingsNotice(missing == 1
                               ? "1 file can't be found. Relink it below to repair it."
                               : "\(missing) files can't be found. Relink each one below to repair it.")
            }
            if store.assets.isEmpty {
                SettingsEmptyRow("No files yet.")
            }
            ForEach(store.assets) { asset in
                AssetRowView(asset: asset,
                             availability: store.availability(of: asset.id),
                             usageSites: store.usageSites(of: asset.id),
                             onRelink: { relinkTarget = asset },
                             onReplace: { replaceTarget = asset },
                             onRename: {
                                 draftName = asset.name
                                 renameTarget = asset
                             },
                             onReveal: { reveal(asset) },
                             onRemove: { removalTarget = asset })
            }
        }
    }

    private var libraryFooter: String {
        if store.assets.isEmpty {
            return "The images, videos, sounds and other files you add appear here, with where each one is stored and how many places use it."
        }
        return "Use a file's action menu, or Control-click it, to show it in Finder, rename it or remove it. Relink points a file at its new location. Replace Content swaps in a different file everywhere the old one is used."
    }

    // MARK: - Adding files

    private var addSection: some View {
        SettingsSection("Add Files", footer: "You can choose several files at once.") {
            LabeledContent {
                Button("Choose Files…") { importMode = .copy }
                    .help("Import files as copies inside the project")
                    .accessibilityLabel("Choose files to copy into the project")
            } label: {
                SettingsRowLabel(title: "Copy Into the Project",
                                 subtitle: "Stream keeps its own copy, so the file stays available if the original moves or is deleted.")
            }
            LabeledContent {
                Button("Choose Files…") { importMode = .link }
                    .help("Import files as links to the originals")
                    .accessibilityLabel("Choose files to link to")
            } label: {
                SettingsRowLabel(title: "Link to the Original",
                                 subtitle: "The file stays where it is, and Stream reads it from there.")
            }
            LabeledContent {
                Button("Choose Folder…") { folderImportPresented = true }
                    .help("Link a folder and everything in it")
            } label: {
                SettingsRowLabel(title: "Link a Folder",
                                 subtitle: "Stream reads the folder's contents from where they are. Folders are always linked, never copied.")
            }
        }
    }

    private var availabilitySection: some View {
        Section {
            LabeledContent {
                Button("Check Now") { store.refreshAvailability() }
                    .help("Check again whether every file can be found")
            } label: {
                SettingsRowLabel(title: "Check for Missing Files",
                                 subtitle: "Stream also checks when a disk connects or disconnects, and when you return to the app.")
            }
        }
    }

    private func reveal(_ asset: LibraryAsset) {
        // The token holds the security-scope grant for the duration of the
        // reveal call; Finder only needs the path.
        guard let access = store.access(for: asset.id), access.isAccessible else { return }
        NSWorkspace.shared.activateFileViewerSelecting([access.url])
    }

    // MARK: - Alert copy

    private var renameTitle: String {
        guard let renameTarget else { return "Rename" }
        return "Rename “\(renameTarget.name)”"
    }

    private var removalTitle: String {
        guard let removalTarget else { return "Remove From the Library?" }
        return "Remove “\(removalTarget.name)” From the Library?"
    }

    private func removalMessage(for asset: LibraryAsset) -> String {
        let places = store.usageSites(of: asset.id).count
        let usage: String
        switch places {
        case 0: usage = "Nothing in the project uses it."
        case 1: usage = "It is used in 1 place, which will show it as missing."
        default: usage = "It is used in \(places) places, which will show it as missing."
        }
        let file = asset.storage == .projectCopy
            ? "The project's copy of the file is deleted."
            : "The original file is left untouched."
        return "\(usage) \(file)"
    }

    // MARK: - Presentation bindings

    private var fileImportPresented: Binding<Bool> {
        Binding(get: { importMode != nil },
                set: { if !$0 { importMode = nil } })
    }

    private var relinkPresented: Binding<Bool> {
        Binding(get: { relinkTarget != nil },
                set: { if !$0 { relinkTarget = nil } })
    }

    private var replacePresented: Binding<Bool> {
        Binding(get: { replaceTarget != nil },
                set: { if !$0 { replaceTarget = nil } })
    }

    private var renamePresented: Binding<Bool> {
        Binding(get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } })
    }

    private var removalPresented: Binding<Bool> {
        Binding(get: { removalTarget != nil },
                set: { if !$0 { removalTarget = nil } })
    }
}

/// One asset: a row with its kind, name, file and storage summary, its
/// availability and its action menu, followed — only while the file is
/// missing — by a row that says what happened and offers the repair.
private struct AssetRowView: View {
    let asset: LibraryAsset
    let availability: AssetAvailability
    let usageSites: [String]
    let onRelink: () -> Void
    let onReplace: () -> Void
    let onRename: () -> Void
    let onReveal: () -> Void
    let onRemove: () -> Void

    var body: some View {
        Group {
            LabeledContent {
                HStack(spacing: 10) {
                    availabilityBadge
                    actionMenu
                }
            } label: {
                SettingsRowLabel(title: asset.name, subtitle: summary,
                                 systemImage: asset.kind.systemImage, tint: kindTint)
            }
            if case .missing(let reason) = availability {
                LabeledContent {
                    Button("Relink…", action: onRelink)
                        .accessibilityLabel("Relink \(asset.name)")
                } label: {
                    SettingsNotice(repairHint(for: reason), systemImage: repairImage(for: reason))
                }
                .padding(.leading, 32)
            }
        }
        .contextMenu { actions }
    }

    /// The file, where it lives, what it is and how much it is used, on one
    /// line under the name.
    private var summary: String {
        var parts = [asset.fileName, asset.storage.displayName]
        if let size = asset.metadata.byteSize {
            parts.append(Self.formatBytes(size))
        }
        if let duration = asset.metadata.durationSeconds {
            parts.append(Self.formatDuration(duration))
        }
        if let width = asset.metadata.pixelWidth,
           let height = asset.metadata.pixelHeight {
            parts.append("\(width)×\(height)")
        }
        parts.append(usage)
        return parts.joined(separator: " · ")
    }

    private var usage: String {
        switch usageSites.count {
        case 0: "Not used"
        case 1: "Used in 1 place"
        default: "Used in \(usageSites.count) places"
        }
    }

    private var kindTint: Color {
        switch asset.kind {
        case .video: .pink
        case .audio: .orange
        case .image: .blue
        case .folder: .teal
        case .document, .other: .gray
        }
    }

    /// Reveal, rename, relink, replace and remove: the same actions in the
    /// row's menu and in its context menu.
    @ViewBuilder
    private var actions: some View {
        Button("Show in Finder", action: onReveal)
            .disabled(!availability.isAvailable)
        Button("Rename…", action: onRename)
        Divider()
        Button("Relink…", action: onRelink)
        Button("Replace Content…", action: onReplace)
        Divider()
        Button("Remove From Library…", role: .destructive, action: onRemove)
    }

    private var actionMenu: some View {
        Menu {
            actions
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Show in Finder, rename, relink, replace or remove this file")
        .accessibilityLabel("Actions for \(asset.name)")
    }

    @ViewBuilder
    private var availabilityBadge: some View {
        switch availability {
        case .unknown:
            ProgressView()
                .controlSize(.small)
                .help("Checking availability…")
                .accessibilityLabel("Checking availability")
        case .available:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .help("Available")
                .accessibilityLabel("Available")
        case .missing(let reason):
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(reason.displayName)
                    .foregroundStyle(.studioSecondary)
                    .lineLimit(1)
            }
            .help("Missing: \(reason.displayName)")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Missing: \(reason.displayName)")
        }
    }

    /// The repair guidance per missing reason — honest about what happened
    /// and what Relink will do.
    private func repairHint(for reason: AssetMissingReason) -> String {
        switch reason {
        case .notLinked:
            return "No file is linked. Relink to the original file to grant access."
        case .bookmarkUnresolvable:
            return "The saved link no longer leads to a file. Relink to the file's current location."
        case .fileMovedOrDeleted:
            return "The file moved or was deleted (last at \(asset.lastKnownPath)). Relink to its new location."
        case .externalVolumeDisconnected:
            return "The file is on a disk that isn't connected (last at \(asset.lastKnownPath)). Reconnect the disk, or relink."
        case .accessRevoked:
            return "macOS no longer lets Stream open this file. Relink to grant access again."
        case .projectCopyMissing:
            return "The project's copy is missing. Relink to the original file to restore it."
        }
    }

    private func repairImage(for reason: AssetMissingReason) -> String {
        switch reason {
        case .externalVolumeDisconnected: "externaldrive.badge.xmark"
        case .accessRevoked: "lock.fill"
        case .notLinked, .bookmarkUnresolvable, .fileMovedOrDeleted, .projectCopyMissing: "questionmark.folder.fill"
        }
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

private extension Optional where Wrapped == LibraryAsset {
    /// The picker's content types for a relink/replace target: folders pick
    /// folders, everything else picks files of any type (the store re-infers
    /// the kind on replace).
    var pickTypes: [UTType] {
        if case .some(let asset) = self, asset.kind == .folder { return [.folder] }
        return [.item]
    }
}
