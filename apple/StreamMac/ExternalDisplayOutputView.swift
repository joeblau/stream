import SwiftUI
import StreamCore

/// Outputs › External Display: the sections of the page, for the settings
/// form that hosts it.
struct ExternalDisplayOutputView: View {
    @ObservedObject var output: ExternalDisplayOutputController
    @EnvironmentObject private var controller: StreamController

    /// The displays the output may use: not the built-in one, and not the
    /// one showing the studio window.
    private var eligibleDisplays: [ExternalDisplayDescriptor] { output.displays.filter(\.canShowCleanOutput) }
    /// The display and feed are fixed while the output runs or starts.
    private var feedLocked: Bool { output.isActive || output.isStarting }

    var body: some View {
        SettingsSection(footer: "The display shows video only; you keep running the show from the studio window. The output is optional. It stops when the display disconnects, the Mac sleeps or the studio window moves to that display, and it doesn't restart on its own.") {
            SettingsValueRow("Status", value: status)
            LabeledContent {
                Button(actionTitle) { performAction() }
                    .disabled(!output.isActive && !output.isStarting && output.selectedDisplayID == nil)
                    .accessibilityLabel(actionName)
            } label: {
                SettingsRowLabel(title: "Display Output",
                                 subtitle: "Shows the feed full screen on the display you choose.")
            }
            if let failure {
                SettingsNotice(failure)
            }
        }

        SettingsSection("Display",
                        footer: "The output can't use the Mac's built-in display or the display showing the studio window. Framing changes right away; stop the output to choose another display or feed.") {
            Picker("Display", selection: $output.selectedDisplayID) {
                Text("Choose a Display").tag(Optional<UInt32>.none)
                ForEach(eligibleDisplays) {
                    Text($0.name).tag(Optional($0.id))
                }
            }
            .accessibilityLabel("External display")
            .disabled(feedLocked)
            if eligibleDisplays.isEmpty {
                SettingsNotice("No display is available for the output. Connect another display, or add one with AirPlay in macOS, and keep the studio window on a different display.",
                               kind: .info)
            }
            Picker("Framing", selection: $output.scaling) {
                Text("Fit (Letterbox)").tag(ExternalDisplayScaling.fit)
                Text("Fill (Crop)").tag(ExternalDisplayScaling.fill)
            }
            .accessibilityLabel("Display framing")
            LabeledContent {
                Button("Refresh") { output.refreshDisplays() }
                    .accessibilityLabel("Refresh Displays")
            } label: {
                SettingsRowLabel(title: "Connected Displays", subtitle: "Checks again for displays the output can use.")
            }
        }

        SettingsSection("Feed",
                        footer: "Program includes its overlays. Clean Program leaves out global overlays and annotations and keeps the scene that was taken. Destination Canvas fits Program into that destination's canvas without starting to publish.") {
            Picker("Feed", selection: $output.feed) {
                Text("Program").tag(ExternalDisplayFeed.program)
                Text("Clean Program").tag(ExternalDisplayFeed.clean)
                Text("Destination Canvas").tag(ExternalDisplayFeed.selectedCanvas)
                Text("Secondary Layout").tag(ExternalDisplayFeed.secondaryCanvas)
            }
            .disabled(feedLocked)
            if output.feed == .selectedCanvas {
                Picker("Canvas", selection: $output.selectedDestinationID) {
                    Text("Choose a Destination").tag(Optional<UUID>.none)
                    ForEach(controller.destinations.saved) { Text($0.name).tag(Optional($0.id)) }
                }
                .disabled(feedLocked)
            }
        }
    }

    // MARK: - State

    private var status: String {
        if output.isStarting { return "Starting…" }
        return output.isActive ? "On" : "Off"
    }

    /// Why the output last stopped or could not start.
    private var failure: String? {
        if case .failed(let message) = output.state { return message }
        return nil
    }

    // MARK: - Start and stop

    private var actionTitle: String {
        if output.isStarting { return "Cancel" }
        return output.isActive ? "Stop" : "Start"
    }

    /// The button's full name, for assistive technology.
    private var actionName: String {
        if output.isStarting { return "Cancel External Output" }
        return output.isActive ? "Stop External Output" : "Start External Output"
    }

    private func performAction() {
        if output.isActive || output.isStarting { output.stop() }
        else {
            let selected = controller.destinations.saved.first { $0.id == output.selectedDestinationID }
            output.start(programProfile: controller.activeProfile,
                         selectedProfile: output.feed == .secondaryCanvas
                            ? (controller.secondaryCanvasAvailable ? controller.activeSecondaryProfile : nil)
                            : controller.profileForOutputDestination(selected))
        }
    }
}
