import SwiftUI
import StreamCore

/// Settings › Destinations: the services Program is sent to. The first page
/// lists your destinations and the services you can add; every other page is
/// pushed onto the settings stack from here.
///
/// Edits are a draft. Nothing is saved, and no credential reaches the
/// Keychain, until Apply Destinations.
struct DestinationManagerView: View {
    @ObservedObject var session: DestinationSession
    var programProfile: OutputProfile
    @EnvironmentObject private var controller: StreamController
    @Environment(\.providerAccounts) private var providerAccounts
    @Binding var path: NavigationPath

    private enum Page: Hashable {
        case preset(StreamingPreset), guide(DestinationProviderTemplate), edit(UUID)
        case account(ManagedProvider), options, accounts, live, publishing, resilience, preflight
    }

    var body: some View {
        SettingsForm {
            SettingsPaneHeader(.destinations)
            if !session.draft.isEmpty { yourDestinations }
            pendingChanges
            addDestination
            morePages
        }
        .navigationDestination(for: Page.self) { page in
            pageContent(page).navigationBarBackButtonHidden()
        }
    }

    // MARK: - First page

    private var yourDestinations: some View {
        SettingsSection("Your Destinations",
                        footer: "Turn a destination on to send to it when you go live.") {
            ForEach(session.draft) { destination in
                destinationRow(destination)
            }
        }
    }

    private func destinationRow(_ destination: StreamDestination) -> some View {
        let id = destination.id
        return DestinationListRow(
            destination: destination,
            service: brand(of: destination),
            idleStatus: statusLine(destination),
            outputs: controller.destinationOutputs,
            isEnabled: Binding(
                get: { session.draft.first(where: { $0.id == id })?.isEnabled ?? false },
                set: { enabled in
                    if let index = session.draft.firstIndex(where: { $0.id == id }) {
                        session.draft[index].isEnabled = enabled
                    }
                }),
            open: {
                session.selectedID = id
                path.append(Page.edit(id))
            },
            remove: { session.remove(id) })
    }

    /// The service whose mark stands for a destination: the account it is
    /// linked to, the guide it was made from, or the service its name or
    /// server address names. Nil for a custom address.
    private func brand(of destination: StreamDestination) -> String? {
        switch destination.providerBinding?.provider {
        case .youtube: return "YouTube"
        case .twitch: return "Twitch"
        case .restream: return "Restream"
        default: break
        }
        switch destination.providerTemplate {
        case .restream: return "Restream"
        case .x: return "X"
        default: break
        }
        let name = destination.name.lowercased()
        let address = session.credentials[destination.id]?.endpoint ?? ""
        let host = URLComponents(string: address)?.host?.lowercased() ?? ""
        for service in ["YouTube", "Twitch", "Kick", "Restream"] {
            let key = service.lowercased()
            if name.contains(key) || host.contains(key) { return service }
        }
        if name == "x" || name.hasPrefix("x ") || host.hasSuffix("pscp.tv") { return "X" }
        return nil
    }

    /// What the list says under a destination's name while it isn't sending:
    /// the first thing that stops it from being applied or from going live,
    /// else whether it has been applied and is turned on.
    private func statusLine(_ destination: StreamDestination) -> String {
        let credentials = session.credentials[destination.id] ?? .init()
        let transport = destination.transport.displayName
        if let problem = DestinationValidator.errors(destination, credentials: credentials).first {
            return "\(transport) · \(problem)"
        }
        if let problem = DestinationValidator.startErrors(destination, credentials: credentials,
                                                          program: layoutProfile(for: destination)).first {
            return "\(transport) · \(problem)"
        }
        if !session.saved.contains(destination) || session.savedCredentials(for: destination.id) != credentials {
            return "\(transport) · Not applied yet."
        }
        return destination.isEnabled ? "\(transport) · Ready to go live." : "\(transport) · Off."
    }

    /// The profile of the layout a destination sends: Program's, or the
    /// secondary canvas's.
    private func layoutProfile(for destination: StreamDestination) -> OutputProfile {
        destination.canvas == .secondary ? controller.activeSecondaryProfile : programProfile
    }

