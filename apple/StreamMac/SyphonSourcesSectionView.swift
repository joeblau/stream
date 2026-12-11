import SwiftUI

/// C09 (issue #163): Sources › Syphon in Settings — the Syphon-source
/// registry, as two grouped-form sections:
///
/// - SYPHON SOURCES (project-level `SourceDefinition`s with a `.syphon`
///   payload): each is a row with the live capture status from
///   `CaptureSourcePool` (receiving / idle / missing-or-error, keyed by the
///   source's payload identity — the same key capture demand uses), Rename
///   and Remove, and beneath it the server it receives from (changing it
///   relinks the source to another discovered server).
/// - AVAILABLE SERVERS (the pool's live `SyphonServerDirectory` view): each
///   running server that's not yet registered gets an Add button, which
///   registers it as a reusable source; layers then bind it from the layer
///   panel's Add menu.
///
/// Registry edits are IMMEDIATE (S05 semantics), exactly like the screen
/// sources. Honest unavailable states: builds without the Syphon package
/// say so plainly, and an empty directory shows guidance instead of a dead
/// list (no servers running is the normal state, not an error).
struct SyphonSourcesSectionView: View {
    @EnvironmentObject private var sceneStore: SceneStore
    @EnvironmentObject private var controller: StreamController

    @State private var renameTarget: SourceDefinition?
    @State private var draftName = ""

    private var discovery: SyphonServerDiscovery {
        controller.capturePool.syphonDiscovery
    }

    private var syphonSources: [SourceDefinition] {
        sceneStore.sources.filter { $0.payload.isSyphon }
    }

    /// Discovered servers no registered source points at yet.
    private var unregisteredServers: [DiscoveredSyphonServer] {
        discovery.servers.filter { server in
            !syphonSources.contains { source in
                guard case .syphon(let payload) = source.payload else { return false }
                return server.matches(payload)
            }
        }
    }

    /// A source's own rows sit in from its name, level with the title beside
    /// the icon tile.
    private var subRowInset: CGFloat { StudioSettingsMetrics.rowTile + 10 }

    var body: some View {
        if SyphonServerDiscovery.isSupported {
            SettingsSection("Syphon Sources",
                            footer: "A source receives video only while a visible layer uses it. Choosing a different server changes the source in every layer that uses it.") {
                if syphonSources.isEmpty {
                    SettingsEmptyRow("No Syphon sources yet.")
                }
                ForEach(syphonSources) { source in
                    sourceRows(source)
                }
            }
            .alert("Rename Source", isPresented: renamePresented) {
                TextField("Name", text: $draftName)
                Button("Rename") {
                    if let renameTarget {
                        let trimmed = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            sceneStore.renameSource(renameTarget.id, to: trimmed)
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
            SettingsSection("Available Servers",
                            footer: "Apps that publish video with Syphon, such as OBS, MadMapper, Resolume and VDMX, appear here while they are open. Add a server to use it as a source in any scene.") {
                if unregisteredServers.isEmpty {
                    SettingsEmptyRow(discovery.servers.isEmpty
                                     ? "No Syphon servers are running."
                                     : "Every running server has been added.")
                }
                ForEach(unregisteredServers) { server in
                    discoveredRow(server)
                }
            }
        } else {
            Section {
                SettingsNotice("This version of Stream doesn't include Syphon, so it can't receive video from other apps on this Mac.",
                               kind: .info)
            }
        }
    }

    private func beginRename(_ source: SourceDefinition) {
        draftName = source.name
        renameTarget = source
    }

    // MARK: - Rows

    /// One registered source: its name and state with Rename and Remove, then
    /// the server it receives from and any capture problem as rows of its
    /// own.
    @ViewBuilder
    private func sourceRows(_ source: SourceDefinition) -> some View {
        LabeledContent {
            HStack(spacing: 8) {
                Button("Rename…") { beginRename(source) }
                    .accessibilityLabel("Rename \(source.name)")
                Button("Remove", role: .destructive) {
                    sceneStore.removeSource(source.id)
                }
                .accessibilityLabel("Remove \(source.name)")
            }
        } label: {
            SettingsRowLabel(title: source.name, subtitle: stateSummary(for: source),
                             systemImage: "app.connected.to.app.below.fill", tint: .teal)
        }
        .contextMenu {
            Button("Rename…") { beginRename(source) }
            Menu("Relink to Server") {
                if discovery.servers.isEmpty {
                    Button("No Syphon Servers Running") {}
                        .disabled(true)
                }
                ForEach(discovery.servers) { server in
                    Button(server.displayTitle) {
                        sceneStore.relinkSource(source.id, to: .syphon(server.payload))
                    }
                }
            }
            Divider()
            Button("Remove Source", role: .destructive) {
                sceneStore.removeSource(source.id)
            }
        }

        if case .syphon(let payload) = source.payload {
            serverPicker(for: source, payload: payload)
                .padding(.leading, subRowInset)
        }

        if case .error(let message) = status(for: source) {
            SettingsNotice(message)
                .padding(.leading, subRowInset)
        }
    }

    /// The server a source receives from. A server that isn't running stays
    /// listed, so the row never shows an empty choice.
    private func serverPicker(for source: SourceDefinition, payload: SyphonSourcePayload) -> some View {
        Picker("Server", selection: Binding(
            get: { payload },
            set: { sceneStore.relinkSource(source.id, to: .syphon($0)) }
        )) {
            ForEach(discovery.servers) { server in
                Text(server.displayTitle).tag(server.payload)
            }
            if !discovery.servers.contains(where: { $0.matches(payload) }) {
                Text("\(payload.displayTitle) (Not Running)").tag(payload)
            }
        }
        .accessibilityLabel("\(source.name) server")
        .help("Receive from a different Syphon server. Every layer that uses this source follows.")
    }

    private func discoveredRow(_ server: DiscoveredSyphonServer) -> some View {
        LabeledContent {
            Button("Add") {
                sceneStore.addSource(
                    SourceDefinition(name: server.displayTitle,
                                     payload: .syphon(server.payload)))
            }
            .help("Add this server as a source that any scene can use.")
            .accessibilityLabel("Add \(server.displayTitle)")
        } label: {
            SettingsRowLabel(title: server.displayTitle,
                             systemImage: "antenna.radiowaves.left.and.right", tint: .teal)
        }
    }

    // MARK: - Status

    private enum SourceStatus {
        case capturing, idle, error(String)
    }

    /// The pool's live view of this source, keyed by its payload identity —
    /// the same key capture demand uses, so a status here always matches
    /// what the pool is actually doing. The MISSING state (server quit)
    /// arrives through `sourceErrors`, exactly like hot-unplugged devices.
    private func status(for source: SourceDefinition) -> SourceStatus {
        guard case .syphon(let payload) = source.payload else { return .idle }
        let key = CaptureSourceKey.syphon(payload)
        if controller.capturePool.activeSources.contains(key) {
            return .capturing
        }
        if let message = controller.capturePool.sourceErrors[key] {
            return .error(message)
        }
        return .idle
    }

    /// The line under a source's name. The server itself is named in the row
    /// beneath.
    private func stateSummary(for source: SourceDefinition) -> String {
        switch status(for: source) {
        case .capturing: return "Receiving"
        case .idle: return "Idle"
        case .error: return "Unavailable"
        }
    }

    // MARK: - Rename alert

    private var renamePresented: Binding<Bool> {
        Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } })
    }
}
