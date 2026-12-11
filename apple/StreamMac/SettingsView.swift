import AppKit
import AVFoundation
import CoreGraphics
import SwiftUI
import StreamCore

/// The draft-backed groups of the studio settings page (W04, issue #67).
/// `StudioSettingsPage` owns the macOS-style shell (group list on the left,
/// the selected group on the right); this view renders ONE group's form and
/// edits the shared `SettingsSession` DRAFT — nothing persists or reaches the
/// pipeline until Apply, and Revert discards, so displayed values, saved
/// values, and the values `StreamController` is actually using can never
/// diverge silently.
///
/// Every group declares its live effect explicitly ("Applies immediately" /
/// "Applies on next session"): mic volume reaches a live publisher in place,
/// canvas/fps follow the W07 staged-profile rules, and bitrate/codec/input
/// edits are read at the next session start — staged while
/// `session.isOutputActive`. Malformed values show inline errors and block
/// Apply.
struct SettingsView: View {
    @ObservedObject var session: SettingsSession
    @EnvironmentObject private var controller: StreamController
    @EnvironmentObject private var workspace: StudioWorkspace
    @EnvironmentObject private var permissions: PermissionsManager
    /// Apply/Revert route through the W05 command layer like every studio action.
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher

    /// Shared Restream chat controller (owned by the shell) so credentials
    /// entered here light up the chat sidebar.
    let chat: RestreamChat
    /// The one settings group this form shows.
    @Binding var navigationPath: NavigationPath
    private enum CommentPage: Hashable { case restream, presentation }
    let group: SettingsGroup
    /// General group: restores the default panel layout.
    var onResetLayout: () -> Void
    let localControl: StudioLocalControlServer?
    let adapters: StudioAdapterManager?
    let controllers: StudioControllerManager?

    /// The groups backed by this form. Each is one entry in the settings
    /// page's group list.
    enum SettingsGroup: Hashable {
        case general, video, capturePrivacy, audio, chat, controllers

        /// Groups whose edits wait in the draft for Apply; the others take
        /// effect as they are changed.
        var usesDraft: Bool {
            switch self {
            case .video, .capturePrivacy, .audio: true
            case .general, .chat, .controllers: false
            }
        }
    }

    init(session: SettingsSession,
         chat: RestreamChat,
         group: SettingsGroup,
         navigationPath: Binding<NavigationPath>,
         onResetLayout: @escaping () -> Void = {},
         localControl: StudioLocalControlServer? = nil,
         adapters: StudioAdapterManager? = nil,
         controllers: StudioControllerManager? = nil) {
        self.session = session
        self.chat = chat
        _navigationPath = navigationPath
        self.group = group
        self.onResetLayout = onResetLayout
        self.localControl = localControl
        self.adapters = adapters
        self.controllers = controllers
    }

    // MARK: - Chat credential fields

    /// Forces the credential fields to show even when a Restream app is already
    /// stored, so the user can replace it.

    // MARK: - Output profile state

    /// This Mac's hardware + destination gating (StreamCore's single auditable
    /// capability place). Disabled options show its reason strings.
    private let capabilities = OutputCapabilities.current

    /// The canvas preset list covers fixed sizes only; "Custom…" is a selection
    /// in its own right (it has no size to apply), so it needs this override —
    /// otherwise picking it would snap straight back to the matching preset.
    @State private var presetOverride: CanvasPreset?

    private var selectedPreset: CanvasPreset {
        presetOverride ?? CanvasPreset(matching: session.draft.outputProfile)
    }

    // MARK: - Application permission state

    // Permission status/request/repair is centralized in the shared
    // PermissionsManager (W06) — the same object the onboarding flow and the
    // just-in-time explainers use, so this section can never disagree with
    // them.

    var body: some View {
        VStack(spacing: 0) {
            Form {
                switch group {
                case .general: applicationSection
                case .video: videoSection
                case .capturePrivacy: capturePrivacySection
                case .audio: audioSection
                case .chat:
                    Section("Connected accounts") {
                        if let reader = workspace.runtime.chat.directChat {
                            CommentAccountConnections(manager: reader, path: $navigationPath)
                        }
                        SettingsDrillInRow("Restream", isConnected: chat.status == .connected) {
                            navigationPath.append(CommentPage.restream)
                        }
                    }
                    Section {
                        if let reader = workspace.runtime.chat.directChat {
                            CommentAccountTools(manager: reader)
                        }
                        SettingsDrillInRow("Comment Presentation") { navigationPath.append(CommentPage.presentation) }
                    }
                case .controllers: controllersSection
                }
            }
            .formStyle(.grouped)
            .navigationDestination(for: CommentAccountPage.self) { page in
                Group {
                    switch page {
                    case .account(let provider):
                        if let manager = workspace.runtime.chat.directChat {
                            Form {
                                CommentAccountDetail(provider: provider, manager: manager,
                                                     accounts: workspace.runtime.providerAccounts, path: $navigationPath)
                            }.formStyle(.grouped)
                        }
                    case .authorization(let provider):
                        ScrollView {
                            ProviderAccountsView(accounts: workspace.runtime.providerAccounts,
                                                 destinations: controller.destinations, chatProvider: provider,
                                                 navigationPath: $navigationPath).padding(20)
                        }
                    }
                }.navigationBarBackButtonHidden()
            }
            .navigationDestination(for: CommentPage.self) { page in
                Form {
                    switch page {
                    case .restream: chatSection
                    case .presentation: ChatPresentationSettings(coordinator: workspace.runtime.chat)
                    }
                }.formStyle(.grouped).navigationBarBackButtonHidden()
            }
            // The Apply bar appears only while edits are waiting, from any
            // group, and stays until they are applied or reverted. A
            // permanently disabled bar was one more piece on every page.
            if session.isDirty {
                Divider()
                actionBar
            }
        }
        .onAppear {
            controller.audio.refreshDevices()
            permissions.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
            // The user may have flipped a permission in System Settings.
            permissions.refresh()
        }
    }