    /// Destination edits wait in a draft. This is where they are applied or
    /// discarded, and where a failed save is reported.
    @ViewBuilder
    private var pendingChanges: some View {
        if session.isDirty || session.errorMessage != nil {
            Section {
                if let error = session.errorMessage {
                    SettingsNotice(error, kind: .error)
                }
                if session.isDirty {
                    LabeledContent {
                        HStack(spacing: 8) {
                            Button("Revert Changes") { session.revert() }
                            Button("Apply Destinations") { session.apply() }
                                .disabled(!session.canApply)
                                .modifier(StudioGlassButtonStyle(prominent: true))
                        }
                    } label: {
                        SettingsRowLabel(title: "Changes Not Applied",
                                         subtitle: session.canApply
                                             ? "Applying saves your destinations. Server URLs and stream keys are stored in this Mac’s Keychain."
                                             : "A destination has a problem that must be fixed before you can apply.")
                    }
                }
            }
        }
    }

    private var addDestination: some View {
        SettingsSection("Add a Destination",
                        footer: "Choose a service, then paste the server URL and stream key from its dashboard.") {
            ForEach(StreamingPreset.allCases) { preset in
                SettingsLink(preset.rawValue, value: Page.preset(preset)) { preset.icon }
                    .accessibilityLabel("Set up \(preset.rawValue)")
            }
            LabeledContent {
                Menu("Choose") {
                    ForEach(DestinationProviderTemplate.allCases) { template in
                        Button(template.name) { path.append(Page.guide(template)) }
                    }
                    Divider()
                    ForEach(StreamProtocol.allCases, id: \.self) { transport in
                        Button("Custom \(transport.displayName)") { session.create(transport); openSelectedDraft() }
                    }
                }
                .fixedSize()
                .accessibilityLabel("More services and protocols")
            } label: {
                SettingsRowLabel(title: "More Services and Protocols",
                                 subtitle: "Guided setup for other services, or a custom address for any protocol.",
                                 systemImage: "ellipsis", tint: .gray)
            }
        }
    }

    private var morePages: some View {
        Section {
            SettingsLink("Destination Options",
                         subtitle: "Accounts and events, live controls and publishing.",
                         systemImage: "slider.horizontal.3", tint: .gray, value: Page.options)
            SettingsLink("Preflight and Rehearsal",
                         subtitle: "Check that you’re ready, test your upload speed and rehearse off the air.",
                         systemImage: "checklist", tint: .green, value: Page.preflight)
        }
    }

    private func openSelectedDraft() {
        if let id = session.selectedID { path.append(Page.edit(id)) }
    }

    // MARK: - Pushed pages

    @ViewBuilder private func pageContent(_ page: Page) -> some View {
        switch page {
        case .preset(let preset):
            StreamingPresetSetup(preset: preset, path: $path) { destination, credentials in
                session.draft.append(destination)
                session.credentials[destination.id] = credentials
                session.selectedID = destination.id
                path = NavigationPath()
            }
        case .guide(let template):
            GuidedDestinationSetupView(template: template) { transport in
                session.create(template, transport: transport)
                path = NavigationPath()
                openSelectedDraft()
            }
            .settingsPage("Set Up \(template.name)")
        case .edit(let id):
            editPage(id)
        case .options:
            optionsPage.settingsPage("Destination Options")
        case .accounts:
            accountsPage.settingsPage("Accounts and Events")
        case .account(let provider):
            if let providerAccounts {
                ProviderAccountsView(accounts: providerAccounts, destinations: session,
                                     provider: provider, navigationPath: $path)
                    .settingsPage(provider.name)
            }
        case .live:
            DestinationLivePage(outputs: controller.destinationOutputs, destinations: session.saved,
                                ending: controller.ending,
                                onStart: controller.startDestination, onStop: controller.stopDestination,
                                onRetry: controller.retryDestination)
                .settingsPage("Live Controls")
        case .publishing:
            publishingPage.settingsPage("Publishing")
        case .resilience:
            DesktopResilienceView(coordinator: controller.resilience)
                .settingsPage("Resilience and Failover")
        case .preflight:
            StreamPreflightView()
                .settingsPage("Preflight and Rehearsal")
        }
    }

