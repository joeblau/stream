import SwiftUI

private enum StudioControllerPanelLookup {
    nonisolated static func hasEndpoint(_ endpoints: [StudioMIDITransport.Endpoint], id: Int32) -> Bool {
        for endpoint in endpoints { if endpoint.id == id { return true } }
        return false
    }
    nonisolated static func target(_ targets: [StudioControllerTarget], id: String) -> StudioControllerTarget? {
        for target in targets { if target.id == id { return target } }
        return nil
    }
}

/// The pages Controllers pushes onto the settings stack.
enum StudioControllerPage: Hashable {
    case pairedClients, midi, osc, mappings, adapters

    var title: String {
        switch self {
        case .pairedClients: "Paired Clients"
        case .midi: "MIDI"
        case .osc: "OSC"
        case .mappings: "Mappings"
        case .adapters: "Adapters"
        }
    }
}

/// Controllers, first page: a row each for MIDI, OSC and the mappings.
struct StudioControllerLinks: View {
    @ObservedObject var manager: StudioControllerManager

    var body: some View {
        SettingsSection("MIDI and OSC",
                        footer: "Mappings travel with the project. Ports, device choices and the MIDI and OSC switches stay on this Mac.") {
            SettingsLink("MIDI", systemImage: "pianokeys", tint: .purple,
                         detail: manager.midiEnabled ? "On" : "Off", value: StudioControllerPage.midi)
            SettingsLink("OSC", systemImage: "network", tint: .teal,
                         detail: manager.oscEnabled ? "On" : "Off", value: StudioControllerPage.osc)
            SettingsLink("Mappings", systemImage: "arrow.left.arrow.right", tint: .gray,
                         detail: manager.document.mappings.isEmpty ? nil : String(manager.document.mappings.count),
                         value: StudioControllerPage.mappings)
        }
    }
}

/// Controllers › MIDI: the switch, then the device the studio listens to and
/// the one it reports back on.
struct StudioMIDISettingsPage: View {
    @ObservedObject var manager: StudioControllerManager
    @State private var sourceID: Int32 = 0
    @State private var destinationID: Int32 = 0
    @State private var channel: UInt8 = 15

    private var hasChanges: Bool {
        sourceID != manager.sourceID || destinationID != manager.destinationID || channel != manager.feedbackChannel
    }

    var body: some View {
        SettingsForm {
            Section {
                Toggle(isOn: Binding(get: { manager.midiEnabled }, set: { manager.setMIDIEnabled($0) })) {
                    SettingsRowLabel(title: "MIDI Input", subtitle: manager.midiStatus)
                }
            }
            SettingsSection("Devices",
                            footer: "Only the chosen source can control this project. Feedback needs its own destination, on a channel your controller supports and no mapping uses.") {
                Picker("Source", selection: $sourceID) {
                    Text("None").tag(Int32(0))
                    ForEach(manager.sources) { Text($0.name).tag($0.id) }
                    if sourceID != 0 && !StudioControllerPanelLookup.hasEndpoint(manager.sources, id: sourceID) {
                        Text("Disconnected Source \(sourceID)").tag(sourceID)
                    }
                }
                .accessibilityLabel("MIDI source")
                Picker("Feedback Destination", selection: $destinationID) {
                    Text("Off").tag(Int32(0))
                    ForEach(manager.destinations) { Text($0.name).tag($0.id) }
                    if destinationID != 0 && !StudioControllerPanelLookup.hasEndpoint(manager.destinations, id: destinationID) {
                        Text("Disconnected Destination \(destinationID)").tag(destinationID)
                    }
                }
                Picker("Feedback Channel", selection: $channel) {
                    ForEach(0..<16) { Text("\($0 + 1)").tag(UInt8($0)) }
                }
                HStack {
                    Spacer()
                    Button("Apply") {
                        manager.configureMIDI(source: sourceID, destination: destinationID, feedbackChannel: channel)
                    }
                    .disabled(!hasChanges)
                    .accessibilityLabel("Apply MIDI devices")
                }
            }
            StudioControllerMessage(manager: manager)
        }
        .disabled(manager.persistenceBlocked)
        .onAppear {
            manager.refreshEndpoints()
            sourceID = manager.sourceID; destinationID = manager.destinationID; channel = manager.feedbackChannel
        }
    }
}

/// Controllers › OSC: the switch, then the ports on this Mac.
struct StudioOSCSettingsPage: View {
    @ObservedObject var manager: StudioControllerManager
    @State private var listenPort = "32146"
    @State private var feedbackPort = "0"

    private var hasChanges: Bool {
        listenPort != String(manager.oscPort) || feedbackPort != String(manager.oscFeedbackPort)
    }

