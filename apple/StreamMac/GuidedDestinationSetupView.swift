import SwiftUI
import StreamCore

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
        VStack(alignment: .leading, spacing: 12) {
            Text("Set Up \(template.name)").font(.title2)
            Group {
                VStack(alignment: .leading, spacing: 12) {
                    DestinationProviderGuidance(template: template, transport: transport)
                    Picker("Match the issued URL", selection: $transport) {
                        ForEach(template.transports, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    let destination = template.makeDestination(transport: transport)
                    if destination.followsProgramProfile {
                        Text("Follows the Program output profile. Review the active canvas, frame rate and encoder settings against your account-issued event requirements before enabling this destination.")
                            .font(.caption)
                    } else {
                        Text("Starting profile: \(destination.outputProfile.canvasWidth)×\(destination.outputProfile.canvasHeight) at \(destination.outputProfile.frameRate) fps, H.264, \(destination.videoBitrate / 1000) kbps video, \(destination.audioBitrate / 1000) kbps audio, \(destination.keyframeSeconds ?? 2, specifier: "%.0f")-second keyframes.")
                            .font(.caption)
                    }
                    Text("This creates a disabled draft with empty credentials. Paste the account-issued details, review its canvas and test the event, then apply and enable it when ready.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("My account has granted external ingest credentials", isOn: $grantedIngest)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                Button("Create Disabled Draft") { create(transport) }
                    .disabled(!grantedIngest).modifier(StudioGlassButtonStyle(prominent: true))
            }
        }
    }
}

struct DestinationProviderGuidance: View {
    var template: DestinationProviderTemplate
    var transport: StreamProtocol
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Guidance reviewed \(template.guidanceReviewedOn); verify current account requirements before each event.")
                .foregroundStyle(.secondary)
            requirement("Account / access", template.accountRequirement)
            requirement("Key lifecycle", template.keyLifecycle)
            requirement("Orientation", template.orientationRequirement)
            requirement("Provider event controls", template.eventControl)
            Text(template.protocolSetup(transport)).foregroundStyle(transport == .whip ? .orange : .secondary)
            Text(template.encoderCaveat).foregroundStyle(.orange)
            Text(template.capabilityDisclosure).foregroundStyle(.secondary)
            Text(template.evidenceNotice).foregroundStyle(.secondary)
            ForEach(template.sources, id: \.url) { Link($0.title, destination: $0.url) }
        }.font(.caption).textSelection(.enabled)
    }
    private func requirement(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).fontWeight(.semibold)
            Text(value)
        }
    }
}

enum StreamingPreset: String, Identifiable, CaseIterable {
    case youtube = "YouTube", kick = "Kick", twitch = "Twitch", x = "X"
    case restream = "Restream", custom = "Custom RTMP"
    var id: Self { self }

    var icon: some View {
        Group {
            if self == .custom {
                Image(systemName: "link")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.blue)
            } else {
                Image("Destination" + rawValue)
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.primary)
                    .frame(width: 24, height: 24)
            }
        }
        .frame(width: 34, height: 34)
        .accessibilityHidden(true)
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
    var body: some View {
        step(reviewing: false)
            .navigationDestination(for: Step.self) { _ in
                ScrollView { step(reviewing: true).padding(20) }
                    .navigationBarBackButtonHidden()
            }
    }

    private func step(reviewing: Bool) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                preset.icon
                Text(preset.rawValue).font(.title2.bold())
                Spacer()
                Text(reviewing ? "2 of 2" : "1 of 2").font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            if reviewing {
                Text("Review destination").font(.headline)
                LabeledContent("Name") { TextField("Destination name", text: $name).frame(width: 260) }
                LabeledContent("Server", value: URLComponents(string: credentials.endpoint)?.host ?? "")
                LabeledContent("Protocol", value: destination.transport.displayName)
                Toggle("Include in Go Live", isOn: $includeInGoLive)
                Text("Choose Apply Destinations in Settings to save this connection to your Mac’s Keychain.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text(preset.instructions).fixedSize(horizontal: false, vertical: true)
                if let (title, address) = preset.dashboard, let url = URL(string: address) {
                    Link("Open \(title) ↗", destination: url)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text("Server URL").font(.caption.weight(.medium))
                    TextField("rtmps://server/app", text: $endpoint)
                    Text("Stream key").font(.caption.weight(.medium)).padding(.top, 6)
                    SecureField("Paste stream key", text: $streamKey)
                }
                if !credentials.endpoint.isEmpty,
                   let error = DestinationValidator.errors(destination, credentials: credentials).first {
                    Text(error).font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer(minLength: 0)
            Divider()
            HStack {
                Spacer()
                Button(reviewing ? "Add Destination" : "Continue") {
                    if reviewing { add(destination, credentials) } else { path.append(Step.review) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(credentials.endpoint.isEmpty || credentials.streamKey.isEmpty ||
                          !DestinationValidator.errors(destination, credentials: credentials).isEmpty)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