    private var optionsPage: some View {
        SettingsForm {
            Section {
                if providerAccounts != nil {
                    SettingsLink("Accounts and Events",
                                 subtitle: "Sign in to a service, choose its channel and manage its events.",
                                 systemImage: "person.crop.circle.fill", tint: .blue, value: Page.accounts)
                }
                if !session.saved.isEmpty {
                    SettingsLink("Live Controls",
                                 subtitle: "Start, disconnect and end each destination during a show.",
                                 systemImage: "antenna.radiowaves.left.and.right", tint: .red, value: Page.live)
                }
                SettingsLink("Publishing",
                             subtitle: "Encoder sharing, bandwidth estimates and what happens when a source fails.",
                             systemImage: "gearshape.2.fill", tint: .gray, value: Page.publishing)
            }
        }
    }

    private var accountsPage: some View {
        SettingsForm {
            SettingsSection("Services",
                            footer: "Stream keeps one account for each service on this Mac. Facebook Pages and LinkedIn Live are set up by hand, with the server URL and key your account issues.") {
                if let providerAccounts {
                    AccountLinks(accounts: providerAccounts)
                } else {
                    SettingsEmptyRow("Accounts aren’t available in this window.")
                }
            }
        }
    }

    /// One row per service, with whether its account is connected.
    private struct AccountLinks: View {
        @ObservedObject var accounts: ProviderAccountSession

        var body: some View {
            ForEach(ManagedProvider.allCases) { provider in
                SettingsLink(provider.name, detail: detail(provider), value: Page.account(provider)) {
                    icon(provider)
                }
            }
        }

        private func detail(_ provider: ManagedProvider) -> String {
            switch provider {
            case .youtube, .twitch, .restream:
                return accounts.snapshot(provider).hasCredential ? "Connected" : "Not Connected"
            case .facebookPages, .linkedinLive:
                return "Manual Setup"
            }
        }

        @ViewBuilder private func icon(_ provider: ManagedProvider) -> some View {
            switch provider {
            case .youtube, .twitch, .restream:
                SettingsBrandIcon(service: provider.name)
            case .facebookPages:
                SettingsIconTile(systemImage: "person.2.fill", tint: .blue)
            case .linkedinLive:
                SettingsIconTile(systemImage: "briefcase.fill", tint: .indigo)
            }
        }
    }

    private var publishingPage: some View {
        let plan = controller.outputEncodingPlan(program: programProfile)
        return SettingsForm {
            SettingsSection("Estimate",
                            footer: "For the destinations that are applied and turned on. The upload speed allows for overhead and headroom. Encoders in use counts the ones running or finishing now.") {
                SettingsValueRow("Encoders Needed", value: "\(plan.encoderSessions)", monospacedDigits: true)
                SettingsValueRow("Total Bitrate",
                                 value: String(format: "%.1f Mbps", Double(plan.aggregateBitrate) / 1_000_000),
                                 monospacedDigits: true)
                SettingsValueRow("Upload Speed to Allow",
                                 value: String(format: "%.1f Mbps", plan.requiredUplinkMbps),
                                 monospacedDigits: true)
                SettingsValueRow("Encoders in Use",
                                 value: "\(controller.destinationOutputs.encoderSessionCount)",
                                 monospacedDigits: true)
                ForEach(plan.issues, id: \.self) { issue in
                    SettingsNotice(issue)
                }
            }
            SettingsSection("Encoder Sharing", footer: sharingFooter) {
                Toggle(isOn: $session.sharesFixedH264AAC) {
                    SettingsRowLabel(title: "Share Encoders Between Destinations",
                                     subtitle: "For destinations that send the same fixed H.264 and AAC settings.")
                }
                .disabled(controller.outputSessionActive)
            }
            SettingsSection("Measured Limits",
                            footer: "Stream flags a problem when your destinations need more than these. Enter 0 for a value you haven’t measured. The upload test in Preflight and Rehearsal fills in the upload speed.") {
                TextField("Upload Speed (Mbps)", value: $session.measuredUplinkMbps, format: .number,
                          prompt: Text("Unknown"))
                    .multilineTextAlignment(.trailing)
                    .accessibilityLabel("Measured uplink (Mbps)")
                TextField("Tested Encoder Budget", value: $session.measuredSessionLimit, format: .number,
                          prompt: Text("Unknown"))
                    .multilineTextAlignment(.trailing)
            }
            Section {
                SettingsLink("Resilience and Failover",
                             subtitle: "What Program shows when a source fails, and what happens on sleep and screen lock.",
                             systemImage: "lifepreserver.fill", tint: .orange, value: Page.resilience)
            }
        }
    }

