import AppKit
import SwiftUI

/// The first-run setup guide (W06, issue #69): an attached sheet in the
/// studio window that walks a new broadcaster through camera, microphone, and
/// screen-capture permissions JUST IN TIME (each with its purpose copy shown
/// before the OS prompt), then builds a sample scene, runs the preview, and
/// guides a 5-second local test recording — all before any streaming account
/// or destination is required. Destination setup is offered last and is
/// skippable; choosing it jumps straight to the settings pane's Connection
/// section via `SettingsSession`.
///
/// The flow is presented by `MainWindowView` only while the persisted
/// first-run flag is incomplete, and every permission step is skippable:
/// anything denied here keeps a repair action in the settings pane's
/// Application section (and a just-in-time explainer when the matching
/// source is next used — see `JustInTimePermissionSheet`).
struct OnboardingView: View {
    @EnvironmentObject private var permissions: PermissionsManager
    /// Studio actions (recording, scene creation, preview, settings) route
    /// through the W05 command layer like the rest of the shell.
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher
    /// The shell's recorder, so the guided test recording uses the same
    /// pipeline state as the transport bar.
    @ObservedObject var recorder: RecordingController
    /// Marks first run complete (and closes the sheet).
    let onFinish: () -> Void

    @State private var step = Step.welcome
    /// Name of the sample scene this flow created, once created.
    @State private var sampleSceneName: String?

    private enum Step: Int, CaseIterable {
        case welcome, camera, microphone, screenCapture, sampleScene, testRecording, destination

        var title: String {
            switch self {
            case .welcome: return "Welcome to Stream"
            case .camera: return "Camera"
            case .microphone: return "Microphone"
            case .screenCapture: return "Screen Capture"
            case .sampleScene: return "Your First Scene"
            case .testRecording: return "Test Recording"
            case .destination: return "Destination (Optional)"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            stepContent
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(24)
            Divider()
            navigationBar
        }
        .frame(width: 560, height: 420)
    }

