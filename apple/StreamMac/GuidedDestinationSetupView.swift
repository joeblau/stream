import SwiftUI
import StreamCore

/// Destinations › Set Up <service>: the guided setup for a service that
/// issues its own server URL and key. The steps read top to bottom, one
/// section each: check the requirements, match the protocol, review the
/// starting profile, then create the destination.
struct GuidedDestinationSetupView: View {
    var template: DestinationProviderTemplate
    var create: (StreamProtocol) -> Void
    @State private var transport: StreamProtocol
    @State private var grantedIngest = false
    init(template: DestinationProviderTemplate, create: @escaping (StreamProtocol) -> Void) {
        self.template = template; self.create = create
        _transport = State(initialValue: template.transports[0])
    }

    var body: some View {
        SettingsForm {
            SettingsSection("Requirements", footer: DestinationProviderGuidance.reviewNote(for: template)) {
                DestinationProviderGuidance(template: template, transport: transport)
            }
            SettingsSection("Protocol",
                            footer: "Choose the protocol of the server URL your account issued.") {
                Picker("Protocol", selection: $transport) {
                    ForEach(template.transports, id: \.self) { Text($0.displayName).tag($0) }
                }
            }
            startingProfile
            SettingsSection("Create the Destination",
                            footer: "The new destination is turned off and has no server URL or key. Enter the details your account issued, review its canvas and test the event. Then apply it and turn it on when you're ready.") {
                Toggle(isOn: $grantedIngest) {
                    SettingsRowLabel(title: "My Account Has Issued Stream Credentials",
                                     subtitle: "A server URL and key for sending from an external encoder.")
                }
                HStack {
                    Spacer()
                    Button("Create Destination") { create(transport) }
                        .disabled(!grantedIngest)
                        .modifier(StudioGlassButtonStyle(prominent: true))
                }
            }
        }
    }

    /// What the new destination will send, before any edits.
    @ViewBuilder
    private var startingProfile: some View {
        let destination = template.makeDestination(transport: transport)
        if destination.followsProgramProfile {
            SettingsSection("Starting Profile",
                            footer: "Review Program's canvas, frame rate and encoder settings against the requirements your account issued for the event before you turn this destination on.") {
                SettingsValueRow("Size and Frame Rate", value: "Same as Program")
            }
        } else {
            SettingsSection("Starting Profile",
                            footer: "You can change these on the destination's page after it is created.") {
                SettingsValueRow("Size",
                                 value: "\(destination.outputProfile.canvasWidth) × \(destination.outputProfile.canvasHeight)")
                SettingsValueRow("Frame Rate", value: "\(destination.outputProfile.frameRate) fps")
                SettingsValueRow("Video",
                                 value: "\(destination.videoCodec.displayName), \(destination.videoBitrate / 1000) kbps")
                SettingsValueRow("Audio", value: "\(destination.audioBitrate / 1000) kbps")
                SettingsValueRow("Keyframe Interval",
                                 value: String(format: "%.0f seconds", destination.keyframeSeconds ?? 2))
            }
        }
    }
}

/// The rows of a service's setup guide: what the account needs, how its key
/// behaves, and what Stream can and can't do for it. Goes inside a section;
/// `reviewNote(for:)` is that section's footer.
struct DestinationProviderGuidance: View {
    var template: DestinationProviderTemplate
    var transport: StreamProtocol

    /// When the guide was last checked, and the reminder to check again.
    static func reviewNote(for template: DestinationProviderTemplate) -> String {
        "This guide was reviewed on \(template.guidanceReviewedOn). Check your account's current requirements before each event."
    }

    var body: some View {
        requirement("Account and Access", template.accountRequirement)
        requirement("Stream Key", template.keyLifecycle)
        requirement("Orientation", template.orientationRequirement)
        requirement("Event Controls", template.eventControl)
        if transport == .whip {
            SettingsNotice(template.protocolSetup(transport))
                .textSelection(.enabled)
        } else {
            requirement("\(transport.displayName) Setup", template.protocolSetup(transport))
        }
        SettingsNotice(template.encoderCaveat)
            .textSelection(.enabled)
        requirement("Not Available in Stream", template.capabilityDisclosure)
        requirement("About This Guide", template.evidenceNotice)
        ForEach(template.sources, id: \.url) { source in
            Link(source.title, destination: source.url)
        }
    }

    private func requirement(_ title: String, _ value: String) -> some View {
        SettingsRowLabel(title: title, subtitle: value)
            .textSelection(.enabled)
    }
}

enum StreamingPreset: String, Identifiable, CaseIterable {
    case youtube = "YouTube", kick = "Kick", twitch = "Twitch", x = "X"
    case restream = "Restream", custom = "Custom RTMP"
    var id: Self { self }