    private var sharingFooter: String {
        var sentences = session.sharesFixedH264AAC
            ? ["Matching RTMP, RTMPS and SRT destinations reuse one encoder’s output. Adaptive and thermal changes for one destination can’t lower the shared profile. A slow or reconnecting destination drops its own queued media and resumes at a keyframe."]
            : ["Each destination has its own encoder, so each can adapt on its own. Sharing is off unless you turn it on."]
        sentences.append("WHIP, other codecs and settings that sharing doesn’t support keep separate encoders, and recording always has its own. Changing one destination starts a separate profile when needed.")
        if controller.outputSessionActive {
            sentences.append("An output is running, so this can’t be changed until it stops.")
        }
        return sentences.joined(separator: " ")
    }

    // MARK: - A destination's page

    @ViewBuilder
    private func editPage(_ id: UUID) -> some View {
        if let destination = session.draft.first(where: { $0.id == id }) {
            SettingsForm {
                identitySection(destination)
                connectionSection(destination)
                if let binding = destination.providerBinding {
                    routingSection(destination, binding)
                }
                videoSection(destination)
                encodingSection(destination)
                ingestLimitsSection(destination)
                problemSections(destination)
                if let template = destination.providerTemplate {
                    guideSection(destination, template)
                }
                actionsSection(destination)
                pendingChanges
            }
            .settingsPage(destination.name.isEmpty ? destination.transport.displayName : destination.name)
        } else {
            SettingsForm {
                Section {
                    SettingsEmptyRow("This destination is no longer in your list.")
                }
            }
            .settingsPage("Destination")
        }
    }

    private func identitySection(_ destination: StreamDestination) -> some View {
        Section {
            TextField("Name", text: field(destination, \.name))
            Toggle("Include in Go Live", isOn: field(destination, \.isEnabled))
        }
    }

    private func connectionSection(_ destination: StreamDestination) -> some View {
        let id = destination.id
        return SettingsSection("Connection", footer: connectionFooter(destination)) {
            Picker("Protocol", selection: field(destination, \.transport)) {
                ForEach(StreamProtocol.allCases, id: \.self) { transport in
                    Text(transport.displayName).tag(transport)
                }
            }
            TextField("Server URL", text: secret(id, \.endpoint),
                      prompt: Text(destination.transport.urlPlaceholder))
                .autocorrectionDisabled()
            if destination.transport.requiresKey {
                SecureField("Stream Key", text: secret(id, \.streamKey))
                    .autocorrectionDisabled()
            }
            if destination.transport == .srt {
                TextField("Stream ID", text: secret(id, \.srtStreamID), prompt: Text("Optional"))
                    .autocorrectionDisabled()
                SecureField("Passphrase", text: secret(id, \.srtPassphrase), prompt: Text("Optional"))
                    .autocorrectionDisabled()
            }
        }
    }

    private func connectionFooter(_ destination: StreamDestination) -> String {
        let keychain = "The server URL and key are stored in this Mac’s Keychain when you apply, not in the project."
        guard destination.transport == .srt else { return keychain }
        return "SRT connects in caller mode. Include the host and port in the URL. A passphrase must be 10 to 79 bytes. " + keychain
    }

    private func routingSection(_ destination: StreamDestination,
                                _ binding: ProviderDestinationBinding) -> some View {
        SettingsSection("Linked Account",
                        footer: "Stream uses this link to check the event at \(binding.provider.name) and to end it there. Unlinking keeps the destination and its connection details.") {
            SettingsValueRow("Service", value: binding.provider.name)
            LabeledContent("Channel ID") { identifier(binding.channelID) }
            if let eventID = binding.eventID {
                LabeledContent("Event ID") { identifier(eventID) }
            }
            LabeledContent("Account Link") {
                Button("Unlink") { update(destination.id) { $0.providerBinding = nil } }
                    .accessibilityLabel("Unlink Provider Routing")
            }
        }
    }

    /// An ID the user may need to copy.
    private func identifier(_ value: String) -> some View {
        Text(value)
            .font(.callout.monospaced())
            .foregroundStyle(.studioSecondary)
            .multilineTextAlignment(.trailing)
            .textSelection(.enabled)
    }

