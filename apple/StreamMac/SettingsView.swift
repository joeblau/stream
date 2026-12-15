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
    /// The settings stack this form pushes its pages onto.
    @Binding var navigationPath: NavigationPath
    private enum CommentPage: Hashable { case restream, presentation, tools }
    private enum AudioPage: Hashable { case echo, sync, ducking }
    /// The one settings group this form shows.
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

        /// The sidebar entry this form is the first page of.
        var pane: StudioSettingsPane {
            switch self {
            case .general: .general
            case .video: .video
            case .capturePrivacy: .capturePrivacy
            case .audio: .audio
            case .chat: .comments
            case .controllers: .controllers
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
        SettingsForm {
            SettingsPaneHeader(group.pane)
            switch group {
            case .general: applicationSection
            case .video: videoSection
            case .capturePrivacy: capturePrivacySection
            case .audio: audioSection
            case .chat: commentsSection
            case .controllers: controllersSection
            }
        }
        .navigationDestination(for: CommentAccountPage.self) { page in
            switch page {
            case .account(let provider):
                SettingsForm {
                    if let manager = workspace.runtime.chat.directChat {
                        CommentAccountDetail(provider: provider, manager: manager,
                                             accounts: workspace.runtime.providerAccounts, path: $navigationPath)
                    }
                }
                .settingsPage(provider.name)
            case .authorization(let provider):
                ProviderAccountsView(accounts: workspace.runtime.providerAccounts,
                                     destinations: controller.destinations, chatProvider: provider,
                                     navigationPath: $navigationPath)
                    .settingsPage("Connect \(provider.name)")
            }
        }
        .navigationDestination(for: CommentPage.self) { page in
            switch page {
            case .restream:
                SettingsForm { chatSection }.settingsPage("Restream")
            case .presentation:
                SettingsForm { ChatPresentationSettings(coordinator: workspace.runtime.chat) }
                    .settingsPage("Pinned Comment")
            case .tools:
                SettingsForm {
                    if let reader = workspace.runtime.chat.directChat { CommentAccountTools(manager: reader) }
                }
                .settingsPage("Chat Tools")
            }
        }
        .navigationDestination(for: AudioPage.self) { page in
            switch page {
            case .echo: SettingsForm { echoHandlingBlock }.settingsPage("Echo & Feedback")
            case .sync: SettingsForm { avSyncBlock }.settingsPage("A/V Sync")
            case .ducking: SettingsForm { duckingBlock }.settingsPage("Music Ducking")
            }
        }
        .navigationDestination(for: StudioControllerPage.self) { page in
            StudioControllerPageView(page: page, controllers: controllers, localControl: localControl,
                                     adapters: adapters)
                .settingsPage(page.title)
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

    /// The sentence a footer adds about when the group's edits take effect.
    /// Draft-backed groups apply from the bar at the bottom of the window,
    /// which says so itself; the note is needed only when an output is
    /// running and the change has to wait for the next session.
    private func effectNote(_ effect: SettingEffect) -> String? {
        switch effect {
        case .immediate:
            nil
        case .immediateOrStaged, .nextSession:
            session.isOutputActive
                ? "An output is running, so changes here start with the next session."
                : nil
        }
    }

    /// Joins the sentences of a footer, skipping the ones that don't apply.
    private func footer(_ sentences: String?...) -> String? {
        let text = sentences.compactMap { $0 }.joined(separator: " ")
        return text.isEmpty ? nil : text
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
        SettingsSection("Canvas", systemImage: "rectangle.dashed",
                        footer: footer("Every source is fit into this canvas. A camera or screen that changes size never resizes your program.",
                                       effectNote(.immediateOrStaged))) {
            Picker("Size", selection: Binding(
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
            .accessibilityLabel("Canvas size")

            if selectedPreset == .custom {
                LabeledContent {
                    HStack(spacing: 6) {
                        TextField("Width", value: Binding(
                            get: { session.draft.outputProfile.canvasWidth },
                            set: { setProfile(session.draft.outputProfile.with(canvasWidth: $0)) }
                        ), format: .number)
                        .labelsHidden()
                        .frame(width: 72)
                        .accessibilityLabel("Canvas width in pixels")
                        Text("×")
                            .foregroundStyle(.studioSecondary)
                            .accessibilityHidden(true)
                        TextField("Height", value: Binding(
                            get: { session.draft.outputProfile.canvasHeight },
                            set: { setProfile(session.draft.outputProfile.with(canvasHeight: $0)) }
                        ), format: .number)
                        .labelsHidden()
                        .frame(width: 72)
                        .accessibilityLabel("Canvas height in pixels")
                    }
                    .multilineTextAlignment(.trailing)
                } label: {
                    SettingsRowLabel(title: "Custom Size", subtitle: "In pixels. Use even numbers.")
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

            if let reason = capabilities.hardwareGateReason(for: session.draft.outputProfile) {
                SettingsNotice("This is more than this Mac is expected to handle: \(reason). It will be reduced when the next session starts.")
            }
        }

        SettingsSection("Encoding", systemImage: "film",
                        footer: footer("The bitrate is a ceiling. Stream lowers it by itself when your connection is congested.",
                                       session.draft.effectiveVideoCodec == .hevc
                                           ? "HEVC needs about 40% less bitrate, but only SRT and enhanced RTMP ingests accept it. Restream requires H.264."
                                           : "H.264 works with every service.",
                                       effectNote(.nextSession))) {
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
        }
    }

    // MARK: - Capture privacy (C03, issue #78)

    /// The global privacy defaults every screen capture starts from. The
    /// per-source editor (Sources tab → Privacy…) can override cursor/audio
    /// and add exclusions; it can never REMOVE a default exclusion.
    @ViewBuilder
    private var capturePrivacySection: some View {
        SettingsSection("New Screen Captures", systemImage: "display",
                        footer: "The starting point for every screen source. A source can change these for itself in Sources › Screen Sharing.") {
            Toggle("Show Cursor", isOn: $session.draft.captureShowsCursor)
            Toggle("Include App Audio", isOn: $session.draft.captureIncludesAudio)
        }
        SettingsSection("Always Hidden", systemImage: "eye.slash",
                        footer: "These apps are left out of every display capture. Stream's own windows are always left out, so the studio never captures itself. A source chosen through the macOS content picker is managed by macOS and can't hide apps; pin it in Sources › Screen Sharing for full control.") {
            if session.draft.captureExcludedBundleIDs.isEmpty {
                SettingsEmptyRow("No apps are hidden.")
            }
            ForEach(session.draft.captureExcludedBundleIDs, id: \.self) { bundleID in
                LabeledContent {
                    Button("Remove") {
                        session.draft.captureExcludedBundleIDs.removeAll { $0 == bundleID }
                    }
                    .studioGlassAction()
                    .help("Stop hiding this app")
                    .accessibilityLabel("Stop hiding \(RunningAppList.name(for: bundleID))")
                } label: {
                    SettingsRowLabel(title: RunningAppList.name(for: bundleID), systemImage: "eye.slash.fill",
                                     tint: .indigo)
                        .lineLimit(1)
                }
            }
            LabeledContent("Hide Another App") {
                Menu("Choose…") {
                    let candidates = RunningAppList.candidates(
                        excluding: Set(session.draft.captureExcludedBundleIDs))
                    if candidates.isEmpty {
                        Text("No other apps are running")
                    } else {
                        ForEach(candidates, id: \.bundleID) { candidate in
                            Button(candidate.name) {
                                session.draft.captureExcludedBundleIDs.append(candidate.bundleID)
                            }
                        }
                    }
                }
                .menuStyle(.button)
                .studioGlassAction()
                .fixedSize()
            }
        }
    }

    // MARK: - Audio

    @ViewBuilder
    private var audioSection: some View {
        SettingsSection("Microphone", systemImage: "mic",
                        footer: footer("Volume and Voice Polish change as you move them, even while live.",
                                       session.isOutputActive
                                           ? "An output is running, so a different microphone starts with the next session."
                                           : nil,
                                       "Per-channel effects are in each mixer strip's FX button.")) {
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
            .accessibilityLabel("Microphone device")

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
                title: "Volume", accessibilityLabel: "Microphone volume",
                value: $session.draft.micVolume, range: 0...2, step: 0.05,
                valueText: muted ? "Muted" : "\(Int((session.draft.micVolume * 100).rounded()))%",
                accessibilityValue: muted ? "Muted" : StudioGainAccessibility.value(session.draft.micVolume))

            Toggle(isOn: $session.draft.voicePolishEnabled) {
                SettingsRowLabel(title: "Voice Polish",
                                 subtitle: "Broadcast-style EQ, compression and limiting.")
            }
        }

        additionalInputsBlock

        monitoringBlock

        Section {
            SettingsLink("Echo & Feedback", systemImage: "waveform.badge.exclamationmark", tint: .orange,
                         detail: echoSummary, value: AudioPage.echo)
            SettingsLink("A/V Sync", systemImage: "clock.arrow.2.circlepath", tint: .blue,
                         detail: syncSummary, value: AudioPage.sync)
            SettingsLink("Music Ducking", systemImage: "speaker.wave.1.fill", tint: .purple,
                         detail: dispatcher.state.ducking.isEnabled ? "On" : "Off", value: AudioPage.ducking)
        }
    }

    /// Echo & Feedback's row value: a count of routing problems when there
    /// are any, else the handling mode.
    private var echoSummary: String {
        let issues = controller.feedbackDiagnostics.routeIssues.count
        if issues > 0 { return issues == 1 ? "1 Issue" : "\(issues) Issues" }
        return session.activeSettings.echoHandlingMode.displayName
    }

    /// A/V Sync's row value: whether any source is being delayed.
    private var syncSummary: String {
        let delayed = dispatcher.state.audioDelaysMs.values.contains { $0 > 0 }
            || dispatcher.state.videoDelaysMs.values.contains { $0 > 0 }
        return delayed ? "Adjusted" : "Off"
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
        SettingsSection("Headphone Monitoring", systemImage: "headphones",
                        footer: "You hear the monitor mix while the preview, a stream or a recording is running. Its level is the mixer's Monitor fader; soloing a channel plays it on this output only.") {
            Toggle("Monitor in Headphones", isOn: Binding(
                get: { session.activeSettings.monitoringEnabled },
                set: { dispatcher.execute(.setMonitoringEnabled($0)) }
            ))
            Picker("Output", selection: Binding(
                get: { session.activeSettings.monitorOutputDeviceUID ?? "" },
                set: { dispatcher.execute(.setMonitorOutputDevice(uid: $0.isEmpty ? nil : $0)) }
            )) {
                Text("System Default").tag("")
                ForEach(controller.monitorOutput.devices) { device in
                    Text(device.name).tag(device.uid)
                }
            }
            .accessibilityLabel("Monitor output")
            .disabled(!session.activeSettings.monitoringEnabled)
            if controller.monitorOutput.isFallbackActive {
                SettingsNotice("The chosen output is disconnected. Monitoring uses the System Default until it returns.",
                               systemImage: "cable.connector.slash")
            }
            if let error = controller.monitorOutput.errorMessage {
                SettingsNotice(error, kind: .error)
            }
            if let riskUID = controller.monitorFeedbackRiskDeviceUID {
                let name = controller.audio.deviceNamesByUID[riskUID] ?? riskUID
                SettingsNotice("Feedback risk: “\(name)” is both the monitor output and an enabled input, so the monitor mix can loop into your program. Turn that input off or choose another output.")
            }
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
        // The channel/stereo limitations are displayed BEFORE the mode
        // takes effect (issue #121), and Stream never stacks a second
        // suppressor on top of the OS processing.
        SettingsSection(footer: session.activeSettings.echoHandlingMode.limitationNote) {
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
                    SettingsNotice("Voice Isolation is on for the microphone. Stream adds no echo suppression of its own on top.",
                                   kind: .success)
                case .some(false):
                    SettingsNotice("Voice Isolation is off. While the microphone is in use, open Control Center, choose Mic Mode, then Voice Isolation.")
                case nil:
                    SettingsNotice("Stream reads the Voice Isolation state once the microphone is running.", kind: .info)
                }
            }
        }
        let issues = controller.feedbackDiagnostics.routeIssues
        if !issues.isEmpty {
            SettingsSection("Feedback Risks", systemImage: "exclamationmark.triangle") {
                ForEach(issues) { issue in
                    LabeledContent {
                        Button(repairTitle(for: issue.repair)) {
                            repairFeedbackRoute(issue.repair)
                        }
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(issue.title)
                                Text(issue.fix)
                                    .studioTextStyle(.callout)
                                    .foregroundStyle(.studioSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .accessibilityHidden(true)
                        }
                    }
                }
            }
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
            SettingsSection("Additional Inputs", systemImage: "plus.circle",
                            footer: "Each input you turn on gets its own mixer channel, right away.") {
                ForEach(listed, id: \.uniqueID) { device in
                    additionalInputRow(
                        device: device,
                        selection: configured.first(where: { $0.deviceUID == device.uniqueID }))
                }
                ForEach(missing, id: \.deviceUID) { selection in
                    missingInputRow(selection: selection)
                }
            }
        }
    }

    @ViewBuilder
    private func additionalInputRow(device: AVCaptureDevice,
                                    selection: AudioInputSelection?) -> some View {
        let uid = device.uniqueID
        let enabled = selection?.isEnabled ?? false
        // The switch, then (while on) the input's own rows directly under it.
        Toggle(device.localizedName, isOn: Binding(
            get: { enabled },
            set: { dispatcher.execute(.setAudioInputEnabled(uid, $0)) }
        ))
        if enabled {
            SettingsMicrophoneMeter(controller: controller, deviceUID: uid, auditionWhenIdle: false,
                                    spokenName: device.localizedName)
                .padding(.leading, 16)
            let channelCount = controller.audio.deviceChannelCounts[uid] ?? 1
            if channelCount > 1 {
                // Audio-interface channel mapping: which hardware inputs
                // feed this device's mix channel.
                audioChannelPicker(uid: uid, channelCount: channelCount, selection: selection)
                    .accessibilityLabel("\(device.localizedName) channels")
                    .padding(.leading, 16)
            }
            if let error = controller.audio.additionalInputErrors[uid] {
                SettingsNotice(error, kind: .error)
                    .padding(.leading, 16)
            }
        }
    }

    private func audioChannelPicker(uid: String, channelCount: Int, selection: AudioInputSelection?,
                                    primary: Bool = false) -> some View {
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
        let name = controller.audio.deviceNamesByUID[uid] ?? "Missing Input"
        Toggle(name, isOn: Binding(
            get: { true },
            set: { dispatcher.execute(.setAudioInputEnabled(uid, $0)) }
        ))
        LabeledContent {
            inputRelinkMenu(for: uid)
        } label: {
            SettingsNotice("\(name) is disconnected. Reconnect it, or use another input in its place.",
                           systemImage: "cable.connector.slash")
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
        Menu("Replace With…") {
            if candidates.isEmpty {
                Text("No other inputs are connected")
            } else {
                ForEach(candidates, id: \.uniqueID) { device in
                    Button(device.localizedName) {
                        dispatcher.execute(.relinkAudioInput(from: uid, to: device.uniqueID))
                    }
                }
            }
        }
        .fixedSize()
    }

    // MARK: - Restream chat

    /// Comments, first page: the accounts chat is read from, then how a
    /// pinned comment looks.
    @ViewBuilder
    private var commentsSection: some View {
        SettingsSection("Accounts", systemImage: "person.2",
                        footer: "Connect the accounts whose chat you want in the studio. Restream brings in every channel it relays.") {
            if let reader = workspace.runtime.chat.directChat {
                CommentAccountConnections(manager: reader)
            }
            SettingsLink("Restream", detail: chat.status == .connected ? "Connected" : "Not Connected",
                         value: CommentPage.restream) {
                SettingsBrandIcon(service: "Restream")
            }
        }
        SettingsSection("On Program", systemImage: "pin") {
            SettingsLink("Pinned Comment", subtitle: "The look of a comment pinned over Program.",
                         systemImage: "pin.fill", tint: .red, value: CommentPage.presentation)
        }
        if workspace.runtime.chat.directChat != nil {
            Section {
                SettingsLink("Chat Tools", subtitle: "Post a comment, see viewers and review what was sent.",
                             systemImage: "wrench.and.screwdriver.fill", tint: .gray, value: CommentPage.tools)
            }
        }
    }

    /// Comments › Restream: the app credentials Restream asks for, then the
    /// account's state and its Sign In or Sign Out.
    @ViewBuilder
    private var chatSection: some View {
        CommentRestreamAccount(chat: chat)
    }

    // MARK: - Application

    @ViewBuilder
    private func permissionRow(_ kind: PermissionsManager.Kind) -> some View {
        let status = permissions.status(for: kind)
        LabeledContent {
            HStack(spacing: 10) {
                switch status {
                case .granted:
                    StudioStatusPill(title: "Allowed", color: .green)
                case .needsRequest:
                    Button("Allow…") { Task { await permissions.request(kind) } }
                case .denied:
                    StudioStatusPill(title: "Not Allowed", color: .orange)
                    Button("Open System Settings…") { permissions.openSystemSettings(for: kind) }
                case .unavailable:
                    StudioStatusPill(title: "Unavailable", color: .secondary)
                    Button("Check Again") { Task { await permissions.probeScreenAccess() } }
                }
            }
            .studioGlassAction()
        } label: {
            SettingsRowLabel(title: kind.title, systemImage: kind.symbolName, tint: permissionTint(kind))
        }
        .help(permissions.repairAction(for: kind)?.message ?? kind.purpose)
        .accessibilityElement(children: .contain)
    }

    private func permissionTint(_ kind: PermissionsManager.Kind) -> Color {
        switch kind {
        case .camera: .blue
        case .microphone: .orange
        case .screenCapture: .indigo
        }
    }

    @ViewBuilder
    private var applicationSection: some View {
        SettingsSection("Permissions", systemImage: "hand.raised",
                        footer: "macOS asks before Stream can use your camera, microphone or screen. Change your answers in System Settings › Privacy & Security.") {
            permissionRow(.camera)
            permissionRow(.microphone)
            permissionRow(.screenCapture)
        }
        SettingsSection("Appearance", systemImage: "circle.lefthalf.filled",
                        footer: "Stream also follows Increase Contrast and Reduce Motion in System Settings › Accessibility.") {
            StudioInterfacePreferences()
        }
        SettingsSection("Studio Window", systemImage: "macwindow") {
            LabeledContent {
                Button("Restore Defaults", action: onResetLayout)
                    .studioGlassAction()
            } label: {
                SettingsRowLabel(title: "Panel Layout",
                                 subtitle: "Show the scenes, chat and stream stats again.")
            }
        }
    }

    // MARK: - Controllers

    /// Hardware controllers, the authenticated local control interface, and
    /// optional adapters: the switches that matter most, then a page each.
    @ViewBuilder
    private var controllersSection: some View {
        if let localControl {
            StudioLocalControlSettings(server: localControl)
        }
        if let controllers {
            StudioControllerLinks(manager: controllers)
        }
        if let adapters, localControl != nil {
            StudioAdapterLink(manager: adapters)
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
    private var avSyncBlock: some View {
        SettingsSection("Audio", systemImage: "waveform",
                        footer: "Delay a source that arrives early so it lines up with the rest. A camera's picture usually arrives after its sound, so delaying the microphone is the common fix. Up to \(Int(AVSyncDelay.maxAudioDelayMs)) ms, applied as you move the slider.") {
            audioDelayRow(title: "Microphone", channel: .microphone(deviceUID: nil))
            ForEach(session.activeSettings.audioInputs.filter(\.isEnabled), id: \.deviceUID) { selection in
                audioDelayRow(title: controller.audio.deviceNamesByUID[selection.deviceUID] ?? "Input",
                              channel: .microphone(deviceUID: selection.deviceUID))
            }
        }
        let videoSources = controller.sceneStore.sources.filter {
            if case .camera = $0.payload { return true }
            if case .screen = $0.payload { return true }
            return false
        }
        if !videoSources.isEmpty {
            SettingsSection("Video", systemImage: "film") {
                ForEach(videoSources, id: \.id) { source in
                    videoDelayRow(source: source)
                }
            }
        }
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
        return delaySlider(title: source.name, value: ms,
                           range: 0...AVSyncDelay.maxVideoDelayMs, step: 5, unit: "ms") {
            dispatcher.execute(.setSourceVideoDelay(source.id, ms: $0))
        }
    }

    private func delaySlider(title: String, value: Double, range: ClosedRange<Double>,
                             step: Double, unit: String,
                             onEdit: @escaping (Double) -> Void) -> some View {
        SettingsSliderRow(
            title: title, accessibilityLabel: "\(title) delay", value: Binding(get: { value }, set: onEdit),
            range: range, step: step,
            valueText: value <= 0 ? "Off" : "\(Int(value.rounded())) \(unit)",
            accessibilityValue: !value.isFinite ? "Delay unavailable"
                : value <= 0 ? "Off" : String(format: "%.0f %@", value, unit))
    }

    // MARK: A10 ducking

    @ViewBuilder
    private var duckingBlock: some View {
        let ducking = dispatcher.state.ducking
        SettingsSection(footer: "Lowers your music while someone is speaking, then brings it back. Your fader positions aren't changed, and ducking carries on across scene changes.") {
            Toggle("Duck Music While Speaking", isOn: duckingBinding(\.isEnabled))
                // Polls only while this page is on screen.
                .task { await pollDuckState() }
        }
        if ducking.isEnabled {
            SettingsSection("Response", systemImage: "slider.horizontal.3") {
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
            SettingsSection("Listen For Speech On", systemImage: "mic",
                            footer: "Music lowers while any of these is louder than the threshold.") {
                sidechainToggle(title: "Microphone", channel: .microphone(deviceUID: nil))
                ForEach(session.activeSettings.audioInputs.filter(\.isEnabled), id: \.deviceUID) { selection in
                    sidechainToggle(title: controller.audio.deviceNamesByUID[selection.deviceUID] ?? "Input",
                                    channel: .microphone(deviceUID: selection.deviceUID))
                }
            }
            SettingsSection("Lower the Volume Of", systemImage: "speaker.wave.1") {
                let targets = duckTargetCandidates
                if targets.isEmpty {
                    SettingsEmptyRow("Add a music playlist, a media source or an app's audio to lower it here.")
                } else {
                    ForEach(targets, id: \.channel) { target in
                        Toggle(isOn: duckTargetBinding(target.channel)) {
                            HStack(spacing: 8) {
                                Text(target.name)
                                if duckedChannelLabels.contains(target.channel.label) {
                                    Text("Lowered Now")
                                        .studioTextStyle(.caption, weight: .semibold)
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                }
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
    /// The input's name for VoiceOver, when the row isn't the microphone's.
    var spokenName: String?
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
                Text("Input Level")
                Spacer()
                Text(label).monospacedDigit().foregroundStyle(.studioSecondary)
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
        .accessibilityLabel("\(spokenName ?? "Microphone") input level")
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