    private var header: some View {
        HStack {
            Text(step.title)
                .font(.headline)
            Spacer()
            Text("Step \(step.rawValue + 1) of \(Step.allCases.count)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
    }

    // MARK: - Steps

    @ViewBuilder
    private var stepContent: some View {
        switch step {
        case .welcome:
            VStack(alignment: .leading, spacing: 12) {
                Text("Let's get your studio ready.")
                    .font(.title3.weight(.semibold))
                Text("Stream will ask for each capture permission only when you reach the feature that needs it, and explain why first. By the end of this guide you'll have a working scene, a live preview, and a 5-second local test recording — no streaming account needed.")
                    .foregroundStyle(.secondary)
                Text("You can skip any step; anything you skip stays fixable later in Settings > Application.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .camera:
            PermissionStatusCard(kind: .camera)
        case .microphone:
            PermissionStatusCard(kind: .microphone)
        case .screenCapture:
            PermissionStatusCard(kind: .screenCapture)
        case .sampleScene:
            sampleSceneStep
        case .testRecording:
            testRecordingStep
        case .destination:
            destinationStep
        }
    }

    private var sampleSceneStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Create a sample scene from the sources you just enabled — a screen capture with a camera overlay when both are available, or a camera/screen solo scene otherwise. The preview starts right away.")
                .foregroundStyle(.secondary)
            if let sampleSceneName {
                Label("Created \"\(sampleSceneName)\" and selected it — the preview is running in the canvas behind this sheet.",
                      systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                Button("Create Sample Scene", action: createSampleScene)
                    .modifier(StudioGlassButtonStyle(prominent: true))
            }
            if permissions.status(for: .screenCapture) == .granted {
                Text("macOS may show the content picker so you can choose which display or window to capture.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var testRecordingStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Prove the whole pipeline end-to-end with a local recording — no destination, no account. Record about 5 seconds, then stop.")
                .foregroundStyle(.secondary)

            HStack(spacing: 12) {
                Button {
                    dispatcher.execute(recorder.state.isRecording
                                       ? .stopRecording : .startRecording)
                } label: {
                    Label(recorder.state.isRecording ? "Stop Recording" : "Start Recording",
                          systemImage: recorder.state.isRecording ? "stop.circle.fill" : "record.circle")
                }
                .tint(recorder.state.isRecording ? .red : nil)
                .disabled(recorder.state == .stopping)

                if recorder.state.isRecording {
                    Label("Recording… stop after ~5 seconds.", systemImage: "record.circle")
                        .foregroundStyle(.red)
                        .font(.callout)
                }
            }

            if let url = recorder.lastRecordingURL {
                Label("Saved: \(url.lastPathComponent)", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } label: {
                    Label("Reveal in Finder", systemImage: "film")
                }
            } else if let error = recorder.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.caption)
            } else {
                Text("The finished clip lands in the app's shared Recordings folder; the diagnostics strip in the studio window links to it too.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var destinationStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Everything so far works without an account. When you're ready to go live, add a destination (Restream, or any RTMP/SRT/WHIP endpoint) in the settings pane — it opens at the Connection section.")
                .foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button("Set Up Destination…") {
                    onFinish()
                    dispatcher.execute(.openSettings(.connection))
                }
                .modifier(StudioGlassButtonStyle(prominent: true))
                Button("Skip for Now", action: onFinish)
            }
            Text("You can reopen this anytime from Settings (⌘,).")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Navigation

    private var navigationBar: some View {
        HStack {
            if step == .welcome {
                Button("Skip Setup", action: onFinish)
            } else {
                Button("Back") { step = Step(rawValue: step.rawValue - 1) ?? .welcome }
            }
            Spacer()
            switch step {
            case .welcome, .camera, .microphone, .screenCapture:
                Button("Continue") { advance() }
                    .modifier(StudioGlassButtonStyle(prominent: true))
                    .keyboardShortcut(.defaultAction)
            case .sampleScene:
                Button("Continue") { advance() }
                    .modifier(StudioGlassButtonStyle(prominent: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(sampleSceneName == nil)
            case .testRecording:
                Button(recorder.lastRecordingURL == nil ? "Skip Recording" : "Continue") { advance() }
                    .modifier(StudioGlassButtonStyle(prominent: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(recorder.state.isRecording || recorder.state == .stopping)
            case .destination:
                EmptyView()
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
    }

    private func advance() {
        step = Step(rawValue: step.rawValue + 1) ?? step
    }

    // MARK: - Sample scene

    /// Builds the sample scene through the existing `Scene` factories (S01)
    /// and `SceneStore`, picking the layout the granted permissions can
    /// actually show. Selecting it routes the sources through the normal
    /// scene pipeline, so the preview starts capturing immediately.
    private func createSampleScene() {
        let cameraGranted = permissions.status(for: .camera) == .granted
        let screenGranted = permissions.status(for: .screenCapture) == .granted
        let scene: Scene
        switch (cameraGranted, screenGranted) {
        case (true, true):
            scene = .screenPlusCam(name: "Sample: Screen + Cam")
        case (true, false):
            scene = .cameraSolo(name: "Sample: Camera")
        case (false, true):
            scene = .screenSolo(name: "Sample: Screen")
        case (false, false):
            // Neither granted yet: still build the full sample so its repair
            // states are visible the moment permissions are fixed.
            scene = .screenPlusCam(name: "Sample: Screen + Cam")
        }
        dispatcher.execute(.insertScene(scene))
        sampleSceneName = scene.name
        dispatcher.execute(.startPreview)
    }
}

/// The shared permission explainer/repair card (W06): purpose copy, current
/// status, and the one right action — "Allow …" while the OS prompt can still
/// be shown, "Open System Settings…" once denied (the OS never re-prompts).
/// Used by the onboarding steps and the just-in-time permission sheet, and
/// reusable from any source panel's repair state.
struct PermissionStatusCard: View {
    @EnvironmentObject private var permissions: PermissionsManager
    let kind: PermissionsManager.Kind

    var body: some View {
        let status = permissions.status(for: kind)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: kind.symbolName)
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                Text(kind.title)
                    .font(.title3.weight(.semibold))
                Spacer()
                statusBadge(status)
            }

            Text(permissions.repairAction(for: kind)?.message ?? kind.purpose)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 12) {
                switch status {
                case .needsRequest:
                    Button("Allow \(kind.title)…") {
                        Task { await permissions.request(kind) }
                    }
                    .modifier(StudioGlassButtonStyle(prominent: true))
                case .denied:
                    Button("Open System Settings…") {
                        permissions.openSystemSettings(for: kind)
                    }
                    .modifier(StudioGlassButtonStyle(prominent: true))
                case .granted:
                    Label("You're all set.", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                case .unavailable:
                    Button("Check Again") { Task { await permissions.probeScreenAccess() } }
                }
            }
        }
    }

    private func statusBadge(_ status: PermissionsManager.Status) -> some View {
        let (text, color): (String, Color)
        switch status {
        case .granted: (text, color) = ("Granted", .green)
        case .needsRequest: (text, color) = ("Not Set Up", .secondary)
        case .denied: (text, color) = ("Denied", .orange)
        case .unavailable: (text, color) = ("Unavailable", .orange)
        }
        return Text(text)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }
}

/// The just-in-time permission explainer (W06): shown in the main window the
/// moment a source whose permission is missing is first used — e.g. selecting
/// a camera scene with camera access not yet granted. It explains the purpose
/// and offers the request, or — once denied — the System Settings repair
/// action, so a denial is never a silent black source.
struct JustInTimePermissionSheet: View {
    @EnvironmentObject private var permissions: PermissionsManager
    let kind: PermissionsManager.Kind
    let onClose: () -> Void

    var body: some View {
        let status = permissions.status(for: kind)
        VStack(alignment: .leading, spacing: 20) {
            PermissionSheetIcon(kind: kind, status: status)

            VStack(alignment: .leading, spacing: 8) {
                Text(title(for: status))
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(message(for: status))
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            buttons(for: status)
        }
        .padding(24)
        .frame(width: 400)
        // Granting from the sheet closes it: the source it gated is usable now.
        .onChange(of: status) { _, status in
            if status == .granted { onClose() }
        }
    }

    // MARK: Copy

    private func title(for status: PermissionsManager.Status) -> String {
        switch status {
        case .needsRequest: "Allow \(kind.title)"
        case .denied: "Turn On \(kind.title)"
        case .granted: "\(kind.title) Is On"
        case .unavailable: "Can\u{2019}t Check \(kind.title)"
        }
    }

    private func message(for status: PermissionsManager.Status) -> String {
        switch status {
        case .needsRequest, .granted:
            return kind.purpose
        case .denied:
            return "Stream doesn\u{2019}t have permission to use \(settingsPane). Turn it on in System Settings \u{203A} Privacy & Security \u{203A} \(settingsPane). Stream picks up the change when you come back."
        case .unavailable:
            return permissions.repairAction(for: kind)?.message ?? kind.purpose
        }
    }

    /// The Privacy & Security pane name the user has to find.
    private var settingsPane: String {
        switch kind {
        case .camera: "Camera"
        case .microphone: "Microphone"
        case .screenCapture: "Screen & System Audio Recording"
        }
    }

    // MARK: Buttons

    /// macOS 26-style alert buttons: equal-width capsules spanning the sheet,
    /// cancel on the leading side, the one primary action trailing.
    @ViewBuilder
    private func buttons(for status: PermissionsManager.Status) -> some View {
        HStack(spacing: 12) {
            if status == .granted {
                sheetButton("Done", prominent: true, action: onClose)
                    .keyboardShortcut(.defaultAction)
            } else {
                sheetButton("Not Now", prominent: false, action: onClose)
                    .keyboardShortcut(.cancelAction)
                primaryButton(for: status)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .controlSize(.large)
    }

    @ViewBuilder
    private func primaryButton(for status: PermissionsManager.Status) -> some View {
        switch status {
        case .needsRequest:
            sheetButton("Continue", prominent: true) {
                Task { await permissions.request(kind) }
            }
        case .denied:
            sheetButton("Open System Settings", prominent: true) {
                permissions.openSystemSettings(for: kind)
            }
        case .unavailable:
            sheetButton("Check Again", prominent: true) {
                Task { await permissions.probeScreenAccess() }
            }
        case .granted:
            EmptyView()
        }
    }

    private func sheetButton(_ title: String, prominent: Bool,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
        }
        .modifier(StudioGlassButtonStyle(prominent: prominent))
    }
}

/// The permission's symbol on a tinted glass tile, with a small status badge
/// in the corner so the state reads at a glance without a separate pill.
private struct PermissionSheetIcon: View {
    let kind: PermissionsManager.Kind
    let status: PermissionsManager.Status

    private let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)

    var body: some View {
        Image(systemName: kind.symbolName)
            .font(.system(size: 26, weight: .medium))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(Color.accentColor)
            .frame(width: 60, height: 60)
            .modifier(TileBackground(shape: shape))
            .overlay(alignment: .bottomTrailing) {
                if let badge {
                    Image(systemName: badge.symbol)
                        .font(.system(size: 18, weight: .semibold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, badge.color)
                        .background(Circle().fill(.background).padding(2))
                        .offset(x: 5, y: 5)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(kind.title), \(badge?.label ?? "not set up")")
    }

    private var badge: (symbol: String, color: Color, label: String)? {
        switch status {
        case .needsRequest: nil
        case .denied: ("xmark.circle.fill", .orange, "denied")
        case .unavailable: ("exclamationmark.circle.fill", .yellow, "unavailable")
        case .granted: ("checkmark.circle.fill", .green, "on")
        }
    }

    private struct TileBackground: ViewModifier {
        let shape: RoundedRectangle
        @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
        @Environment(\.studioIncreaseContrast) private var increasedContrast
        @Environment(\.colorSchemeContrast) private var systemContrast

        func body(content: Content) -> some View {
            if reduceTransparency || increasedContrast || systemContrast == .increased {
                content
                    .background(Color.accentColor.opacity(0.22), in: shape)
                    .overlay(shape.stroke(Color.accentColor.opacity(0.55), lineWidth: 1))
            } else {
                content
                    .background(Color.accentColor.opacity(0.14), in: shape)
                    .overlay(shape.stroke(Color.accentColor.opacity(0.24), lineWidth: 0.5))
            }
        }
    }
}