    private func videoSection(_ destination: StreamDestination) -> some View {
        SettingsSection("Video",
                        footer: destination.followsProgramProfile
                            ? "This destination is sent at the size and frame rate of the canvas you choose."
                            : "This destination is scaled to its own size and frame rate.") {
            Picker("Canvas", selection: Binding(
                get: { current(destination).canvas ?? .program },
                set: { value in update(destination.id) { $0.canvas = value } })) {
                Text("Program").tag(OutputCanvas.program)
                Text("Secondary Canvas").tag(OutputCanvas.secondary)
            }
            Toggle("Use the Canvas’s Size and Frame Rate", isOn: field(destination, \.followsProgramProfile))
            if !destination.followsProgramProfile {
                sizePicker(destination)
                customSizeRow(destination)
                Picker("Frame Rate", selection: profileValue(destination, \.frameRate)) {
                    ForEach(OutputCapabilities.supportedFrameRates, id: \.self) { fps in
                        Text("\(fps) fps").tag(fps)
                    }
                }
            }
        }
    }

    private func sizePicker(_ destination: StreamDestination) -> some View {
        Picker("Size", selection: Binding(
            get: { CanvasPreset(matching: current(destination).outputProfile) },
            set: { preset in
                if let size = preset.size {
                    update(destination.id) {
                        $0.outputProfile = $0.outputProfile.with(canvasWidth: size.width, canvasHeight: size.height)
                    }
                }
            })) {
            ForEach(CanvasPreset.allCases.filter { $0 != .custom }, id: \.self) { preset in
                Text(preset.displayName).tag(preset)
            }
            if CanvasPreset(matching: destination.outputProfile) == .custom {
                Text("Custom").tag(CanvasPreset.custom)
            }
        }
        .accessibilityLabel("Output canvas")
    }

    private func customSizeRow(_ destination: StreamDestination) -> some View {
        LabeledContent {
            HStack(spacing: 6) {
                TextField("Width", value: profileValue(destination, \.canvasWidth), format: .number)
                    .labelsHidden()
                    .frame(width: 72)
                    .accessibilityLabel("Width in pixels")
                Text("×")
                    .foregroundStyle(.studioSecondary)
                    .accessibilityHidden(true)
                TextField("Height", value: profileValue(destination, \.canvasHeight), format: .number)
                    .labelsHidden()
                    .frame(width: 72)
                    .accessibilityLabel("Height in pixels")
            }
            .multilineTextAlignment(.trailing)
        } label: {
            SettingsRowLabel(title: "Custom Size", subtitle: "In pixels. Use even numbers.")
        }
    }

    @ViewBuilder
    private func encodingSection(_ destination: StreamDestination) -> some View {
        let reservesOwnEncoder = session.sharesFixedH264AAC
            && !DestinationEncoderKey(destination: destination, program: layoutProfile(for: destination))
                .supportsFixedH264AAC(on: destination.transport, sourceFrameRate: controller.activeProfile.frameRate)
        SettingsSection("Encoding") {
            Picker("Video Codec", selection: field(destination, \.videoCodec)) {
                ForEach(VideoCodec.allCases, id: \.self) { codec in
                    Text(codec.displayName).tag(codec)
                }
            }
            TextField("Video Bitrate (bps)", value: field(destination, \.videoBitrate), format: .number)
                .multilineTextAlignment(.trailing)
            TextField("Audio Bitrate (bps)", value: field(destination, \.audioBitrate), format: .number)
                .multilineTextAlignment(.trailing)
            TextField("Keyframe Interval (seconds)", value: Binding(
                get: { current(destination).keyframeSeconds ?? 2 },
                set: { value in update(destination.id) { $0.keyframeSeconds = value } }), format: .number)
                .multilineTextAlignment(.trailing)
            if let notice = destination.codecNotice {
                SettingsNotice(notice)
            }
            if reservesOwnEncoder {
                SettingsNotice("With encoder sharing on, this destination still needs its own encoder. Sharing works for RTMP, RTMPS and SRT with H.264, even dimensions up to 4096, 1 to 60 fps up to the canvas frame rate, AAC from 32 to 320 kbps, and whole-second keyframes from 1 to 10 seconds.",
                               kind: .info)
            }
        }
    }

