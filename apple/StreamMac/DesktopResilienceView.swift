import SwiftUI
import StreamCore

/// Destinations › Publishing › Resilience and Failover: what Program shows
/// when a source stops working, and what the studio does when the Mac sleeps
/// or its screen locks. The choices belong to the project; restoring and
/// restarting are always something the operator does.
struct DesktopResilienceView: View {
    @ObservedObject var coordinator: DesktopResilienceCoordinator
    @EnvironmentObject private var controller: StreamController
    @EnvironmentObject private var scenes: SceneStore

    var body: some View {
        SettingsForm {
            if let notice = coordinator.notice {
                Section {
                    SettingsNotice(notice, kind: .info)
                }
            }
            failureSection
            sourcesSection
            recoverySection
            lockSection
        }
        .onChange(of: coordinator.policy) { _, _ in coordinator.save() }
    }

    private var failureSection: some View {
        SettingsSection("When a Source Fails",
                        footer: "This applies to every source that doesn’t have its own choice below. A standby scene also changes the audio that belongs to scenes.") {
            Picker("Show", selection: $coordinator.policy.defaultSourceMode) {
                ForEach(SourceFailureMode.allCases, id: \.self) { Text(title($0)).tag($0) }
            }
            .accessibilityLabel("Failed source")
            Picker("Standby Scene", selection: $coordinator.policy.standbySceneID) {
                Text("Use Each Source’s Fallback").tag(Optional<UUID>.none)
                ForEach(scenes.scenes) { Text($0.name).tag(Optional($0.id.rawValue)) }
            }
            Toggle("Restore Recovered Sources Automatically", isOn: $coordinator.policy.automaticallyRestoreSources)
        }
    }

    private var sourcesSection: some View {
        let sources = scenes.sources.filter(isVideoSource)
        return SettingsSection("Sources",
                               footer: "Standby video replaces the picture only; the sound keeps its routing in the program mixer. If the standby video fails too, Program shows an offline card. Freeze keeps at most one frame for each source in use.") {
            if sources.isEmpty {
                SettingsEmptyRow("No video sources yet.")
            }
            ForEach(sources) { source in
                Picker(source.name, selection: mode(source.id.rawValue)) {
                    ForEach(SourceFailureMode.allCases, id: \.self) { Text(title($0)).tag($0) }
                }
                if mode(source.id.rawValue).wrappedValue == .standby {
                    Picker("Standby Video", selection: standby(source.id.rawValue)) {
                        Text("None (Show Offline Card)").tag(Optional<UUID>.none)
                        ForEach(sources.filter { $0.id != source.id }) {
                            Text($0.name).tag(Optional($0.id.rawValue))
                        }
                    }
                    .accessibilityLabel("Standby video for \(source.name)")
                    .padding(.leading, 16)
                }
            }
        }
    }

    private var recoverySection: some View {
        SettingsSection("Recovery") {
            ForEach(controller.sourceFailoverStatus, id: \.self) { status in
                SettingsNotice(status)
            }
            LabeledContent {
                Button("Restore") { controller.restoreResilienceProgram() }
                    .disabled(coordinator.isLocked)
                    .accessibilityLabel("Restore Recovered Sources / Program")
            } label: {
                SettingsRowLabel(title: "Restore Sources and Program",
                                 subtitle: "Brings back recovered sources and the scene that was on Program. It doesn’t start any output.")
            }
        }
    }

    private var lockSection: some View {
        SettingsSection("Sleep and Screen Lock",
                        footer: "Sleep stops outputs, and stopped outputs don’t restart by themselves. The offline slate is silent. Refreshing sources and resuming the preview wait until the Mac is awake and unlocked. Waking or unlocking never starts publishing or recording.") {
            Picker("When the Screen Locks", selection: $coordinator.policy.lockAction) {
                ForEach(DesktopResiliencePolicy.LockAction.allCases, id: \.self) { Text(title($0)).tag($0) }
            }
            .accessibilityLabel("On screen lock / inactive user session")
            Toggle("Resume Preview After Wake and Unlock", isOn: $coordinator.policy.previewAfterWake)
        }
    }

    private func title(_ mode: SourceFailureMode) -> String {
        switch mode {
        case .freeze: return "Freeze Last Frame"
        case .blank: return "Blank Source"
        case .offline: return "Offline Card"
        case .standby: return "Standby Video"
        }
    }

    private func title(_ action: DesktopResiliencePolicy.LockAction) -> String {
        switch action {
        case .stopOutputs: return "Stop Outputs"
        case .continueWithOfflineSlate: return "Keep Current Outputs on an Offline Slate"
        }
    }

    private func isVideoSource(_ source: SourceDefinition) -> Bool {
        switch source.payload {
        case .camera, .screen, .media, .pdf, .web, .syphon: return true
        default: return false
        }
    }
    private func mode(_ id: UUID) -> Binding<SourceFailureMode> {
        Binding(get: { coordinator.policy.sourceRules.first { $0.sourceID == id }?.mode ?? coordinator.policy.defaultSourceMode },
                set: { value in update(id) { $0.mode = value } })
    }
    private func standby(_ id: UUID) -> Binding<UUID?> {
        Binding(get: { coordinator.policy.sourceRules.first { $0.sourceID == id }?.standbySourceID },
                set: { value in update(id) { $0.standbySourceID = value } })
    }
    private func update(_ id: UUID, change: (inout SourceFailoverRule) -> Void) {
        if let index = coordinator.policy.sourceRules.firstIndex(where: { $0.sourceID == id }) {
            change(&coordinator.policy.sourceRules[index])
        } else {
            var rule = SourceFailoverRule(sourceID: id, mode: coordinator.policy.defaultSourceMode)
            change(&rule); coordinator.policy.sourceRules.append(rule)
        }
    }
}
