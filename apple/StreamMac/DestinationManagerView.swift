import SwiftUI
import StreamCore

/// The same native editor appears in the inspector and embedded settings pane.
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
        ScrollView { destinationList }
            .navigationDestination(for: Page.self) { page in
                ScrollView {
                    pageContent(page)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(20)
                }
                .navigationBarBackButtonHidden()
            }
    }

    private var destinationList: some View {
        VStack(alignment: .leading, spacing: 18) {
            if !session.draft.isEmpty {
                Text("Your destinations").font(.headline)
                VStack(spacing: 0) {
                    ForEach(session.draft) { destination in
                        if destination.id != session.draft.first?.id { Divider() }
                        destinationRow(destination)
                    }
                }
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            }
            if let error = session.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            if session.isDirty {
                HStack {
                    Button("Revert Changes") { session.revert() }
                    Spacer()
                    Button("Apply Destinations") { session.apply() }
                        .disabled(!session.canApply)
                        .modifier(StudioGlassButtonStyle(prominent: true))
                }
            }
            if !session.draft.isEmpty { Divider() }
            Text("Add a destination").font(.title3.weight(.semibold))
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                ForEach(StreamingPreset.allCases) { preset in
                    Button {
                        path.append(Page.preset(preset))
                    } label: {
                        HStack(spacing: 10) {
                            preset.icon
                            Text(preset.rawValue).font(.headline)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                        }
                        .padding(12)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Set up \(preset.rawValue)")
                }
            }
            Menu("More services and protocols") {
                ForEach(DestinationProviderTemplate.allCases) { template in
                    Button(template.name) { path.append(Page.guide(template)) }
                }
                Divider()
                ForEach(StreamProtocol.allCases, id: \.self) { transport in
                    Button("Custom \(transport.displayName)") { session.create(transport); openSelectedDraft() }
                }
            }.fixedSize()

            Divider()
            pageLink("More destination options", .options)
            pageLink("Preflight and Local Rehearsal", .preflight)
        }
        .padding(16)
    }

    private func pageLink(_ title: String, _ page: Page) -> some View {
        Button { path.append(page) } label: {
            HStack {
                Text(title)
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func openSelectedDraft() {
        if let id = session.selectedID { path.append(Page.edit(id)) }
    }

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
        case .edit(let id):
            if let index = session.draft.firstIndex(where: { $0.id == id }) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(session.draft[index].name).font(.title3.bold())
                    editor(index, id: id)
                }
            }
        case .options:
            VStack(alignment: .leading, spacing: 20) {
                Text("More destination options").font(.title3.bold())
                if providerAccounts != nil { pageLink("Connected accounts and events", .accounts) }
                if !session.saved.isEmpty { pageLink("Live destination controls", .live) }
                pageLink("Advanced publishing settings", .publishing)
            }
        case .accounts:
            VStack(alignment: .leading, spacing: 12) {
                Text("Provider accounts").font(.headline)
                ForEach(ManagedProvider.allCases) { provider in
                    SettingsDrillInRow(provider.name) { path.append(Page.account(provider)) }
                    Divider()
                }
            }
        case .account(let provider):
            if let providerAccounts {
                ProviderAccountsView(accounts: providerAccounts, destinations: session,
                                     provider: provider, navigationPath: $path)
            }
        case .live:
            VStack(alignment: .leading, spacing: 12) {
                DestinationStatusRows(outputs: controller.destinationOutputs, destinations: session.saved,
                                      onStart: controller.startDestination, onStop: controller.stopDestination,
                                      onRetry: controller.retryDestination)
                StudioEndingControls(coordinator: controller.ending)
            }
        case .publishing:
            VStack(alignment: .leading, spacing: 16) {
                Text("Advanced publishing settings").font(.title3.bold())
                resourceEstimate
                pageLink("Session Resilience and Source Failover", .resilience)
            }
        case .resilience: DesktopResilienceView(coordinator: controller.resilience)
        case .preflight: StreamPreflightView()
        }
    }

    private func destinationRow(_ destination: StreamDestination) -> some View {
        let id = destination.id
        let name = destination.name.isEmpty ? destination.transport.displayName : destination.name
        let openDestination = {
            session.selectedID = id
            path.append(Page.edit(id))
        }
        return HStack(spacing: 12) {
            Button(action: openDestination) {
                Text(name).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Toggle("Include \(name) in Go Live", isOn: Binding(
                get: { session.draft.first(where: { $0.id == id })?.isEnabled ?? false },
                set: { enabled in
                    if let index = session.draft.firstIndex(where: { $0.id == id }) {
                        session.draft[index].isEnabled = enabled
                    }
                }))
                .toggleStyle(.switch).labelsHidden().controlSize(.small)
                .help("Include in Go Live")
            Button(role: .destructive) {
                session.remove(id)
            } label: {
                Label("Delete \(name)", systemImage: "trash")
            }
            .help("Delete destination")
            Button(action: openDestination) {
                Label("Configure \(name)", systemImage: "chevron.right")
            }
            .help("Configure \(name)")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(12)
    }

    @ViewBuilder
    private func editor(_ index: Int, id: UUID) -> some View {
        let canvasProfile = session.draft[index].canvas == .secondary ? controller.activeSecondaryProfile : programProfile
        TextField("Name", text: $session.draft[index].name)
        if let template = session.draft[index].providerTemplate {
            DisclosureGroup("Setup Guide: \(template.name)") {
                DestinationProviderGuidance(template: template, transport: session.draft[index].transport)
                Button("Use as Custom Destination") { session.draft[index].providerTemplateID = nil }
                    .help("Remove the guidance identity while retaining this destination's ID, credentials and output settings.")
            }
            Text("\(template.isRelay ? "Relay ingest only" : "Manual provider ingest") · Comments / viewer metrics / remote event state unavailable in Stream")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let binding = session.draft[index].providerBinding {
            Text("\(binding.provider.name) channel \(binding.channelID)\(binding.eventID.map { " · Event \($0)" } ?? "")")
                .font(.caption).textSelection(.enabled)
            Button("Unlink Provider Routing") { session.draft[index].providerBinding = nil }
        }
        Picker("Composed canvas", selection: Binding(get: { session.draft[index].canvas ?? .program },
            set: { session.draft[index].canvas = $0 })) {
            Text("Program").tag(OutputCanvas.program)
            Text("Secondary layout").tag(OutputCanvas.secondary)
        }
        Picker("Protocol", selection: $session.draft[index].transport) {
            ForEach(StreamProtocol.allCases, id: \.self) { transport in
                Text(transport.displayName).tag(transport)
            }
        }
        TextField("Endpoint URL", text: secret(id, \.endpoint),
                  prompt: Text(session.draft[index].transport.urlPlaceholder))
            .autocorrectionDisabled()
        if session.draft[index].transport.requiresKey {
            SecureField("Stream key", text: secret(id, \.streamKey)).autocorrectionDisabled()
        }
        if session.draft[index].transport == .srt {
            TextField("Stream ID (optional)", text: secret(id, \.srtStreamID)).autocorrectionDisabled()
            SecureField("Passphrase (optional)", text: secret(id, \.srtPassphrase)).autocorrectionDisabled()
            Text("SRT caller mode; provide a host and port. Passphrases require 10–79 bytes.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Text("Canvas: \(session.draft[index].canvas == .secondary ? "Secondary layout" : "Program")")
            .font(.caption).foregroundStyle(.secondary)
        Toggle("Use program output profile", isOn: $session.draft[index].followsProgramProfile)
        if !session.draft[index].followsProgramProfile {
            Picker("Output canvas", selection: Binding(
                get: { CanvasPreset(matching: session.draft[index].outputProfile) },
                set: { if let size = $0.size {
                    session.draft[index].outputProfile = session.draft[index].outputProfile.with(canvasWidth: size.width, canvasHeight: size.height)
                } })) {
                    ForEach(CanvasPreset.allCases.filter { $0 != .custom }, id: \.self) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
            HStack {
                TextField("Width", value: profileValue(index, \.canvasWidth), format: .number)
                Text("×")
                TextField("Height", value: profileValue(index, \.canvasHeight), format: .number)
            }
            Picker("Frame rate", selection: profileValue(index, \.frameRate)) {
                ForEach(OutputCapabilities.supportedFrameRates, id: \.self) { fps in Text("\(fps) fps").tag(fps) }
            }
        }
        Picker("Video codec", selection: $session.draft[index].videoCodec) {
            ForEach(VideoCodec.allCases, id: \.self) { codec in
                Text(codec.displayName).tag(codec)
            }
        }
        TextField("Video bitrate (bps)", value: $session.draft[index].videoBitrate, format: .number)
        TextField("Audio bitrate (bps)", value: $session.draft[index].audioBitrate, format: .number)
        TextField("Keyframe interval (seconds)", value: Binding(
            get: { session.draft[index].keyframeSeconds ?? 2 },
            set: { session.draft[index].keyframeSeconds = $0 }), format: .number)
        if session.sharesFixedH264AAC,
           !DestinationEncoderKey(destination: session.draft[index], program: canvasProfile).supportsFixedH264AAC(on: session.draft[index].transport, sourceFrameRate: controller.activeProfile.frameRate) {
            Label("This draft reserves a separate encoder in shared mode. Fixed sharing supports RTMP/RTMPS/SRT, H.264, even dimensions up to 4096, 1–60 fps up to the taken canvas rate, AAC 32–320 kbps and whole-second keyframes from 1–10 seconds.", systemImage: "info.circle")
                .font(.caption).foregroundStyle(.secondary)
        }
        Toggle("Override ingest limits", isOn: Binding(
            get: { session.draft[index].ingestLimits != nil },
            set: { enabled in
                var limits = session.draft[index].effectiveIngestLimits
                limits.source = .customOverride
                session.draft[index].ingestLimits = enabled ? limits : nil
            }))
        if session.draft[index].ingestLimits != nil {
            Picker("Evidence", selection: limitValue(index, \.source)) {
                Text("Custom override").tag(DestinationIngestLimits.Source.customOverride)
                Text("Validated against ingest").tag(DestinationIngestLimits.Source.validatedIngest)
            }
            TextField("Ingest maximum width", value: limitValue(index, \.maxWidth), format: .number)
            TextField("Ingest maximum height", value: limitValue(index, \.maxHeight), format: .number)
            TextField("Ingest maximum fps", value: limitValue(index, \.maxFrameRate), format: .number)
            TextField("Ingest maximum keyframe seconds", value: limitValue(index, \.maxKeyframeSeconds), format: .number)
            TextField("Ingest maximum audio bps", value: limitValue(index, \.maxAudioBitrate), format: .number)
            Toggle("Ingest accepts HEVC", isOn: Binding(
                get: { session.draft[index].ingestLimits?.codecs.contains(.hevc) ?? false },
                set: { enabled in session.draft[index].ingestLimits?.codecs = enabled ? [.h264, .hevc] : [.h264] }))
        } else {
            let limits = session.draft[index].effectiveIngestLimits
            Text("Default ingest limit is \(limits.maxWidth)×\(limits.maxHeight) at up to \(limits.maxFrameRate) fps.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let notice = session.draft[index].codecNotice {
            Label(notice, systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.orange)
        }
        ForEach(DestinationValidator.errors(session.draft[index], credentials: session.credentials[id] ?? .init()), id: \.self) { error in
            Text(error).font(.caption).foregroundStyle(.red)
        }
        ForEach(DestinationValidator.startErrors(session.draft[index],
                   credentials: session.credentials[id] ?? .init(), program: canvasProfile), id: \.self) { error in
            Text(error).font(.caption).foregroundStyle(.orange)
        }
        Button("Duplicate Destination") { session.duplicate(id) }
    }

    private var resourceEstimate: some View {
        let plan = controller.outputEncodingPlan(program: programProfile)
        return VStack(alignment: .leading, spacing: 5) {
            Text("Applied output estimate: \(plan.encoderSessions) encoder sessions, \(Double(plan.aggregateBitrate) / 1_000_000, specifier: "%.1f") Mbps payload; allow \(plan.requiredUplinkMbps, specifier: "%.1f") Mbps uplink.")
            Toggle("Share compatible H.264/AAC encoders (fixed profiles)", isOn: $session.sharesFixedH264AAC)
                .disabled(controller.outputSessionActive)
            Text(session.sharesFixedH264AAC
                ? "Compatible RTMP/RTMPS/SRT outputs reuse encoded media. Per-destination adaptive and thermal changes cannot reduce the shared profile. Slow or reconnecting destinations discard their own queued media and resume at a keyframe."
                : "Adaptive publishing uses a separate encoder per destination. Sharing is off by default.")
            Text("Actual active/finalizing publishing encoder owners: \(controller.destinationOutputs.encoderSessionCount). WHIP, other codecs and unsupported fixed settings remain separate; recording keeps its own encoder. Changing one target starts a separate profile when needed.")
            LabeledContent("Measured uplink (Mbps)") { TextField("Unknown", value: $session.measuredUplinkMbps, format: .number).frame(width: 90) }
            LabeledContent("Tested encoder budget") { TextField("Unknown", value: $session.measuredSessionLimit, format: .number).frame(width: 90) }
            ForEach(plan.issues, id: \.self) { Text($0).foregroundStyle(.orange) }
        }.font(.caption).foregroundStyle(.secondary)
    }

    private func limitValue<Value>(_ index: Int, _ path: WritableKeyPath<DestinationIngestLimits, Value>) -> Binding<Value> {
        Binding(get: { (session.draft[index].ingestLimits ?? .init())[keyPath: path] }, set: { value in
            var limits = session.draft[index].ingestLimits ?? .init()
            limits[keyPath: path] = value
            session.draft[index].ingestLimits = limits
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

    private func profileValue(_ index: Int, _ path: KeyPath<OutputProfile, Int>) -> Binding<Int> {
        Binding(get: { session.draft[index].outputProfile[keyPath: path] }, set: { value in
            let profile = session.draft[index].outputProfile
            if path == \OutputProfile.canvasWidth { session.draft[index].outputProfile = profile.with(canvasWidth: value) }
            else if path == \OutputProfile.canvasHeight { session.draft[index].outputProfile = profile.with(canvasHeight: value) }
            else { session.draft[index].outputProfile = profile.with(frameRate: value) }
        })
    }
}

private struct DestinationStatusRows: View {
    @ObservedObject var outputs: DestinationOutputController
    var destinations: [StreamDestination]
    var onStart: (UUID) -> Void
    var onStop: (UUID) -> Void
    var onRetry: (UUID) -> Void
    @Environment(\.providerAccounts) private var providerAccounts
    @State private var diagnostics: [DestinationDiagnosticSnapshot] = []
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(outputs.liveCount) live / \(outputs.activeCount) active\(outputs.partialSuccess ? " · Partial success" : "")")
                .font(.caption.weight(.semibold))
            ForEach(destinations) { destination in
                let state = outputs.states[destination.id] ?? .idle
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(destination.name).lineLimit(1)
                        Spacer()
                        Text(label(state)).font(.caption).foregroundStyle(state.isLive ? .green : .secondary)
                    }
                    if let diagnostic = diagnostics.first(where: { $0.id == destination.id.uuidString }) {
                        HStack {
                            Text(diagnostic.bitrate.map { "\($0 / 1000) kbps" } ?? "Bitrate unavailable")
                            if let start = diagnostic.startedAt { Text(start, style: .timer) }
                        }.font(.caption2).foregroundStyle(.secondary)
                    }
                    if let binding = destination.providerBinding, let providerAccounts {
                        ProviderBroadcastStatus(accounts: providerAccounts, binding: binding)
                    }
                    if let template = destination.providerTemplate {
                        Text(template.isRelay ? "Relay ingest state · downstream broadcasts unavailable" : "Ingest state · verify the event in the provider")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    HStack {
                        if state.canStart {
                            Button(state == .idle ? "Start" : "Retry") {
                                if state == .idle { onStart(destination.id) } else { onRetry(destination.id) }
                            }
                        } else {
                            Button("Disconnect Ingest") { onStop(destination.id) }.disabled(state == .stopping)
                        }
                        if case .failed(let reason) = state { Text(reason).font(.caption).foregroundStyle(.orange) }
                    }
                }
            }
            Text("Disconnect Ingest stops local delivery. Remote event completion is separate; local recording continues.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .task {
            while !Task.isCancelled {
                diagnostics = await outputs.diagnosticsSnapshot()
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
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
