import AppKit
import SwiftUI

/// Resolves a Controllers page to its view.
struct StudioControllerPageView: View {
    let page: StudioControllerPage
    let controllers: StudioControllerManager?
    let localControl: StudioLocalControlServer?
    let adapters: StudioAdapterManager?

    var body: some View {
        switch page {
        case .pairedClients:
            if let localControl { StudioPairedClientsPage(server: localControl, store: localControl.pairingStore) }
        case .midi:
            if let controllers { StudioMIDISettingsPage(manager: controllers) }
        case .osc:
            if let controllers { StudioOSCSettingsPage(manager: controllers) }
        case .mappings:
            if let controllers { StudioControllerMappingsPage(manager: controllers) }
        case .adapters:
            if let adapters, let localControl { StudioAdaptersPage(manager: adapters, server: localControl) }
        }
    }
}

/// Controllers, first page: the local control switch, Stream Deck, and the
/// clients paired with this Mac.
struct StudioLocalControlSettings: View {
    @ObservedObject var server: StudioLocalControlServer

    var body: some View {
        SettingsSection("Local Control",
                        footer: "Controllers connect only from this Mac, at 127.0.0.1:\(String(StudioLocalControlServer.port)). Pairing credentials stay in this Mac's Keychain and don't travel with projects.") {
            Toggle(isOn: Binding(get: { server.enabled }, set: { server.setEnabled($0) })) {
                SettingsRowLabel(title: "Allow Local Controllers", subtitle: server.status)
            }
            Toggle(isOn: Binding(get: { server.streamDeckAutomatic }, set: { server.setStreamDeckAutomatic($0) })) {
                SettingsRowLabel(title: "Connect Stream Deck Automatically",
                                 subtitle: "The Stream Studio plugin finds Stream on this Mac by itself. Turning this off disconnects it.")
            }
            .disabled(!server.enabled)
            StudioPairedClientsLink(store: server.pairingStore, connected: server.connectedClients)
        }
    }
}

private struct StudioPairedClientsLink: View {
    @ObservedObject var store: StudioControlPairingStore
    let connected: Int

    var body: some View {
        SettingsLink("Paired Clients",
                     subtitle: connected == 1 ? "1 client is connected now." : "\(connected) clients are connected now.",
                     systemImage: "link", tint: .blue,
                     detail: store.clients.isEmpty ? nil : String(store.clients.count),
                     value: StudioControllerPage.pairedClients)
    }
}

/// Controllers › Paired Clients: pair a controller, or take its access away.
private struct StudioPairedClientsPage: View {
    let server: StudioLocalControlServer
    @ObservedObject var store: StudioControlPairingStore
    @State private var name = ""

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        SettingsForm {
            SettingsSection("Pair a Client",
                            footer: "Stream Deck connects on its own. Pair other hardware and automation clients here; each gets credentials shown once.") {
                TextField("Name", text: $name, prompt: Text("Lighting Desk"))
                    .onSubmit(pair)
                HStack {
                    Spacer()
                    Button("Pair…", action: pair)
                        .disabled(trimmedName.isEmpty)
                }
            }
            SettingsSection("Paired Clients",
                            footer: "Revoking a client disconnects it and cancels the macro it is running.") {
                if store.clients.isEmpty {
                    SettingsEmptyRow("No clients are paired.")
                }
                ForEach(store.clients) { client in
                    LabeledContent(client.name) {
                        Button("Revoke", role: .destructive) { server.revoke(client.id) }
                            .accessibilityLabel("Revoke \(client.name)")
                    }
                }
            }
            if let error = store.lastError {
                Section { SettingsNotice(error) }
            }
        }
        .studioSheet(item: $store.pairing) { pairing in
            VStack(alignment: .leading, spacing: 14) {
                Text("Pair \(pairing.client.name)")
                    .studioTextStyle(.title2, weight: .bold)
                Text("Copy these credentials into the controller. The token is shown only now.")
                    .foregroundStyle(.studioSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Form {
                    LabeledContent("Client ID") {
                        Text(pairing.client.id.uuidString)
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                    }
                    LabeledContent("Token") {
                        Text(pairing.token)
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                            .multilineTextAlignment(.trailing)
                    }
                }
                .formStyle(.grouped)
                .scrollDisabled(true)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, -20)
                HStack {
                    Button("Copy Credentials") {
                        let credentials = "{\"clientID\":\"\(pairing.client.id.uuidString)\",\"token\":\"\(pairing.token)\",\"host\":\"127.0.0.1\",\"port\":\(StudioLocalControlServer.port),\"version\":1}"
                        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(credentials, forType: .string)
                    }
                    Spacer()
                    Button("Done") { store.pairing = nil }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
            .frame(minWidth: 540)
        }
    }

    private func pair() {
        guard !trimmedName.isEmpty else { return }
        store.pair(name: name)
        if store.pairing != nil { name = "" }
    }
}
