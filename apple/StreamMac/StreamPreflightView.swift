import SwiftUI
import StreamCore

/// Destinations › Preflight and Rehearsal: the readiness checklist, the
/// upload speed test and local rehearsal. The network test runs only after
/// its explicit action. Local rehearsal never creates any destination
/// publisher.
struct StreamPreflightView: View {
    @EnvironmentObject private var controller: StreamController
    @EnvironmentObject private var recorder: RecordingController
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher
    @EnvironmentObject private var permissions: PermissionsManager
    @StateObject private var uplink = UplinkProbeController()
    @State private var checks: [StreamPreflightCheck] = []
    @State private var audioHistory: [(time: Double, peak: Float)] = []

    var body: some View {
        SettingsForm {
            if controller.isRehearsing {
                Section {
                    SettingsNotice("A local rehearsal is running. It is recording on this Mac.",
                                   systemImage: "record.circle.fill")
                }
            }
            readinessSection
            uplinkSection
            rehearsalSection
        }
        .task {
            while !Task.isCancelled {
                permissions.refresh()
                let levels = await controller.mixerLevels()
                let now = ProcessInfo.processInfo.systemUptime
                if controller.outputSessionActive || controller.isPreviewing {
                    audioHistory.append((now, levels.buses[.program]?.peak ?? 0))
                    audioHistory.removeAll { now - $0.time > 3 }
                } else { audioHistory.removeAll() }
                var facts = controller.preflightFacts(programAudioPeak: audioHistory.map(\.peak).max(),
                    assetAvailability: dispatcher.assetLibrary.availability(of:))
                let storage = recorder.storagePreflight()
                facts.storageAvailableBytes = storage.availableBytes
                facts.storageWritable = storage.isWritable && storage.error == nil
                checks = facts.checks
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
        .onDisappear { uplink.cancel() }
    }

    // MARK: - Readiness

    private var readinessSection: some View {
        SettingsSection("Readiness",
                        footer: "The checks update on their own while this page is open.") {
            if checks.isEmpty {
                SettingsEmptyRow("Checking…")
            }
            ForEach(checks) { check in
                Label {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(check.title)
                        Text(check.detail)
                            .studioTextStyle(.callout)
                            .foregroundStyle(.studioSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } icon: {
                    Image(systemName: icon(check.status))
                        .foregroundStyle(color(check.status))
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(check.title), \(spoken(check.status)). \(check.detail)")
            }
        }
    }

    // MARK: - Upload speed

    private var uplinkSection: some View {
        SettingsSection("Upload Speed",
                        footer: "The test takes about 10 seconds and uploads up to 32 MiB of made-up data, plus network overhead, to Cloudflare. No program media or credentials are sent. It measures this network’s route; the route to your streaming service may differ. The test can’t run while you’re live.") {
            if uplink.isRunning {
                LabeledContent {
                    Button("Cancel Test") { uplink.cancel() }
                } label: {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Uploaded \(Double(uplink.uploadedBytes) / 1_048_576, specifier: "%.0f") MiB")
                            .monospacedDigit()
                    }
                }
            } else {
                LabeledContent {
                    Button("Run Uplink Test") {
                        uplink.start { controller.destinations.measuredUplinkMbps = $0 }
                    }
                    .disabled(controller.streamState.isActive)
                } label: {
                    SettingsRowLabel(title: "Uplink Test", subtitle: uplinkSummary)
                }
            }
            if let error = uplink.error {
                SettingsNotice(error)
            }
            LabeledContent("About the Test Server") {
                Link("Cloudflare Details", destination: URL(string: "https://github.com/cloudflare/speedtest#configuration")!)
                    .accessibilityLabel("Cloudflare test endpoint details")
            }
        }
    }

    private var uplinkSummary: String {
        guard let result = uplink.result else { return "Not measured in this session." }
        return String(format: "Measured %.1f Mbps over %.1f seconds.", result.megabitsPerSecond, result.duration)
    }

    // MARK: - Local rehearsal

    private var rehearsalSection: some View {
        SettingsSection("Local Rehearsal",
                        footer: "A rehearsal uses the preview and a recording on this Mac. Nothing is published until the rehearsal ends. Review the recording before you go live. When you do go live, a managed YouTube destination asks you to review its event, stream, schedule, privacy and automatic start before any video is sent; other destinations send to their server as soon as they start.") {
            if controller.isRehearsing {
                LabeledContent {
                    Button("End Local Rehearsal") { dispatcher.execute(.stopRehearsal) }
                        .modifier(StudioGlassButtonStyle(prominent: true)).tint(.orange)
                } label: {
                    SettingsRowLabel(title: "Rehearsal", subtitle: "Recording on this Mac.")
                }
            } else {
                LabeledContent {
                    Button("Begin Local Rehearsal") { dispatcher.execute(.startRehearsal) }
                        .disabled(controller.streamState.isActive || recorder.state.isActive)
                } label: {
                    SettingsRowLabel(title: "Rehearsal",
                                     subtitle: "Run the show without sending it anywhere. Not available while you’re live or recording.")
                }
            }
        }
    }

    private func icon(_ status: StreamPreflightCheck.Status) -> String {
        switch status {
        case .passed: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .failed: return "xmark.circle.fill"
        case .unverified: return "questionmark.circle"
        }
    }
    private func color(_ status: StreamPreflightCheck.Status) -> Color {
        switch status {
        case .passed: return .green
        case .warning: return .orange
        case .failed: return .red
        case .unverified: return .secondary
        }
    }
    /// The status word VoiceOver reads, since the icon alone carries it on screen.
    private func spoken(_ status: StreamPreflightCheck.Status) -> String {
        switch status {
        case .passed: return "passed"
        case .warning: return "warning"
        case .failed: return "failed"
        case .unverified: return "not verified"
        }
    }
}
