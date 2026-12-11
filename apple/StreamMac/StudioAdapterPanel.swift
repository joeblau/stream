import SwiftUI
import UniformTypeIdentifiers

/// Controllers, first page: the row that opens the adapters.
struct StudioAdapterLink: View {
    @ObservedObject var manager: StudioAdapterManager

    var body: some View {
        Section {
            SettingsLink("Adapters", subtitle: "Other apps that control the studio through a paired client.",
                         systemImage: "puzzlepiece.extension.fill", tint: .green,
                         detail: manager.document.adapters.isEmpty ? nil : String(manager.document.adapters.count),
                         value: StudioControllerPage.adapters)
        }
    }
}

/// Controllers › Adapters: the registered adapters, and registering another
/// from its manifest file.
struct StudioAdaptersPage: View {
    @ObservedObject var manager: StudioAdapterManager
    @ObservedObject var server: StudioLocalControlServer
    @ObservedObject private var pairingStore: StudioControlPairingStore
    @State private var importing = false
    @State private var manifest: StudioAdapterManifest?
    @State private var clientID: UUID?
    @State private var error: String?

    init(manager: StudioAdapterManager, server: StudioLocalControlServer) {
        self.manager = manager; self.server = server; pairingStore = server.pairingStore
    }

    var body: some View {
        SettingsForm {
            SettingsSection("Registered Adapters",
                            footer: "An adapter is a separate process that controls the studio through a paired client. Adapters can't carry source or output media in this version.") {
                if let error = manager.persistenceError {
                    SettingsNotice(error)
                }
                if manager.document.adapters.isEmpty {
                    SettingsEmptyRow("No adapters are registered.")
                }
                ForEach(manager.document.adapters) { adapter in
                    Toggle(isOn: Binding(get: { adapter.enabled },
                                         set: { enabled in perform { try manager.setEnabled(adapter.id, enabled) } })) {
                        SettingsRowLabel(title: adapter.manifest.name,
                                         subtitle: "\(adapter.manifest.vendor) · \(adapter.manifest.adapterVersion) · \(manager.status(adapter, server: server))")
                    }
                    .accessibilityLabel("Enable \(adapter.manifest.name)")
                    LabeledContent {
                        Button("Remove and Revoke", role: .destructive) { perform { try manager.remove(adapter.id) } }
                            .accessibilityLabel("Remove and revoke \(adapter.manifest.name)")
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Approved Commands")
                            Text(adapter.manifest.control?.allowedCommandIDs.joined(separator: ", ") ?? "None")
                                .font(.callout.monospaced())
                                .foregroundStyle(.studioSecondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.leading, 16)
                }
            }
            if let manifest {
                SettingsSection("Register \(manifest.name)",
                                footer: "Pair a client for this adapter alone, then choose it here. A new adapter starts turned off.") {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(manifest.control?.allowedCommandIDs.isEmpty == false
                             ? "Asks to Run \(manifest.control?.allowedCommandIDs.count ?? 0) Commands"
                             : "Reads Studio State Only")
                        if let commands = manifest.control?.allowedCommandIDs, !commands.isEmpty {
                            Text(commands.joined(separator: ", "))
                                .font(.callout.monospaced())
                                .foregroundStyle(.studioSecondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Picker("Paired Client", selection: $clientID) {
                        Text("Choose a Client").tag(Optional<UUID>.none)
                        ForEach(pairingStore.clients) { client in Text(client.name).tag(Optional(client.id)) }
                    }
                    .accessibilityLabel("Dedicated paired client")
                    HStack {
                        Spacer()
                        Button("Cancel") { self.manifest = nil; clientID = nil }
                        Button("Register") {
                            if let clientID {
                                perform { try manager.register(manifest, clientID: clientID); self.manifest = nil; self.clientID = nil }
                            }
                        }
                        .disabled(clientID == nil)
                        .accessibilityLabel("Register disabled")
                    }
                }
            } else {
                Section {
                    LabeledContent {
                        Button("Choose File…") { importing = true }
                            .accessibilityLabel("Register adapter manifest")
                    } label: {
                        SettingsRowLabel(title: "Register an Adapter", subtitle: "Choose the adapter's manifest file.")
                    }
                }
            }
            if let error {
                Section {
                    SettingsNotice(error)
                        .accessibilityLabel("Adapter error: \(error)")
                }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            perform {
                let url = try result.get(); let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
                let data = try handle.read(upToCount: 262145) ?? Data()
                guard data.count <= 262144 else { throw StudioAdapterManagerError(message: "Adapter manifests must be at most 256 KB.") }
                let value = try JSONDecoder().decode(StudioAdapterManifest.self, from: data)
                if let reason = value.hostCompatibilityError { throw StudioAdapterManagerError(message: reason) }
                manifest = value; clientID = nil
            }
        }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action(); error = nil } catch { self.error = error.localizedDescription }
    }
}
