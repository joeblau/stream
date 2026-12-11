import StreamCore
import SwiftUI

/// Destinations › Live Controls: the page that ends a show. `status` opens
/// the page (each destination's own state); below it are stopping or ending
/// everything at once, the outro, and ending one destination at a time.
///
/// The view owns the page's form so the confirmation that precedes every
/// ending belongs to the page, not to a row that can scroll away.
struct StudioEndingControls<Status: View>: View {
    @ObservedObject var coordinator: StudioEndingCoordinator
    private let status: Status
    @State private var selection: [StudioEndingTarget] = []
    @State private var mode = StudioEndingCoordinator.Mode.local
    @State private var confirming = false
    @State private var outroID: UUID?
    @State private var outroSeconds = 10.0
    @State private var useOutro = false
    @State private var applyOutro = false

    init(coordinator: StudioEndingCoordinator, @ViewBuilder status: () -> Status) {
        self.coordinator = coordinator
        self.status = status()
    }

    var body: some View {
        SettingsForm {
            status
            everythingSection
            outroSection
            targetsSection
        }
        .confirmationDialog(mode == .local ? "Stop local publishing?" : "End the selected broadcast targets?", isPresented: $confirming, titleVisibility: .visible) {
            Button(mode == .local ? "Stop Selected Local Outputs" : mode == .remote ? "Complete Selected Remote Event" : "End Selected Remote Events and Local Outputs", role: .destructive) {
                coordinator.request(selection, mode: mode, outroScene: applyOutro ? outroID : nil,
                    duration: outroSeconds)
            }
        } message: {
            Text(selection.map(\.name).joined(separator: ", ") + "\n\n" + (mode == .local ? "No remote completion request will be sent. Providers may apply their own disconnect/auto-stop policy." : "Only supported, permitted provider events are completed. Other remote states remain unconfirmed. A sent request cannot be undone.") + "\n\nLocal recording continues.")
        }
    }

    // MARK: - Everything at once

