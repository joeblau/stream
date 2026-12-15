import AppKit
@preconcurrency import ApplicationServices
import SwiftUI
import UniformTypeIdentifiers

struct ApplicationLayerPicker: View {
    let add: (String, String, LayerFrameFormat?) -> Void
    @Environment(\.dismiss) private var dismiss
    private struct Application: Identifiable {
        let id: String
        let name: String
        let icon: NSImage?
    }

    @State private var choices: [String: Application] = [:]
    @State private var selection: String?
    @State private var format: LayerFrameFormat? = .programFrame
    @State private var error: String?
    @State private var canResize = false

    private var applications: [Application] {
        choices.values.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                StudioSectionHeading(title: "Add Application Layer", systemImage: "macwindow")
                Spacer()
                Button(action: chooseInstalledApplication) {
                    Label("Browse…", systemImage: "folder")
                }
                .modifier(StudioGlassButtonStyle(prominent: false))
                .help("Choose an installed application")
            }

            List(applications, selection: $selection) { app in
                HStack(spacing: 10) {
                    if let icon = app.icon {
                        Image(nsImage: icon).resizable().scaledToFit().frame(width: 28, height: 28)
                    } else {
                        Image(systemName: "macwindow").frame(width: 28, height: 28)
                    }
                    Text(app.name).lineLimit(1)
                }
                .padding(.vertical, 3)
                .tag(app.id)
                .listRowSeparator(.hidden)
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .background { StudioCardSurface() }
            .clipShape(RoundedRectangle(cornerRadius: StudioChromeMetrics.sectionRadius, style: .continuous))
            .accessibilityLabel("Applications")
            .overlay {
                if choices.isEmpty {
                    Text("Choose an installed app with Browse.").foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                LabeledContent("Frame format") {
                    Picker("Frame format", selection: $format) {
                        Text("Automatic").tag(Optional<LayerFrameFormat>.none)
                        ForEach(LayerFrameFormat.allCases, id: \.self) { Text($0.label).tag(Optional($0)) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                Text("Studio opens the app when sharing starts and captures its main window.")
                    .font(.callout).foregroundStyle(.secondary)
                if format != nil && !canResize {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .accessibilityHidden(true)
                        Text("Window resizing requires Accessibility access.")
                            .font(.caption)
                        Spacer()
                        Button("Allow…") {
                            Task { canResize = await WindowSizingClient().accessibility(prompt: true) }
                        }
                        .accessibilityLabel("Allow window resizing")
                        .modifier(StudioGlassButtonStyle(prominent: false))
                    }
                }
                if let error { Text(error).font(.callout).foregroundStyle(.orange) }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .modifier(StudioGlassButtonStyle(prominent: false))
                Button("Add Layer") {
                    guard let selection, let app = choices[selection] else { return }
                    add(app.name, app.id, format)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .modifier(StudioGlassButtonStyle(prominent: true))
                .disabled(selection == nil)
            }
            .controlSize(.large)
        }
        .padding(22)
        .frame(width: 510, height: 500)
        .background { StudioPanelGlow() }
        .onAppear {
            for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
                if let id = app.bundleIdentifier, id != Bundle.main.bundleIdentifier {
                    choices[id] = Application(id: id, name: app.localizedName ?? id, icon: app.icon)
                }
            }
        }
        .task { canResize = await WindowSizingClient().accessibility(prompt: false) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { canResize = await WindowSizingClient().accessibility(prompt: false) }
        }
    }

    private func chooseInstalledApplication() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.applicationBundle]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier, id != Bundle.main.bundleIdentifier else {
            error = "Choose an application other than Studio."
            return
        }
        let name = FileManager.default.displayName(atPath: url.path)
        choices[id] = Application(id: id, name: name, icon: NSWorkspace.shared.icon(forFile: url.path))
        selection = id
        error = nil
    }
}