    @ViewBuilder
    private func ingestLimitsSection(_ destination: StreamDestination) -> some View {
        let limits = destination.effectiveIngestLimits
        SettingsSection("Ingest Limits",
                        footer: destination.ingestLimits == nil
                            ? "Without an override, this destination is limited to \(limits.maxWidth)×\(limits.maxHeight) at up to \(limits.maxFrameRate) fps."
                            : "Before this destination goes live, its size, frame rate, codec, keyframe interval and audio bitrate are checked against these limits.") {
            Toggle("Override Ingest Limits", isOn: Binding(
                get: { current(destination).ingestLimits != nil },
                set: { enabled in
                    update(destination.id) { draft in
                        var limits = draft.effectiveIngestLimits
                        limits.source = .customOverride
                        draft.ingestLimits = enabled ? limits : nil
                    }
                }))
            if destination.ingestLimits != nil {
                Picker("Evidence", selection: limitValue(destination, \.source)) {
                    Text("Custom Override").tag(DestinationIngestLimits.Source.customOverride)
                    Text("Validated Against Ingest").tag(DestinationIngestLimits.Source.validatedIngest)
                }
                limitFields(destination)
                Toggle("Accepts HEVC", isOn: Binding(
                    get: { current(destination).ingestLimits?.codecs.contains(.hevc) ?? false },
                    set: { enabled in
                        update(destination.id) { $0.ingestLimits?.codecs = enabled ? [.h264, .hevc] : [.h264] }
                    }))
                    .accessibilityLabel("Ingest accepts HEVC")
            }
        }
    }

    @ViewBuilder
    private func limitFields(_ destination: StreamDestination) -> some View {
        TextField("Maximum Width", value: limitValue(destination, \.maxWidth), format: .number)
            .multilineTextAlignment(.trailing)
            .accessibilityLabel("Ingest maximum width")
        TextField("Maximum Height", value: limitValue(destination, \.maxHeight), format: .number)
            .multilineTextAlignment(.trailing)
            .accessibilityLabel("Ingest maximum height")
        TextField("Maximum Frame Rate (fps)", value: limitValue(destination, \.maxFrameRate), format: .number)
            .multilineTextAlignment(.trailing)
            .accessibilityLabel("Ingest maximum fps")
        TextField("Maximum Keyframe Interval (seconds)", value: limitValue(destination, \.maxKeyframeSeconds),
                  format: .number)
            .multilineTextAlignment(.trailing)
            .accessibilityLabel("Ingest maximum keyframe seconds")
        TextField("Maximum Audio Bitrate (bps)", value: limitValue(destination, \.maxAudioBitrate), format: .number)
            .multilineTextAlignment(.trailing)
            .accessibilityLabel("Ingest maximum audio bps")
    }

    /// What stops the destination from being applied, then what stops it from
    /// going live. They sit below every field so a message that comes and
    /// goes never moves the field being typed in.
    @ViewBuilder
    private func problemSections(_ destination: StreamDestination) -> some View {
        let credentials = session.credentials[destination.id] ?? .init()
        let errors = DestinationValidator.errors(destination, credentials: credentials)
        let startErrors = DestinationValidator.startErrors(destination, credentials: credentials,
                                                           program: layoutProfile(for: destination))
            .filter { !errors.contains($0) }
        if !errors.isEmpty {
            SettingsSection("Fix Before You Apply") {
                ForEach(errors, id: \.self) { error in
                    SettingsNotice(error, kind: .error)
                }
            }
        }
        if !startErrors.isEmpty {
            SettingsSection("Fix Before You Go Live") {
                ForEach(startErrors, id: \.self) { error in
                    SettingsNotice(error)
                }
            }
        }
    }

    private func guideSection(_ destination: StreamDestination,
                              _ template: DestinationProviderTemplate) -> some View {
        SettingsSection("Setup Guide",
                        footer: (template.isRelay ? "This destination sends to a relay. " : "This destination sends straight to the service. ")
                            + "Comments, viewer counts and the remote event’s state aren’t available in Stream for it. "
                            + DestinationProviderGuidance.reviewNote(for: template)) {
            SettingsValueRow("Guide", value: template.name)
            DestinationProviderGuidance(template: template, transport: destination.transport)
            LabeledContent {
                Button("Remove Guide") { update(destination.id) { $0.providerTemplateID = nil } }
                    .accessibilityLabel("Use as Custom Destination")
            } label: {
                SettingsRowLabel(title: "Use as Custom Destination",
                                 subtitle: "Removes this guide. The destination keeps its credentials and output settings.")
            }
            .help("Remove the guidance identity while retaining this destination's ID, credentials and output settings.")
        }
    }

