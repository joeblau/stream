import StreamCore
import SwiftUI

struct ShowPackagePreviewSheet: View {
    @EnvironmentObject private var workspace: StudioWorkspace
    let preview: ShowPackagePreview
    @State private var mode: ShowImportConflictMode

    init(preview: ShowPackagePreview) {
        self.preview = preview
        _mode = State(initialValue: preview.defaultImportMode)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "shippingbox")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Import Show Package")
                        .font(.title2.weight(.semibold))
                    Text(preview.name)
                        .font(.headline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Text(preview.includedMedia ? "Includes Media & LUTs" : "References Only")
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule().fill(preview.includedMedia ? Color.accentColor.opacity(0.2) : Color.orange.opacity(0.2))
                    )
                    .foregroundStyle(preview.includedMedia ? Color.accentColor : Color.orange)
            }

            HStack(spacing: 16) {
                Label("\(preview.sceneNames.count) \(preview.sceneNames.count == 1 ? "scene" : "scenes")",
                      systemImage: "rectangle.stack")
                Label("\(preview.fileCount) \(preview.fileCount == 1 ? "file" : "files")",
                      systemImage: "doc.on.doc")
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)

            GroupBox("Scenes in Package") {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(preview.sceneNames.enumerated()), id: \.offset) { _, sceneName in
                            HStack(spacing: 8) {
                                Image(systemName: "rectangle.inset.filled")
                                    .foregroundStyle(.secondary)
                                Text(sceneName)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer()
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .padding(6)
                }
                .frame(minHeight: 72, maxHeight: 132)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Import Mode")
                    .font(.headline)
                Picker("Import Mode", selection: $mode) {
                    ForEach(ShowImportConflictMode.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .labelsHidden()
                .pickerStyle(.radioGroup)
                .accessibilityIdentifier("show-package-import-mode")
                Text(mode.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Label(
                "Stream keys, tokens, private addresses, and machine bookmarks are excluded; imported destinations start disabled.",
                systemImage: "lock.shield"
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            if !workspace.canSwitch {
                Label("Stop streaming and recording before importing a show package.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if let error = workspace.error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button("Cancel", role: .cancel) {
                    workspace.importPreview = nil
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("show-package-cancel")

                Spacer()

                Button(workspace.packageBusy ? "Importing…" : "Import") {
                    Task { await workspace.importPreviewedPackage(mode: mode) }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(workspace.packageBusy || !workspace.canSwitch)
                .accessibilityIdentifier("show-package-import")
            }
        }
        .padding(20)
        .frame(width: 560)
        .interactiveDismissDisabled(workspace.packageBusy)
        .onChange(of: preview.id) { _, _ in
            mode = preview.defaultImportMode
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("show-package-preview-sheet")
    }
}

struct ShowImportRepairBanner: View {
    let summary: ShowImportRepairSummary
    let openAssets: () -> Void
    let openSources: () -> Void
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Imported \"\(summary.packageName)\" — Items Need Attention")
                        .studioTextStyle(.headline)
                    if !summary.missingLUTNames.isEmpty {
                        Text("Missing LUTs: \(formattedList(summary.missingLUTNames))")
                            .studioTextStyle(.caption)
                            .foregroundStyle(.studioSecondary)
                    }
                    if !summary.missingAssetNames.isEmpty {
                        Text("Missing assets: \(formattedList(summary.missingAssetNames))")
                            .studioTextStyle(.caption)
                            .foregroundStyle(.studioSecondary)
                    }
                    if !summary.unavailableSourceNames.isEmpty {
                        Text("Sources to rebind: \(formattedList(summary.unavailableSourceNames))")
                            .studioTextStyle(.caption)
                            .foregroundStyle(.studioSecondary)
                    }
                }
                Spacer(minLength: 12)
                HStack(spacing: 8) {
                    if summary.needsAssetRepair {
                        Button("Open Assets…", action: openAssets)
                            .controlSize(.small)
                    }
                    if summary.needsSourceRepair {
                        Button("Open Sources…", action: openSources)
                            .controlSize(.small)
                    }
                    Button("Dismiss", action: dismiss)
                        .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background { StudioGlassBackdrop(shape: RoundedRectangle(cornerRadius: StudioChromeMetrics.cardRadius, style: .continuous)) }
        .overlay(
            RoundedRectangle(cornerRadius: StudioChromeMetrics.cardRadius, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("show-import-repair-banner")
    }

    private func formattedList(_ names: [String]) -> String {
        let shown = names.prefix(4).joined(separator: ", ")
        let remaining = names.count - 4
        return remaining > 0 ? "\(shown), and \(remaining) more" : shown
    }
}