    var body: some View {
        SettingsForm {
            Section {
                Toggle(isOn: Binding(get: { manager.oscEnabled }, set: { manager.setOSCEnabled($0) })) {
                    SettingsRowLabel(title: "OSC Input", subtitle: manager.oscStatus)
                }
            }
            SettingsSection("Ports",
                            footer: "OSC listens only on this Mac (127.0.0.1), so only software here can run mapped commands. Set the feedback port to 0 to turn feedback off. A value takes one argument from 0 to 1, and bundles must be immediate.") {
                TextField("Input Port", text: $listenPort)
                    .multilineTextAlignment(.trailing)
                    .accessibilityLabel("OSC input UDP port")
                TextField("Feedback Port", text: $feedbackPort)
                    .multilineTextAlignment(.trailing)
                    .accessibilityLabel("OSC feedback UDP port, 0 for off")
                HStack {
                    Spacer()
                    Button("Apply") {
                        if let port = UInt16(listenPort), let feedback = UInt16(feedbackPort) {
                            manager.configureOSC(port: port, feedbackPort: feedback)
                        } else {
                            manager.message = "Enter UDP ports from 1 to 65535; use 0 to disable feedback."
                        }
                    }
                    .disabled(!hasChanges)
                    .accessibilityLabel("Apply OSC ports")
                }
            }
            StudioControllerMessage(manager: manager)
        }
        .disabled(manager.persistenceBlocked)
        .onAppear {
            listenPort = String(manager.oscPort); feedbackPort = String(manager.oscFeedbackPort)
        }
    }
}

/// Controllers › Mappings: tie a MIDI control or an OSC address to a studio
/// command or value, and review the ties that exist.
struct StudioControllerMappingsPage: View {
    @ObservedObject var manager: StudioControllerManager
    @State private var targetID = ""
    @State private var address = "/studio/take"
    @State private var inverted = false

    var body: some View {
        let targets = manager.targets()
        SettingsForm {
            SettingsSection("New Mapping") {
                Picker("Action", selection: $targetID) {
                    Text("Choose a Command or Value").tag("")
                    ForEach(targets) { Text("\($0.kind == .value ? "Value: " : "")\($0.title)").tag($0.id) }
                }
                if let target = StudioControllerPanelLookup.target(targets, id: targetID) {
                    if target.kind == .value {
                        Toggle("Invert the Value", isOn: $inverted)
                    }
                    LabeledContent {
                        if manager.learningTarget != nil {
                            Button("Cancel") { manager.cancelLearning() }
                                .accessibilityLabel("Cancel MIDI Learn")
                        } else {
                            Button("Learn…") { manager.learn(targetID: target.id, kind: target.kind, inverted: inverted) }
                                .accessibilityLabel("MIDI Learn")
                        }
                    } label: {
                        SettingsRowLabel(title: "MIDI",
                                         subtitle: manager.learningTarget != nil
                                             ? "Move or press the control on your device."
                                             : "Learn the next control you move or press.")
                    }
                    LabeledContent {
                        HStack(spacing: 8) {
                            TextField("OSC address", text: $address)
                                .labelsHidden()
                                .frame(minWidth: 140, maxWidth: 220)
                                .accessibilityLabel("Literal OSC address")
                            Button("Add") {
                                _ = manager.add(.init(input: .osc(address), targetID: target.id, kind: target.kind,
                                                      inverted: target.kind == .value && inverted))
                            }
                            .accessibilityLabel("Map OSC")
                        }
                    } label: {
                        Text("OSC Address")
                    }
                    if let reason = target.unavailableReason {
                        SettingsNotice(reason, kind: .info)
                    }
                }
            }
            SettingsSection("Mappings",
                            footer: "A command runs when its control is pressed, and needs a release before it runs again. Values update up to 20 times a second. Feedback reports the studio's current state, not whether an action succeeded.") {
                if manager.document.mappings.isEmpty {
                    SettingsEmptyRow("No controls are mapped.")
                }
                ForEach(manager.document.mappings) { mapping in
                    LabeledContent {
                        Button("Remove") { manager.remove(mapping.id) }
                            .accessibilityLabel("Remove \(mapping.label) mapping")
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mapping.label)
                            Text(StudioControllerPanelLookup.target(targets, id: mapping.targetID)?.title
                                 ?? "Missing action: \(mapping.targetID)")
                                .studioTextStyle(.callout)
                                .foregroundStyle(.studioSecondary)
                            if case .osc = mapping.input {
                                Text("Feedback: \(mapping.feedbackAddress)")
                                    .font(.callout.monospaced())
                                    .foregroundStyle(.studioSecondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
            }
            StudioControllerMessage(manager: manager)
        }
        .disabled(manager.persistenceBlocked)
    }
}

/// The manager's latest message (a rejected port, a learn that timed out),
/// as its own section so it reads the same on every controller page.
private struct StudioControllerMessage: View {
    @ObservedObject var manager: StudioControllerManager

    var body: some View {
        if let message = manager.message {
            Section {
                SettingsNotice(message)
                    .accessibilityAddTraits(.updatesFrequently)
            }
        }
    }
}