    private func actionsSection(_ destination: StreamDestination) -> some View {
        let id = destination.id
        let name = destination.name.isEmpty ? destination.transport.displayName : destination.name
        return Section {
            LabeledContent {
                Button("Duplicate") { session.duplicate(id) }
                    .accessibilityLabel("Duplicate Destination")
            } label: {
                SettingsRowLabel(title: "Duplicate Destination",
                                 subtitle: "Adds a copy to your list, turned off.")
            }
            LabeledContent {
                Button("Remove", role: .destructive) {
                    session.remove(id)
                    if !path.isEmpty { path.removeLast() }
                }
                .accessibilityLabel("Delete \(name)")
                .help("Delete destination")
            } label: {
                SettingsRowLabel(title: "Remove Destination",
                                 subtitle: "Takes it out of your list. Nothing is deleted until you apply.")
            }
        }
    }

    // MARK: - Draft bindings

    // Every binding finds its destination by ID each time it is read or
    // written, so a page stays valid when the list changes under it (a
    // destination removed or the draft reverted while its page is open).

    private func current(_ destination: StreamDestination) -> StreamDestination {
        session.draft.first(where: { $0.id == destination.id }) ?? destination
    }

    private func update(_ id: UUID, _ change: (inout StreamDestination) -> Void) {
        guard let index = session.draft.firstIndex(where: { $0.id == id }) else { return }
        change(&session.draft[index])
    }

    private func field<Value>(_ destination: StreamDestination,
                              _ keyPath: WritableKeyPath<StreamDestination, Value>) -> Binding<Value> {
        Binding(get: { current(destination)[keyPath: keyPath] },
                set: { value in update(destination.id) { $0[keyPath: keyPath] = value } })
    }

    private func limitValue<Value>(_ destination: StreamDestination,
                                   _ path: WritableKeyPath<DestinationIngestLimits, Value>) -> Binding<Value> {
        Binding(get: { (current(destination).ingestLimits ?? .init())[keyPath: path] },
                set: { value in
                    update(destination.id) { draft in
                        var limits = draft.ingestLimits ?? .init()
                        limits[keyPath: path] = value
                        draft.ingestLimits = limits
                    }
                })
    }

    private func secret(_ id: UUID, _ path: WritableKeyPath<DestinationCredentials, String>) -> Binding<String> {
        Binding(get: { (session.credentials[id] ?? .init())[keyPath: path] },
                set: { value in
                    var credentials = session.credentials[id] ?? .init()
                    credentials[keyPath: path] = value
                    session.credentials[id] = credentials
                })
    }

    private func profileValue(_ destination: StreamDestination, _ path: KeyPath<OutputProfile, Int>) -> Binding<Int> {
        Binding(get: { current(destination).outputProfile[keyPath: path] },
                set: { value in
                    update(destination.id) { draft in
                        let profile = draft.outputProfile
                        if path == \OutputProfile.canvasWidth { draft.outputProfile = profile.with(canvasWidth: value) }
                        else if path == \OutputProfile.canvasHeight { draft.outputProfile = profile.with(canvasHeight: value) }
                        else { draft.outputProfile = profile.with(frameRate: value) }
                    }
                })
    }
}

/// One destination in the list: its service, its name and state, the switch
/// that includes it in Go Live, and the way into its page.
private struct DestinationListRow: View {
    let destination: StreamDestination
    /// The service whose mark the row shows; nil for a custom address.
    let service: String?
    /// What to say about the destination while it isn't sending.
    let idleStatus: String
    @ObservedObject var outputs: DestinationOutputController
    @Binding var isEnabled: Bool
    let open: () -> Void
    let remove: () -> Void

    private var name: String {
        destination.name.isEmpty ? destination.transport.displayName : destination.name
    }

