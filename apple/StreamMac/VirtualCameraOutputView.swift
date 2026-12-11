import SwiftUI

/// Outputs › Virtual Camera: the sections of the page, for the settings form
/// that hosts it. The controller is runtime-owned. Activation only occurs
/// from its explicit operator button.
struct VirtualCameraOutputView: View {
    @ObservedObject var output: VirtualCameraOutputController
    @EnvironmentObject private var controller: StreamController

    /// The feed and its format are fixed while the camera runs or cleans up.
    private var feedLocked: Bool { output.isActive || output.isPreparing || output.cleanupRequired }
    /// Extension requests wait for the one in flight, and for a confirmed stop.
    private var extensionBusy: Bool { output.activation == .requesting || output.cleanupRequired }

    var body: some View {
        SettingsSection(footer: "In the other app, choose Stream Studio Camera as its camera. The camera carries video only, at 720p or 1080p and 30 fps. Other apps show black video when you stop the camera, quit Stream, the Mac sleeps or the feed stalls. The camera doesn't restart on its own, so start it again afterwards.") {
            LabeledContent("Status") {
                HStack(spacing: 8) {
                    Text(status)
                        .foregroundStyle(.studioSecondary)
                    Button("Refresh") { output.refresh() }
                        .disabled(extensionBusy)
                        .help("Check again for the camera")
                }
            }
            LabeledContent {
                Button("Activate") { output.activateExtension() }
                    .disabled(extensionBusy)
                    .accessibilityLabel("Activate Camera Extension")
            } label: {
                SettingsRowLabel(title: "Camera Extension", subtitle: extensionSubtitle)
            }
            if let notice = activationNotice {
                SettingsNotice(notice.text, kind: notice.kind)
            }
            LabeledContent {
                Button(actionTitle) { performAction() }
                    .disabled(!output.cleanupRequired && !output.isActive && !output.isPreparing && !output.deviceAvailable)
                    .accessibilityLabel(actionName)
            } label: {
                SettingsRowLabel(title: "Stream Studio Camera", subtitle: cameraSubtitle)
            }
            if let error = output.error {
                SettingsNotice(error)
            }
            if output.isActive {
                SettingsValueRow("Frames Sent", value: String(output.sentFrames), monospacedDigits: true)
                SettingsValueRow("Frames Dropped", value: String(output.droppedFrames), monospacedDigits: true)
            }
        }

        SettingsSection("Video", footer: "Stop the camera to change these.") {
            Picker("Format", selection: $output.format) {
                ForEach(VirtualCameraFormat.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .accessibilityLabel("Camera input format")
            .disabled(feedLocked)
            Picker("Feed", selection: $output.feed) {
                Text("Composed Program").tag(ExternalDisplayFeed.program)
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

        SettingsSection {
            LabeledContent {
                Button("Remove", role: .destructive) { output.removeExtension() }
                    .disabled(extensionBusy)
                    .accessibilityLabel("Remove Camera Extension")
            } label: {
                SettingsRowLabel(title: "Remove Camera Extension",
                                 subtitle: "Stops the camera and removes Stream Studio Camera from this Mac.")
            }
        }
    }

    // MARK: - State

    private var status: String {
        if output.cleanupRequired { return "Stop Not Confirmed" }
        if output.isPreparing { return "Starting…" }
        if output.isActive { return "On" }
        return output.deviceAvailable ? "Off" : "Camera Unavailable"
    }

    private var extensionSubtitle: String {
        if output.activation == .unknown, output.deviceAvailable {
            return "Installed. Other apps on this Mac can choose Stream Studio Camera."
        }
        return "Installs Stream Studio Camera on this Mac so other apps can choose it. Activate it before you start the camera."
    }

    /// What macOS last said about an activation or removal request.
    private var activationNotice: (text: String, kind: SettingsNotice.Kind)? {
        switch output.activation {
        case .unknown:
            return nil
        case .requesting:
            return (text: "Waiting for macOS to finish this request.", kind: SettingsNotice.Kind.info)
        case .approvalRequired:
            return (text: "Approve Stream Studio Camera in System Settings, then click Refresh.", kind: SettingsNotice.Kind.warning)
        case .approved:
            return (text: "macOS finished activating the camera extension.", kind: SettingsNotice.Kind.success)
        case .removed:
            return (text: "macOS finished removing the camera extension.", kind: SettingsNotice.Kind.info)
        case .rebootRequired:
            return (text: "Restart this Mac to finish changing the camera extension.", kind: SettingsNotice.Kind.warning)
        case .failed(let text):
            return (text: text, kind: SettingsNotice.Kind.error)
        }
    }

    private var cameraSubtitle: String {
        if output.cleanupRequired { return "The camera didn't confirm that it stopped. Retry the stop before you start it again." }
        if output.isPreparing { return "Starting the camera." }
        if output.isActive { return "Sending the feed to other apps." }
        if !output.deviceAvailable { return "Activate the camera extension first." }
        return "Sends the feed you choose below to other apps as a camera."
    }

    // MARK: - Start and stop

    private var actionTitle: String {
        if output.cleanupRequired { return "Retry Camera Stop" }
        if output.isPreparing { return "Cancel" }
        return output.isActive ? "Stop" : "Start"
    }

    /// The button's full name, for assistive technology.
    private var actionName: String {
        if output.cleanupRequired { return "Retry Camera Stop" }
        if output.isPreparing { return "Cancel Camera Start" }
        return output.isActive ? "Stop Virtual Camera" : "Start Virtual Camera"
    }

    private func performAction() {
        if output.cleanupRequired { output.retryStop() }
        else if output.isActive || output.isPreparing { output.stop() }
        else {
            let selected = controller.destinations.saved.first { $0.id == output.selectedDestinationID }
            output.start(programAvailable: true,
                selectedProfile: output.feed == .secondaryCanvas
                    ? (controller.secondaryCanvasAvailable ? controller.activeSecondaryProfile : nil)
                    : controller.profileForOutputDestination(selected))
        }
    }
}