    /// Persists + applies only when the draft is valid (W04: validate before
    /// applying; cancel/discard leaves the active state untouched).
    private var actionBar: some View {
        HStack(spacing: 12) {
            Label("Unsaved changes", systemImage: "circle.fill")
                .studioTextStyle(.caption)
                .foregroundStyle(.orange)
            Spacer()
            Button("Revert") { dispatcher.execute(.revertSettings) }
                .help("Discard every unapplied edit")
            Button("Apply") { dispatcher.execute(.applySettings) }
                .disabled(!session.canApply)
                .modifier(StudioGlassButtonStyle(prominent: true))
                .keyboardShortcut(.defaultAction)
                .help(session.blockingErrors.isEmpty
                      ? "Validate, save and apply the edited settings"
                      : session.blockingErrors.joined(separator: "\n"))
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
    }

    // MARK: - Live-effect indication

    /// How a settings group reaches the live pipeline (W04 acceptance: every
    /// group declares its live effect explicitly).
    private enum SettingEffect {
        /// Reaches the pipeline in place, even mid-stream (mic volume).
        case immediate
        /// Applies in place when idle; staged for the next session while an
        /// output owns the encode geometry (canvas/fps — the W07 model).
        case immediateOrStaged
        /// Read at session start; takes effect at the next Go Live / preview
        /// start (connection, bitrate, codec, input device, voice polish).
        case nextSession
    }

    private func effectBadge(_ effect: SettingEffect) -> some View {
        let (text, icon): (String, String)
        switch effect {
        case .immediate:
            (text, icon) = ("Applies immediately.", "bolt.fill")
        case .immediateOrStaged where session.isOutputActive:
            (text, icon) = ("Applies on next session — an output is active.",
                            "clock.badge.exclamationmark")
        case .immediateOrStaged:
            (text, icon) = ("Applies immediately.", "bolt.fill")
        case .nextSession where session.isOutputActive:
            (text, icon) = ("Applies on next session — an output is active.",
                            "clock.badge.exclamationmark")
        case .nextSession:
            (text, icon) = ("Applies at the next Go Live or preview start.",
                            "arrow.triangle.2.circlepath")
        }
        return Label(text, systemImage: icon)
    }

    // MARK: - Video

    /// Writes a new profile, keeping the legacy short-edge/fps fields the iOS
    /// app still reads in sync with the shared settings snapshot.
    private func setProfile(_ profile: OutputProfile) {
        session.draft.outputProfile = profile
        session.draft.videoQuality = min(profile.canvasWidth, profile.canvasHeight)
        session.draft.frameRate = profile.frameRate
    }

    @ViewBuilder
    private var videoSection: some View {
        Section {
            Picker("Canvas", selection: Binding(
                get: { selectedPreset },
                set: { preset in
                    presetOverride = preset
                    if let size = preset.size {
                        setProfile(session.draft.outputProfile.with(canvasWidth: size.width,
                                                                    canvasHeight: size.height))
                    }
                }
            )) {
                ForEach(CanvasPreset.allCases, id: \.self) { preset in
                    if let size = preset.size {
                        let profile = OutputProfile(canvasWidth: size.width, canvasHeight: size.height,
                                                    frameRate: session.draft.outputProfile.frameRate)
                        Text(preset.displayName)
                            .tag(preset)
                            .disabled(capabilities.hardwareGateReason(for: profile) != nil)
                    } else {
                        Text(preset.displayName).tag(preset)
                    }
                }
            }

            if selectedPreset == .custom {
                HStack {
                    TextField("Width", value: Binding(
                        get: { session.draft.outputProfile.canvasWidth },
                        set: { setProfile(session.draft.outputProfile.with(canvasWidth: $0)) }
                    ), format: .number)
                    .frame(maxWidth: 90)
                    Text("×")
                        .foregroundStyle(.studioSecondary)
                    TextField("Height", value: Binding(
                        get: { session.draft.outputProfile.canvasHeight },
                        set: { setProfile(session.draft.outputProfile.with(canvasHeight: $0)) }
                    ), format: .number)
                    .frame(maxWidth: 90)
                    Text("px, even values only")
                        .studioTextStyle(.caption)
                        .foregroundStyle(.studioSecondary)
                }
            }

            Picker("Frame Rate", selection: Binding(
                get: { min(session.draft.outputProfile.frameRate,
                           capabilities.hardwareMaxFrameRate) },
                set: { setProfile(session.draft.outputProfile.with(frameRate: $0)) }
            )) {
                ForEach(OutputCapabilities.supportedFrameRates, id: \.self) { fps in
                    Text("\(fps) fps")
                        .tag(fps)
                        .disabled(fps > capabilities.hardwareMaxFrameRate)
                }
            }

            SettingsSliderRow(
                title: "Maximum Bitrate",
                value: Binding(get: { Double(session.draft.videoBitrate) },
                               set: { session.draft.videoBitrate = Int($0.rounded()) }),
                range: 1_000_000...12_000_000, step: 500_000,
                valueText: String(format: "%.1f Mbps", Double(session.draft.videoBitrate) / 1_000_000),
                accessibilityValue: String(format: "%.1f megabits per second", Double(session.draft.videoBitrate) / 1_000_000))

            Picker("Codec", selection: Binding(
                get: { session.draft.effectiveVideoCodec },
                set: { session.draft.videoCodec = $0 }
            )) {
                ForEach(session.draft.selectedProtocol.supportedVideoCodecs, id: \.self) { codec in
                    Text(codec.displayName).tag(codec)
                }
            }
        } footer: {
            Group {
                VStack(alignment: .leading, spacing: 6) {
                    effectBadge(.immediateOrStaged)
                    if let reason = capabilities.hardwareGateReason(for: session.draft.outputProfile) {
                        Label("The program profile exceeds this Mac's estimated limit: \(reason). It will be reduced when the next session starts.",
                              systemImage: "exclamationmark.triangle")
                    }
                    Text("The canvas is fixed by this profile — a camera or screen source changing size never resizes the program; sources are fit into the canvas. Bitrate is a maximum and drops automatically when the uplink is congested. H.264 is recommended for Restream — traditional RTMP ingests do not accept HEVC.")
                    if session.draft.effectiveVideoCodec == .hevc {
                        Label("HEVC saves roughly 40% bitrate, but needs a compatible ingest (SRT or enhanced-RTMP). Restream requires H.264.",
                              systemImage: "info.circle")
                    }
                }
            }
            .settingsSectionFooter()
        }
    }

    // MARK: - Capture privacy (C03, issue #78)

    /// The global privacy defaults every screen capture starts from. The
    /// per-source editor (Sources tab → Privacy…) can override cursor/audio
    /// and add exclusions; it can never REMOVE a default exclusion.
    @ViewBuilder
    private var capturePrivacySection: some View {
        Section {
            Toggle("Show Cursor in Captures", isOn: $session.draft.captureShowsCursor)
            Toggle("Include App Audio in Captures", isOn: $session.draft.captureIncludesAudio)
        }
        Section {
            ForEach(session.draft.captureExcludedBundleIDs, id: \.self) { bundleID in
                HStack {
                    Label {
                        Text(RunningAppList.name(for: bundleID))
                            .lineLimit(1)
                    } icon: {
                        Image(systemName: "eye.slash")
                    }
                    Spacer()
                    Button {
                        session.draft.captureExcludedBundleIDs.removeAll { $0 == bundleID }
                    } label: {
                        Image(systemName: "minus.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.studioSecondary)
                    .help("Stop excluding this app by default")
                }
            }
            Menu("Always Exclude an App…") {
                let candidates = RunningAppList.candidates(
                    excluding: Set(session.draft.captureExcludedBundleIDs))
                if candidates.isEmpty {
                    Text("No other running apps")
                } else {
                    ForEach(candidates, id: \.bundleID) { candidate in
                        Button(candidate.name) {
                            session.draft.captureExcludedBundleIDs.append(candidate.bundleID)
                        }
                    }
                }
            }
        } header: {
            Group {
                Text("Excluded Apps")
            }
            .settingsSectionHeader()
        } footer: {
            Group {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Applies to captures started after Apply.", systemImage: "arrow.triangle.2.circlepath")
                    Text("Defaults for every screen source; a source can override cursor/audio and add its own exclusions from the Sources tab. StreamMac's own windows are always excluded from pinned display captures, including sheets and windows opened later, so the studio never captures itself. Sources chosen through the system content picker are managed by macOS and can't carry app exclusions — pin the source from the Sources tab for full control.")
                }
            }
            .settingsSectionFooter()
        }
    }

    // MARK: - Audio

    @ViewBuilder
    private var audioSection: some View {
        Section {
            // "Device", not "Microphone": the section header already says it.
            Picker("Device", selection: Binding(
                get: { session.draft.preferredAudioInputUID ?? "" },
                set: { session.draft.preferredAudioInputUID = $0.isEmpty ? nil : $0 }
            )) {
                Text("System Default").tag("")
                ForEach(controller.audio.devices, id: \.uniqueID) { device in
                    Text(device.localizedName).tag(device.uniqueID)
                }
            }

            if let uid = session.draft.preferredAudioInputUID ?? AVCaptureDevice.default(for: .audio)?.uniqueID,
               let count = controller.audio.deviceChannelCounts[uid], count > 1 {
                audioChannelPicker(uid: uid, channelCount: count,
                                   selection: session.activeSettings.audioInputs.first { $0.deviceUID == uid }, primary: true)
            }

            SettingsMicrophoneMeter(controller: controller,
                                    deviceUID: session.draft.preferredAudioInputUID,
                                    auditionWhenIdle: true)

            let muted = session.draft.micVolume <= 0.0001
            SettingsSliderRow(
                title: "Mic Volume", accessibilityLabel: "Microphone volume",
                value: $session.draft.micVolume, range: 0...2, step: 0.05,
                valueText: muted ? "Muted" : "\(Int((session.draft.micVolume * 100).rounded()))%",
                accessibilityValue: muted ? "Muted" : StudioGainAccessibility.value(session.draft.micVolume))

            Toggle(isOn: $session.draft.voicePolishEnabled) {
                Text("Voice Polish")
                Text("Broadcast-style EQ, compression and limiting on the mic.")
            }
        } header: {
            Group {
                Text("Microphone")
            }
            .settingsSectionHeader()
        } footer: {
            Group {
                Text(session.isOutputActive
                     ? "Mic volume and Voice Polish apply immediately, even while live. An output is active, so a new microphone choice applies on the next session. Edit per-channel effects from each mixer strip's FX button."
                     : "Mic volume and Voice Polish apply immediately, even while live. A new microphone choice applies at the next Go Live or preview start. Edit per-channel effects from each mixer strip's FX button.")
            }
            .settingsSectionFooter()
        }

        additionalInputsBlock

        monitoringBlock

        echoHandlingBlock

        avSyncAndDuckingBlock
    }

    // MARK: - A07 headphone monitoring (issue #119)

    /// The monitor output plays the mixer's MONITOR bus (same routing as
    /// program, independent level, monitor-only solo for per-channel
    /// audition) through a chosen output device. Edits are live session
    /// state (like the mixer): they persist and apply immediately through
    /// the W05 dispatcher. A pinned device that unplugs falls back to the
    /// system default honestly and re-pins when it returns; a monitor
    /// device that is also an enabled input is flagged as a feedback risk.
    @ViewBuilder
    private var monitoringBlock: some View {
        Section {
        Toggle("Enable Monitoring", isOn: Binding(
            get: { session.activeSettings.monitoringEnabled },
            set: { dispatcher.execute(.setMonitoringEnabled($0)) }
        ))
        Picker("Monitor Output", selection: Binding(
            get: { session.activeSettings.monitorOutputDeviceUID ?? "" },
            set: { dispatcher.execute(.setMonitorOutputDevice(uid: $0.isEmpty ? nil : $0)) }
        )) {
            Text("System Default").tag("")
            ForEach(controller.monitorOutput.devices) { device in
                Text(device.name).tag(device.uid)
            }
        }
        .disabled(!session.activeSettings.monitoringEnabled)
        if controller.monitorOutput.isFallbackActive {
            Label("The selected output is disconnected — monitoring through the System Default until it returns.",
                  systemImage: "cable.connector.slash")
                .studioTextStyle(.caption)
                .foregroundStyle(.orange)
        }
        if let error = controller.monitorOutput.errorMessage {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .studioTextStyle(.caption)
                .foregroundStyle(.red)
        }
        if let riskUID = controller.monitorFeedbackRiskDeviceUID {
            let name = controller.audio.deviceNamesByUID[riskUID] ?? riskUID
            Label("Feedback risk: \"\(name)\" is both the monitor output and an enabled input — the monitor signal can loop into the program mix. Disable that input or pick another output.",
                  systemImage: "exclamationmark.triangle.fill")
                .studioTextStyle(.caption)
                .foregroundStyle(.orange)
        }
        } header: {
            Group {
                Text("Headphone Monitoring")
            }
            .settingsSectionHeader()
        } footer: {
            Group {
                Text("Heard while the studio pipeline is running (Preview, stream, or recording). The level is the mixer's Monitor fader; soloing a channel auditions it on the monitor output only.")
            }
            .settingsSectionFooter()
        }
    }

    // MARK: - A09 echo handling & feedback diagnostics (issue #121)

    /// Echo handling is honest about the platform: macOS has no built-in AEC
    /// usable from Stream's capture architecture (VoiceProcessingIO is
    /// deprecated and incompatible — see `EchoHandlingEvaluation`), so the
    /// modes are Off and a Voice Isolation PREFERENCE (the OS mic mode is
    /// user-controlled; Stream reports its live state and guides). Feedback
    /// diagnostics surface below with one-click routing repairs. Edits are
    /// live session state (like monitoring) through the W05 dispatcher.
    @ViewBuilder
    private var echoHandlingBlock: some View {
        Section {
        Picker("Echo Handling", selection: Binding(
            get: { session.activeSettings.echoHandlingMode },
            set: { dispatcher.execute(.setEchoHandlingMode($0)) }
        )) {
            ForEach(EchoHandlingMode.allCases, id: \.self) { mode in
                Text(mode.displayName).tag(mode)
            }
        }
        if session.activeSettings.echoHandlingMode == .voiceIsolation {
            switch controller.voiceIsolationActive {
            case .some(true):
                Label("Voice Isolation is active on the microphone. Stream applies no additional echo suppression on top.",
                      systemImage: "checkmark.shield.fill")
                    .studioTextStyle(.caption)
                    .foregroundStyle(.green)
            case .some(false):
                Label("Voice Isolation is not active — while the mic is in use, open Control Center → Mic Mode and choose Voice Isolation.",
                      systemImage: "exclamationmark.triangle.fill")
                    .studioTextStyle(.caption)
                    .foregroundStyle(.orange)
            case nil:
                Label("The Voice Isolation state is read once the mic is running.",
                      systemImage: "info.circle")
                    .studioTextStyle(.caption)
                    .foregroundStyle(.studioSecondary)
            }
        }
        ForEach(controller.feedbackDiagnostics.routeIssues) { issue in
            VStack(alignment: .leading, spacing: 4) {
                Label(issue.title, systemImage: "exclamationmark.triangle.fill")
                    .studioTextStyle(.caption, weight: .semibold)
                    .foregroundStyle(.orange)
                Text(issue.fix)
                    .studioTextStyle(.caption)
                    .foregroundStyle(.studioSecondary)
                Button(repairTitle(for: issue.repair)) {
                    repairFeedbackRoute(issue.repair)
                }
                .controlSize(.small)
            }
        }
        } header: {
            Group {
                Text("Echo & Feedback")
            }
            .settingsSectionHeader()
        } footer: {
            Group {
                // The channel/stereo limitations are displayed BEFORE the mode
                // takes effect (issue #121), and Stream never stacks a second
                // suppressor on top of the OS processing.
                Text(session.activeSettings.echoHandlingMode.limitationNote)
            }
            .settingsSectionFooter()
        }
    }

    private func repairTitle(for repair: FeedbackRouteIssue.Repair) -> String {
        switch repair {
        case .disableInput: return "Disable That Input"
        case .muteDefaultMic: return "Mute the Mic"
        case .disableMonitoring: return "Disable Monitoring"
        case .lowerMonitor: return "Lower the Monitor Level"
        }
    }

    /// The concrete routing repair (issue #121): one dispatch of an existing
    /// studio command — never a silent automatic change.
    private func repairFeedbackRoute(_ repair: FeedbackRouteIssue.Repair) {
        switch repair {
        case .disableInput(let uid):
            dispatcher.execute(.setAudioInputEnabled(uid, false))
        case .muteDefaultMic:
            dispatcher.execute(.setChannelMuted(.microphone(deviceUID: nil), true))
        case .disableMonitoring:
            dispatcher.execute(.setMonitoringEnabled(false))
        case .lowerMonitor:
            let current = session.activeSettings.mixer.busGains[AudioBus.monitor.rawValue] ?? 1
            dispatcher.execute(.setBusGain(.monitor, max(0, current / 2)))
        }
    }

    // MARK: - A05 additional inputs (issue #84)

    /// Every connected input device (minus the one the default microphone
    /// already uses) can be enabled as its OWN mix channel, and every
    /// enabled-but-unplugged device stays listed honestly with a relink
    /// path. Enable/mapping edits are live session state (like the mixer):
    /// they persist and apply immediately through the W05 dispatcher.
    @ViewBuilder
    private var additionalInputsBlock: some View {
        let configured = session.activeSettings.audioInputs
        let connected = controller.audio.devices
        let preferredUID = session.draft.preferredAudioInputUID
        let listed = connected.filter { $0.uniqueID != preferredUID }
        let missing = configured.filter { selection in
            selection.isEnabled
                && selection.deviceUID != preferredUID
                && !connected.contains(where: { $0.uniqueID == selection.deviceUID })
        }
        if !listed.isEmpty || !missing.isEmpty {
            Section {
                ForEach(listed, id: \.uniqueID) { device in
                    additionalInputRow(
                        device: device,
                        selection: configured.first(where: { $0.deviceUID == device.uniqueID }))
                }
                ForEach(missing, id: \.deviceUID) { selection in
                    missingInputRow(selection: selection)
                }
            } header: {
                Group {
                    Text("Additional Inputs")
                }
                .settingsSectionHeader()
            } footer: {
                Group {
                    Text("Each enabled input is its own mixer channel. Turning an input on or off and its channel mapping apply immediately.")
                }
                .settingsSectionFooter()
            }
        }
    }

    @ViewBuilder
    private func additionalInputRow(device: AVCaptureDevice,
                                    selection: AudioInputSelection?) -> some View {
        let uid = device.uniqueID
        let enabled = selection?.isEnabled ?? false
        VStack(alignment: .leading, spacing: 4) {
            Toggle(device.localizedName, isOn: Binding(
                get: { enabled },
                set: { dispatcher.execute(.setAudioInputEnabled(uid, $0)) }
            ))
            if enabled {
                SettingsMicrophoneMeter(controller: controller, deviceUID: uid, auditionWhenIdle: false)
                let channelCount = controller.audio.deviceChannelCounts[uid] ?? 1
                if channelCount > 1 {
                    // Audio-interface channel mapping: which hardware inputs
                    // feed this device's mix channel.
                    audioChannelPicker(uid: uid, channelCount: channelCount, selection: selection)
                }
                if let error = controller.audio.additionalInputErrors[uid] {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .studioTextStyle(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
    }

    private func audioChannelPicker(uid: String, channelCount: Int, selection: AudioInputSelection?, primary: Bool = false) -> some View {
        Picker("Channels", selection: Binding(
            get: { selection?.mapping ?? .all },
            set: { dispatcher.execute(.setAudioInputMapping(uid, $0)) }
        )) {
            Text(primary && channelCount > 2 ? "Default (Inputs 1 + 2)" : "All \(channelCount) Inputs").tag(AudioInputMapping.all)
            ForEach(0..<channelCount, id: \.self) { channel in
                Text("Input \(channel + 1) (mono)")
                    .tag(AudioInputMapping.mono(channel))
            }
            ForEach(0..<max(0, channelCount - 1), id: \.self) { left in
                Text("Inputs \(left + 1) + \(left + 2) (stereo)")
                    .tag(AudioInputMapping.stereo(left, left + 1))
            }
        }
    }

    @ViewBuilder
    private func missingInputRow(selection: AudioInputSelection) -> some View {
        let uid = selection.deviceUID
        VStack(alignment: .leading, spacing: 4) {
            Toggle(controller.audio.deviceNamesByUID[uid] ?? "Missing input", isOn: Binding(
                get: { true },
                set: { dispatcher.execute(.setAudioInputEnabled(uid, $0)) }
            ))
            Label("Disconnected — reconnect it, or relink to another input.",
                  systemImage: "cable.connector.slash")
                .studioTextStyle(.caption)
                .foregroundStyle(.orange)
            inputRelinkMenu(for: uid)
        }
    }

    /// The explicit relink path (C10: a different device is never
    /// substituted silently) — replace the missing device's UID with a
    /// connected one, keeping the input's enable/mapping.
    @ViewBuilder
    private func inputRelinkMenu(for uid: String) -> some View {
        let candidates = controller.audio.devices.filter { device in
            device.uniqueID != uid && !session.activeSettings.audioInputs.contains {
                $0.deviceUID == device.uniqueID && $0.isEnabled
            }
        }
        Menu("Relink…") {
            if candidates.isEmpty {
                Text("No other inputs connected")
            } else {
                ForEach(candidates, id: \.uniqueID) { device in
                    Button(device.localizedName) {
                        dispatcher.execute(.relinkAudioInput(from: uid, to: device.uniqueID))
                    }
                }
            }
        }
    }

    // MARK: - Restream chat

    @ViewBuilder
    private var chatSection: some View {
        Section("Restream") {
            switch chat.status {
            case .connected:
                LabeledContent {
                    Button("Disconnect") { chat.signOut() }
                } label: {
                    Label("Comments connected", systemImage: "checkmark.circle.fill")
                }
            case .connecting:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Connecting to Restream…")
                    Spacer()
                    Button("Cancel") { chat.cancelConnection() }
                }
            case .needsCredentials, .signedOut, .failed:
                if chat.usesAuthorizationService {
                    Button(chat.hasProviderAuthorization ? "Connect Restream Chat" : "Sign in with Restream…") {
                        chat.connect()
                    }
                } else {
                    RestreamPersonalSignIn(chat: chat)
                }
                if case .failed(let message) = chat.status {
                    Text(message).foregroundStyle(.orange)
                    Button("Forget Stored Authorization", role: .destructive) { chat.signOut() }
                }
            }
        }
    }

    // MARK: - Application

    @ViewBuilder
    private func permissionRow(_ kind: PermissionsManager.Kind) -> some View {
        let status = permissions.status(for: kind)
        HStack {
            Label(kind.title,
                  systemImage: status == .granted ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                .foregroundStyle(status == .granted ? .green : .orange)
            if status == .denied {
                Text("Denied")
                    .studioTextStyle(.caption, weight: .semibold)
                    .foregroundStyle(.orange)
            }
            if status == .unavailable {
                Text("Unavailable").studioTextStyle(.caption, weight: .semibold).foregroundStyle(.orange)
                Button("Check Again") { Task { await permissions.probeScreenAccess() } }
            }
            Spacer()
            if status == .needsRequest {
                Button("Request…") {
                    Task { await permissions.request(kind) }
                }
            }
            Button("System Settings…") {
                permissions.openSystemSettings(for: kind)
            }
        }
        .studioTextStyle(.callout)
        .help(permissions.repairAction(for: kind)?.message ?? kind.purpose)
    }

    @ViewBuilder
    private var applicationSection: some View {
        Section {
            permissionRow(.camera)
            permissionRow(.microphone)
            permissionRow(.screenCapture)
        } header: {
            Group {
                Text("Permissions")
            }
            .settingsSectionHeader()
        } footer: {
            Group {
                Text("Capture permissions are macOS-level; the app re-reads them when it becomes active. A denied source shows its repair action here and when the source is next used.")
            }
            .settingsSectionFooter()
        }
        Section {
            StudioInterfacePreferences()
            Button("Restore Default Panel Layout", action: onResetLayout)
        } header: {
            Group {
                Text("Interface")
            }
            .settingsSectionHeader()
        } footer: {
            Group {
                effectBadge(.immediate)
            }
            .settingsSectionFooter()
        }
    }

    // MARK: - Controllers

    /// Hardware controllers, the authenticated local control interface, and
    /// optional adapters.
    @ViewBuilder
    private var controllersSection: some View {
        Section {
            if let controllers { StudioControllerPanel(manager: controllers) }
            if let localControl {
                StudioLocalControlSettings(server: localControl)
                if let adapters { StudioAdapterPanel(manager: adapters, server: localControl) }
            }
        } footer: {
            Group {
                effectBadge(.immediate)
            }
            .settingsSectionFooter()
        }
    }

    // MARK: - A10 A/V sync + speech ducking (issue #122)

    /// The engine's live ducked-channel set (labels), polled while the pane
    /// is open so each duck-target row can show its "ducking now" state.
    @State private var duckedChannelLabels: Set<String> = []

    /// Per-source capture-latency compensation (audio delay per mic channel,
    /// video delay per camera/screen source) and the speech-driven music
    /// ducker. All edits are live session state (the monitoring/additional-
    /// inputs precedent): they persist and apply immediately through the W05
    /// dispatcher — engine read-window shifts, frame-hold re-targeting, and
    /// ramped duck automation, never a capture restart or clock re-anchor.
    @ViewBuilder
    private var avSyncAndDuckingBlock: some View {
        Section {
        audioDelayRow(title: "Microphone Delay",
                      channel: .microphone(deviceUID: nil))
        ForEach(session.activeSettings.audioInputs.filter(\.isEnabled), id: \.deviceUID) { selection in
            audioDelayRow(title: "\(controller.audio.deviceNamesByUID[selection.deviceUID] ?? "Input") Delay",
                          channel: .microphone(deviceUID: selection.deviceUID))
        }
        ForEach(controller.sceneStore.sources.filter {
            if case .camera = $0.payload { return true }
            if case .screen = $0.payload { return true }
            return false
        }, id: \.id) { source in
            videoDelayRow(source: source)
        }
        } header: {
            Group {
                Text("A/V Sync")
            }
            .settingsSectionHeader()
        } footer: {
            Group {
                Text("Delay compensates per-source hardware latency: a source that arrives EARLY gets delayed to match the others (a camera's video is usually the late one — delay its audio path's counterparts instead). Changes apply immediately; delays are bounded at \(Int(AVSyncDelay.maxAudioDelayMs)) ms.")
            }
            .settingsSectionFooter()
        }

        duckingBlock
    }

    private func audioDelayRow(title: String, channel: AudioChannelID) -> some View {
        let ms = dispatcher.state.audioDelaysMs[channel.label] ?? 0
        return delaySlider(title: title, value: ms, range: 0...AVSyncDelay.maxAudioDelayMs,
                           step: 5, unit: "ms") {
            dispatcher.execute(.setChannelAudioDelay(channel, ms: $0))
        }
    }

    private func videoDelayRow(source: SourceDefinition) -> some View {
        let key = StreamController.videoDelaySettingsKey(for: source.id)
        let ms = dispatcher.state.videoDelaysMs[key] ?? 0
        return delaySlider(title: "\(source.name) Video Delay", value: ms,
                           range: 0...AVSyncDelay.maxVideoDelayMs, step: 5, unit: "ms") {
            dispatcher.execute(.setSourceVideoDelay(source.id, ms: $0))
        }
    }

    private func delaySlider(title: String, value: Double, range: ClosedRange<Double>,
                             step: Double, unit: String,
                             onEdit: @escaping (Double) -> Void) -> some View {
        SettingsSliderRow(
            title: title, value: Binding(get: { value }, set: onEdit),
            range: range, step: step,
            valueText: value <= 0 ? "Off" : "\(Int(value.rounded())) \(unit)",
            accessibilityValue: !value.isFinite ? "Delay unavailable"
                : value <= 0 ? "Off" : String(format: "%.0f %@", value, unit))
    }

    // MARK: A10 ducking

    @ViewBuilder
    private var duckingBlock: some View {
        let ducking = dispatcher.state.ducking
        Section {
            Toggle("Duck Music While Speaking", isOn: duckingBinding(\.isEnabled))
                // Polls only while the Audio group is on screen.
                .task { await pollDuckState() }
            if ducking.isEnabled {
                duckingSlider(title: "Threshold", keyPath: \.thresholdDb,
                              range: DuckingSettings.thresholdDbRange, step: 1,
                              format: { "\(Int($0.rounded())) dB" })
                duckingSlider(title: "Reduction", keyPath: \.reductionDb,
                              range: DuckingSettings.reductionDbRange, step: 1,
                              format: { "−\(Int($0.rounded())) dB" })
                duckingSlider(title: "Attack", keyPath: \.attackMs,
                              range: DuckingSettings.attackMsRange, step: 1,
                              format: { "\(Int($0.rounded())) ms" })
                duckingSlider(title: "Hold", keyPath: \.holdMs,
                              range: 0...2_000, step: 50,
                              format: { "\(Int($0.rounded())) ms" })
                duckingSlider(title: "Release", keyPath: \.releaseMs,
                              range: 10...3_000, step: 50,
                              format: { "\(Int($0.rounded())) ms" })
            }
        } header: {
            Group {
                Text("Music Ducking")
            }
            .settingsSectionHeader()
        } footer: {
            Group {
                if ducking.isEnabled {
                    Text("While any speech channel is above the threshold, the selected channels are attenuated by the reduction (engine-side gain automation on top of the faders — base gain × duck gain — so bypass restores your exact mix). Duck state survives scene changes.")
                }
            }
            .settingsSectionFooter()
        }
        if ducking.isEnabled {
            Section {
                sidechainToggle(title: "Microphone", channel: .microphone(deviceUID: nil))
                ForEach(session.activeSettings.audioInputs.filter(\.isEnabled), id: \.deviceUID) { selection in
                    sidechainToggle(title: controller.audio.deviceNamesByUID[selection.deviceUID] ?? "Input",
                                    channel: .microphone(deviceUID: selection.deviceUID))
                }
            } header: {
                Group {
                    Text("Speech Channels")
                }
                .settingsSectionHeader()
            }
            Section {
                let targets = duckTargetCandidates
                if targets.isEmpty {
                    Text("No music, media, or app-audio sources yet — add a playlist or source to duck it.")
                        .foregroundStyle(.studioSecondary)
                } else {
                    ForEach(targets, id: \.channel) { target in
                        HStack {
                            Toggle(target.name, isOn: duckTargetBinding(target.channel))
                            if duckedChannelLabels.contains(target.channel.label) {
                                Text("ducking")
                                    .studioTextStyle(.caption2, weight: .semibold)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                }
            } header: {
                Group {
                    Text("Duck Targets")
                }
                .settingsSectionHeader()
            }
        }
    }

    /// Every channel the ducker may target: music playlists (A03), app-audio
    /// captures (A06), and registry media sources (A02) — stable channels
    /// that outlive a release ramp (pads/stingers excluded, see
    /// `SoundboardController.duckTargets`).
    private var duckTargetCandidates: [(channel: AudioChannelID, name: String)] {
        var targets = dispatcher.soundboard.duckTargets
        for source in controller.sceneStore.sources {
            switch source.payload {
            case .appAudio(let payload):
                targets.append((channel: .application(bundleID: payload.channelBundleID),
                                name: source.name))
            case .media:
                targets.append((channel: .media(source.id), name: source.name))
            default:
                break
            }
        }
        return targets
    }

    private func duckingBinding<T>(_ keyPath: WritableKeyPath<DuckingSettings, T>) -> Binding<T> {
        Binding(
            get: { dispatcher.state.ducking[keyPath: keyPath] },
            set: { value in
                var ducking = dispatcher.state.ducking
                ducking[keyPath: keyPath] = value
                dispatcher.execute(.setDucking(ducking))
            })
    }

    private func duckTargetBinding(_ channel: AudioChannelID) -> Binding<Bool> {
        Binding(
            get: { dispatcher.state.ducking.targetLabels.contains(channel.label) },
            set: { isTarget in
                var ducking = dispatcher.state.ducking
                if isTarget {
                    ducking.targetLabels.insert(channel.label)
                } else {
                    ducking.targetLabels.remove(channel.label)
                }
                dispatcher.execute(.setDucking(ducking))
            })
    }

    private func sidechainToggle(title: String, channel: AudioChannelID) -> some View {
        Toggle(title, isOn: Binding(
            get: { dispatcher.state.ducking.sidechainLabels.contains(channel.label) },
            set: { isSidechain in
                var ducking = dispatcher.state.ducking
                if isSidechain {
                    ducking.sidechainLabels.insert(channel.label)
                } else {
                    ducking.sidechainLabels.remove(channel.label)
                }
                dispatcher.execute(.setDucking(ducking))
            }))
    }

    private func duckingSlider(title: String, keyPath: WritableKeyPath<DuckingSettings, Double>,
                               range: ClosedRange<Double>, step: Double,
                               format: @escaping (Double) -> String) -> some View {
        let value = dispatcher.state.ducking[keyPath: keyPath]
        return SettingsSliderRow(
            title: title, accessibilityLabel: "Music ducking \(title)",
            value: duckingBinding(keyPath), range: range, step: step,
            valueText: format(value),
            accessibilityValue: range.contains(value) ? format(value) : "Ducking value unavailable")
    }

    /// Polls the engine's duck state while the pane is open (~7 Hz — the
    /// indicator's only consumer; the mixer strips poll their own meters).
    private func pollDuckState() async {
        while !Task.isCancelled {
            let levels = await controller.mixerLevels()
            duckedChannelLabels = Set(levels.duckedChannels.map(\.label))
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
    }
}

/// Reads the existing capture when possible. Auditioning a different primary
/// input in Settings never changes the microphone feeding the program mix.
private struct SettingsMicrophoneMeter: View {
    let controller: StreamController
    let deviceUID: String?
    let auditionWhenIdle: Bool
    @State private var inputMeter: MicLevelMeter?
    @State private var status = "Waiting for input"

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: inputMeter == nil)) { _ in
            let fraction = inputMeter?.fraction() ?? 0
            let label = inputMeter == nil ? status : (fraction > 0 ? "\(Int((fraction * 60 - 60).rounded())) dBFS" : "≤ −60 dBFS")
            levelBar(fraction: fraction, label: label)
        }
        .task(id: deviceUID) { await meter() }
    }

    private func levelBar(fraction: Double, label: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Input level")
                Spacer()
                Text(label).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            GeometryReader { geometry in
                Capsule().fill(.quaternary)
                    .overlay(alignment: .leading) {
                        LinearGradient(colors: [.green, .green, .yellow, .red],
                                       startPoint: .leading, endPoint: .trailing)
                            .mask(alignment: .leading) {
                                Rectangle().frame(width: geometry.size.width * fraction)
                            }
                    }
                    .clipShape(Capsule())
            }.frame(height: 7)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Microphone input level")
        .accessibilityValue(label)
    }

    @MainActor private func meter() async {
        var audition: MacAudioInput?
        var auditionUID: String?
        defer { audition?.stop() }
        while !Task.isCancelled {
            let audio = controller.audio
            let uid = deviceUID ?? AVCaptureDevice.default(for: .audio)?.uniqueID
            var source: MicLevelMeter?
            var unavailable = "Waiting for input"
            let permission = AVCaptureDevice.authorizationStatus(for: .audio)
            if permission == .denied || permission == .restricted {
                unavailable = "Microphone access is off"
                audition?.stop(); audition = nil; auditionUID = nil
            } else if let uid, audio.devices.contains(where: { $0.uniqueID == uid }) {
                if audio.capturingDeviceUID == uid || audio.isCapturing(.microphone(deviceUID: uid)) {
                    audition?.stop(); audition = nil; auditionUID = nil
                    source = audio.meter(for: uid)
                } else if auditionWhenIdle {
                    if auditionUID != uid {
                        audition?.stop()
                        audition = MacAudioInput()
                        audition?.start(deviceUID: uid)
                        auditionUID = uid
                    }
                    if audition?.isCapturing(.microphone(deviceUID: nil)) == true {
                        source = audition?.meter(for: uid)
                    } else if audition?.errorMessage != nil { unavailable = "Input unavailable" }
                } else { unavailable = "Input inactive" }
            } else {
                audition?.stop(); audition = nil; auditionUID = nil
                unavailable = "Input disconnected"
            }
            guard !Task.isCancelled else { return }
            if inputMeter !== source { inputMeter = source }
            if status != unavailable { status = unavailable }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        }
    }
}

/// A settings form row: the label on the leading edge, the slider and its
/// value on the trailing edge, like every other control in a grouped form.
/// The value snaps to `step` in the binding rather than through `Slider`'s
/// `step:`, which on macOS draws a tick mark for every step (forty for the
/// mic volume); VoiceOver increments still move exactly one step.
private struct SettingsSliderRow: View {
    let title: String
    var accessibilityLabel: String?
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let valueText: String
    let accessibilityValue: String

    var body: some View {
        LabeledContent {
            HStack(spacing: 10) {
                Slider(value: Binding(get: { value }, set: { value = snapped($0) }), in: range) {
                    Text(accessibilityLabel ?? title)
                }
                .labelsHidden()
                .frame(minWidth: 140, maxWidth: 240)
                .accessibilityValue(Text(accessibilityValue))
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: value = snapped(value + step)
                    case .decrement: value = snapped(value - step)
                    @unknown default: break
                    }
                }
                Text(valueText)
                    .monospacedDigit()
                    .foregroundStyle(.studioSecondary)
                    .frame(minWidth: 64, alignment: .trailing)
                    .accessibilityHidden(true)
            }
        } label: {
            Text(title)
        }
    }

    private func snapped(_ raw: Double) -> Double {
        guard raw.isFinite, step > 0 else { return value }
        let steps = ((raw - range.lowerBound) / step).rounded()
        return min(range.upperBound, max(range.lowerBound, range.lowerBound + steps * step))
    }
}