    private var status: String {
        switch outputs.states[destination.id] ?? .idle {
        case .idle: return idleStatus
        case .connecting: return "Connecting…"
        case .live: return "Live."
        case .reconnecting: return "Reconnecting…"
        case .stopping: return "Stopping…"
        case .failed(let reason): return "Failed. \(reason)"
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: open) {
                HStack(spacing: 10) {
                    if let service {
                        SettingsBrandIcon(service: service)
                    } else {
                        SettingsIconTile(systemImage: "link", tint: .blue)
                    }
                    SettingsRowLabel(title: name, subtitle: status)
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Toggle("Include \(name) in Go Live", isOn: $isEnabled)
                .toggleStyle(.switch)
                .labelsHidden()
                .help("Include in Go Live")
            Button(action: open) {
                // The disclosure mark of a row that pushes a page, as drawn
                // by `SettingsDrillInRow`.
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Configure \(name)")
            .help("Configure \(name)")
        }
        .contextMenu {
            Button("Remove", role: .destructive, action: remove)
                .accessibilityLabel("Delete \(name)")
        }
    }
}

/// Destinations › Live Controls: every applied destination with its own
/// start and disconnect, then the controls that end the show.
private struct DestinationLivePage: View {
    @ObservedObject var outputs: DestinationOutputController
    var destinations: [StreamDestination]
    let ending: StudioEndingCoordinator
    var onStart: (UUID) -> Void
    var onStop: (UUID) -> Void
    var onRetry: (UUID) -> Void
    @Environment(\.providerAccounts) private var providerAccounts
    @State private var diagnostics: [DestinationDiagnosticSnapshot] = []

    var body: some View {
        StudioEndingControls(coordinator: ending) {
            SettingsSection("Destinations",
                            footer: "Disconnecting stops sending from this Mac to that destination. It doesn’t end the event at the service, and local recording continues.") {
                SettingsValueRow("Sending Now", value: summary)
                if destinations.isEmpty {
                    SettingsEmptyRow("No destinations have been applied.")
                }
                ForEach(destinations) { destination in
                    destinationRows(destination)
                }
            }
        }
        .task {
            while !Task.isCancelled {
                diagnostics = await outputs.diagnosticsSnapshot()
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    private var summary: String {
        let counts = "\(outputs.liveCount) live, \(outputs.activeCount) active"
        return outputs.partialSuccess ? counts + " · Partial success" : counts
    }

    @ViewBuilder
    private func destinationRows(_ destination: StreamDestination) -> some View {
        let state = outputs.states[destination.id] ?? .idle
        LabeledContent {
            if state.canStart {
                let verb = state == .idle ? "Start" : "Retry"
                Button(verb) {
                    if state == .idle { onStart(destination.id) } else { onRetry(destination.id) }
                }
                .accessibilityLabel("\(verb) \(destination.name)")
            } else {
                Button("Disconnect") { onStop(destination.id) }
                    .disabled(state == .stopping)
                    .accessibilityLabel("Disconnect \(destination.name)")
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(destination.name)
                    .lineLimit(1)
                stateLine(state)
                if let diagnostic = diagnostics.first(where: { $0.id == destination.id.uuidString }) {
                    HStack(spacing: 6) {
                        Text(diagnostic.bitrate.map { "\($0 / 1000) kbps" } ?? "Bitrate unavailable")
                        if let start = diagnostic.startedAt {
                            Text(start, style: .timer)
                        }
                    }
                    .monospacedDigit()
                    .studioTextStyle(.callout)
                    .foregroundStyle(.studioSecondary)
                }
                if let template = destination.providerTemplate {
                    Text(template.isRelay
                         ? "This is the connection to the relay. The broadcasts it feeds aren’t shown here."
                         : "This is the connection only. Check the event at the service.")
                        .studioTextStyle(.callout)
                        .foregroundStyle(.studioSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        if case .failed(let reason) = state {
            SettingsNotice(reason)
                .padding(.leading, 16)
        }
        if let binding = destination.providerBinding, let providerAccounts {
            ProviderBroadcastStatus(accounts: providerAccounts, binding: binding)
                .padding(.leading, 16)
        }
    }

    /// The destination's state, with a green mark only while it is live.
    private func stateLine(_ state: StreamSessionState) -> some View {
        HStack(spacing: 5) {
            if state.isLive {
                Image(systemName: "circle.fill")
                    .imageScale(.small)
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)
            }
            Text(label(state))
        }
        .studioTextStyle(.callout)
        .foregroundStyle(.studioSecondary)
    }

    private func label(_ state: StreamSessionState) -> String {
        switch state {
        case .idle: return "Idle"
        case .connecting: return "Connecting"
        case .live: return "Live"
        case .reconnecting: return "Reconnecting"
        case .stopping: return "Stopping"
        case .failed: return "Failed"
        }
    }
}