    /// The service's own mark at row size. A custom address has no mark, so
    /// it gets a glyph tile like any other settings row.
    @ViewBuilder var icon: some View {
        if self == .custom {
            SettingsIconTile(systemImage: "link", tint: .blue)
        } else {
            SettingsBrandIcon(service: rawValue)
        }
    }
    var endpoint: String {
        switch self {
        case .youtube: "rtmps://a.rtmps.youtube.com:443/live2"
        case .twitch: "rtmps://ingest.global-contribute.live-video.net/app"
        case .restream: "rtmps://live.restream.io/live"
        default: ""
        }
    }
    var dashboard: (String, String)? {
        switch self {
        case .youtube: ("YouTube Studio", "https://studio.youtube.com")
        case .kick: ("Kick Creator Dashboard", "https://dashboard.kick.com")
        case .twitch: ("Twitch Creator Dashboard", "https://dashboard.twitch.tv")
        case .x: ("X Media Studio", "https://studio.x.com")
        case .restream: ("Restream Dashboard", "https://app.restream.io")
        case .custom: nil
        }
    }
    var instructions: String {
        switch self {
        case .youtube: "Open Go Live in YouTube Studio and copy the stream key for your broadcast."
        case .kick: "In your Creator Dashboard, open Settings → Stream URL & Key and copy both values."
        case .twitch: "Copy your primary stream key from Settings → Stream in the Creator Dashboard."
        case .x: "Select a source in Media Studio Producer and copy its server URL and stream key."
        case .restream: "Choose your channels in Restream, then copy the stream key from your encoder setup."
        case .custom: "Enter the RTMP or RTMPS server URL and stream key supplied by your streaming service."
        }
    }
    func destination(transport: StreamProtocol) -> StreamDestination {
        switch self {
        case .restream: DestinationProviderTemplate.restream.makeDestination(transport: transport)
        case .x: DestinationProviderTemplate.x.makeDestination(transport: transport)
        default: StreamDestination(name: rawValue, transport: transport, isEnabled: false,
                                   followsProgramProfile: false, outputProfile: .default)
        }
    }
}

/// Destinations › Add <service>: two steps, each its own page. The first
/// takes the server URL and stream key; the second names the destination and
/// adds it to the list.
struct StreamingPresetSetup: View {
    let preset: StreamingPreset
    let add: (StreamDestination, DestinationCredentials) -> Void
    @Binding var path: NavigationPath
    private enum Step: Hashable { case review }
    @State private var endpoint: String
    @State private var streamKey = ""
    @State private var name: String
    @State private var includeInGoLive = true

    init(preset: StreamingPreset, path: Binding<NavigationPath>, add: @escaping (StreamDestination, DestinationCredentials) -> Void) {
        _path = path
        self.preset = preset
        self.add = add
        _endpoint = State(initialValue: preset.endpoint)
        _name = State(initialValue: preset.rawValue)
    }

    private var credentials: DestinationCredentials {
        .init(endpoint: endpoint.trimmingCharacters(in: .whitespacesAndNewlines),
              streamKey: streamKey.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    private var destination: StreamDestination {
        let transport: StreamProtocol = credentials.endpoint.lowercased().hasPrefix("rtmp://") ? .rtmp : .rtmps
        var result = preset.destination(transport: transport)
        result.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        result.isEnabled = includeInGoLive
        return result
    }
    /// What stops this destination from being saved, most important first.
    private var problems: [String] {
        DestinationValidator.errors(destination, credentials: credentials)
    }
    private var isIncomplete: Bool {
        credentials.endpoint.isEmpty || credentials.streamKey.isEmpty || !problems.isEmpty
    }
    /// The service's own page for stream keys, when it has one.
    private var dashboard: (title: String, url: URL)? {
        guard let (title, address) = preset.dashboard, let url = URL(string: address) else { return nil }
        return (title, url)
    }

    var body: some View {
        connectionStep
            .settingsPage("Add \(preset.rawValue)")
            .navigationDestination(for: Step.self) { _ in
                reviewStep.settingsPage("Review \(preset.rawValue)")
            }
    }

    private var connectionStep: some View {
        SettingsForm {
            SettingsSection("Step 1 of 2: Server and Stream Key",
                            footer: dashboard == nil ? preset.instructions : nil) {
                if let dashboard {
                    LabeledContent {
                        Link("Open", destination: dashboard.url)
                            .accessibilityLabel("Open \(dashboard.title)")
                    } label: {
                        SettingsRowLabel(title: dashboard.title, subtitle: preset.instructions)
                    }
                }
                TextField("Server URL", text: $endpoint, prompt: Text("rtmps://server/app"))
                    .autocorrectionDisabled()
                SecureField("Stream Key", text: $streamKey, prompt: Text("Paste stream key"))
                if !credentials.endpoint.isEmpty, let problem = problems.first {
                    SettingsNotice(problem)
                }
                HStack {
                    Spacer()
                    Button("Continue") { path.append(Step.review) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(isIncomplete)
                }
            }
        }
    }

    private var reviewStep: some View {
        SettingsForm {
            SettingsSection("Step 2 of 2: Review",
                            footer: "This adds the destination to your list. Choose Apply Destinations there to save it. The server URL and stream key are stored in this Mac’s Keychain.") {
                TextField("Name", text: $name, prompt: Text("Destination name"))
                SettingsValueRow("Server", value: URLComponents(string: credentials.endpoint)?.host ?? "")
                SettingsValueRow("Protocol", value: destination.transport.displayName)
                Toggle("Include in Go Live", isOn: $includeInGoLive)
                if let problem = problems.first {
                    SettingsNotice(problem)
                }
                HStack {
                    Spacer()
                    Button("Add Destination") { add(destination, credentials) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(isIncomplete)
                }
            }
        }
    }
}