    private var everythingSection: some View {
        let unavailable = !coordinator.isBound || coordinator.activeTargets.isEmpty || coordinator.isWorking
        return SettingsSection("End the Show",
                               footer: "Both ask you to confirm first. Recording on this Mac continues.") {
            LabeledContent {
                Button("Stop All Local…") { prepare(coordinator.activeTargets, mode: .local) }
                    .disabled(unavailable)
            } label: {
                SettingsRowLabel(title: "Stop Sending",
                                 subtitle: "Stops every destination’s output from this Mac. The events at the services stay open.")
            }
            LabeledContent {
                Button("End All…") { prepare(coordinator.activeTargets, mode: .both, allowOutro: true) }
                    .disabled(unavailable || (useOutro && outroID == nil))
            } label: {
                SettingsRowLabel(title: "End Everything",
                                 subtitle: "Ends each event at its service where Stream can, and stops every output from this Mac.")
            }
            if coordinator.isWorking {
                LabeledContent {
                    Button("Cancel") { coordinator.cancelPending() }
                        .accessibilityLabel("Cancel Pending Ending")
                } label: {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Ending…")
                    }
                }
            }
            if let seconds = coordinator.countdown {
                SettingsNotice("The outro is on Program. \(seconds) seconds remaining.", kind: .info,
                               systemImage: "timer")
            }
            if let notice = coordinator.notice {
                SettingsNotice(notice)
            }
            if !coordinator.isBound {
                SettingsNotice("Ending controls aren’t ready in this window yet.")
            }
        }
    }

    // MARK: - Outro

    private var outroSection: some View {
        SettingsSection("Outro",
                        footer: useOutro
                            ? "Take or revert pending edits first. The outro goes to Program through the usual transition, so it also appears in a recording that is still running. Changing Program or the outputs cancels the delayed ending. Waiting for a service to finish can hold the outro longer than the minimum time."
                            : nil) {
            Toggle("Take an Outro Scene Before End All", isOn: $useOutro)
                .disabled(!coordinator.canUseOutro || coordinator.isWorking)
            if useOutro {
                Picker("Scene", selection: $outroID) {
                    Text("Choose a Saved Scene").tag(Optional<UUID>.none)
                    ForEach(coordinator.outroChoices) { Text($0.name).tag(Optional($0.id)) }
                }
                .accessibilityLabel("Outro / black scene")
                Stepper("Minimum Outro Time: \(Int(outroSeconds)) seconds", value: $outroSeconds, in: 0...120, step: 1)
            }
        }
    }

    // MARK: - One destination

    private var targetsSection: some View {
        SettingsSection("End One Destination",
                        footer: "Stop Local stops sending from this Mac only. End Remote ends a supported, verified event at its service while this Mac keeps sending. End All tries each remote event and each local output separately. A result that isn’t confirmed needs a review before you try again.") {
            if coordinator.targets.isEmpty {
                SettingsEmptyRow("No destinations have been applied.")
            }
            ForEach(coordinator.targets) { target in
                targetRows(target)
            }
        }
    }

    @ViewBuilder
    private func targetRows(_ target: StudioEndingTarget) -> some View {
        let report = coordinator.reports[target.id]
        LabeledContent {
            Menu("Stop or End") {
                Button("Stop Local…") { prepare([target], mode: .local) }
                    .disabled(target.session == nil)
                Button("End Remote…") { prepare([target], mode: .remote) }
                    .disabled(!coordinator.canEndRemote(target))
                Button("End Both…") { prepare([target], mode: .both) }
                    .disabled(target.session == nil)
            }
            .fixedSize()
            .disabled(coordinator.isWorking || !coordinator.isBound)
            .accessibilityLabel("Stop or end \(target.name)")
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(target.name)
                if let binding = target.binding {
                    Text("\(binding.provider.name) · \(binding.eventID ?? binding.channelID)")
                        .font(.callout.monospaced())
                        .foregroundStyle(.studioSecondary)
                        .textSelection(.enabled)
                }
            }
        }
        if let report, !report.target.matches(target) {
            SettingsNotice("The results below are from an earlier session or routing. The output running now is a separate session.",
                           kind: .info)
                .padding(.leading, 16)
        }
        if let report {
            LabeledContent {
                if report.local == .unconfirmed {
                    Button("Review") { coordinator.reviewLocal(target.id) }
                        .accessibilityLabel("Review Local Receipt")
                }
            } label: {
                SettingsRowLabel(title: "Local Output", subtitle: report.local.rawValue)
            }
            .padding(.leading, 16)
        }
        remoteRows(target, report)
        if let note = report?.note {
            SettingsNotice(note)
                .padding(.leading, 16)
        }
    }

    /// What the service says about the event, and the ways to find out: a
    /// review for YouTube, the service's own controls for everything else.
    @ViewBuilder
    private func remoteRows(_ target: StudioEndingTarget, _ report: StudioEndingReport?) -> some View {
        let reviewable = target.binding?.provider == .youtube
        let pending = report?.remotePending == true
        let receipt = pending ? nil : report?.remote
        if reviewable || pending || receipt != nil {
            LabeledContent {
                if reviewable {
                    Button("Review") { coordinator.request([target], mode: .review) }
                        .disabled(coordinator.isWorking || !coordinator.isBound)
                        .accessibilityLabel("Review Remote")
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Remote Event")
                    if pending {
                        remoteDetail("Waiting for the service to respond…")
                    } else if let receipt {
                        SettingsNotice(remoteLabel(receipt), kind: receipt.confirmsEnd ? .success : .warning)
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            remoteDetail("Received \(receipt.receivedAt.formatted(date: .omitted, time: .standard))\(context.date.timeIntervalSince(receipt.receivedAt) > 60 ? ". This is out of date; review the remote event again." : ".")")
                        }
                    } else {
                        remoteDetail("Review reads the event’s current state from YouTube.")
                    }
                }
            }
            .padding(.leading, 16)
        }
        if let failure = receipt?.failure {
            SettingsNotice(failure.localizedDescription)
                .padding(.leading, 16)
        }
        if let binding = target.binding, binding.provider != .youtube {
            LabeledContent {
                Link("Open", destination: binding.provider.repairURL)
                    .accessibilityLabel("Open \(binding.provider.name) controls")
            } label: {
                SettingsRowLabel(title: "\(binding.provider.name) Controls",
                                 subtitle: "Stream can’t end this service’s events. Stopping the local output doesn’t confirm that the event has ended.")
            }
            .padding(.leading, 16)
        }
    }

    private func remoteDetail(_ text: String) -> some View {
        Text(text)
            .studioTextStyle(.callout)
            .foregroundStyle(.studioSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func prepare(_ targets: [StudioEndingTarget], mode: StudioEndingCoordinator.Mode, allowOutro: Bool = false) {
        guard !targets.isEmpty else { return }
        if allowOutro && useOutro && outroID == nil { return }
        applyOutro = allowOutro && useOutro
        selection = targets; self.mode = mode; confirming = true
    }
    private func remoteLabel(_ receipt: ProviderCompletionReceipt) -> String {
        switch receipt.disposition {
        case .ended: "Completion acknowledged"
        case .alreadyEnded: "Already ended · fresh provider read"
        case .observed: receipt.event?.state.rawValue ?? "Unknown"
        case .blocked: "Unknown · no completion sent (check failed)"
        case .unconfirmed: "Unknown · completion not confirmed"
        case .unsupported: "Unavailable · manual provider action required"
        }
    }
}

extension StudioEndingControls where Status == EmptyView {
    /// The ending controls on their own page, with nothing above them.
    init(coordinator: StudioEndingCoordinator) {
        self.init(coordinator: coordinator) { EmptyView() }
    }
}
