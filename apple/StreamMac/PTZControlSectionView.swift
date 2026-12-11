import SwiftUI
import StreamCore

/// E06 (issue #165): Sources › PTZ Controls in Settings — network PTZ camera
/// configuration and control as grouped-form sections. Each camera gets a
/// section titled with its name (connection, the pan/tilt pad, zoom and the
/// speed controls) and a second one for its recallable presets and the
/// explicit opt-in scene→preset recall link. A last section adds a camera.
///
/// The view reads the shared `StudioCommandDispatcher` from the environment
/// and observes `dispatcher.ptzStore` / `dispatcher.ptz` directly — no other
/// wiring, no new environment objects required.
///
/// Pointer release retires its exact motion lease; native activation requests
/// a bounded nudge. Focus loss/disappearance revoke interactive intent and
/// queue best-effort Stops. Physical camera completion remains unconfirmed.
struct PTZControlSectionView: View {
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher
    @State private var isAddingTarget = false

    var body: some View {
        PTZTargetListContent(
            store: dispatcher.ptzStore,
            controller: dispatcher.ptz,
            stagedSceneID: dispatcher.state.stagedSceneID,
            dispatcher: dispatcher)
        SettingsSection(footer: "Stream controls network cameras that use VISCA over IP. Pan, tilt and zoom on USB cameras isn't available.") {
            PTZEmptyRow(store: dispatcher.ptzStore)
            LabeledContent {
                Button("Add…") { isAddingTarget = true }
                    .accessibilityLabel("Add Network Camera")
            } label: {
                SettingsRowLabel(title: "Add Network Camera",
                                 subtitle: "A pan, tilt and zoom camera on your network.")
            }
            .onDisappear {
                // The controls are gone — stop every camera with outstanding
                // motion (the issue's stop-on-focus-loss requirement).
                dispatcher.ptz.endInteractiveControl()
            }
            .studioSheet(isPresented: $isAddingTarget) {
                PTZTargetEditorSheet { target in
                    dispatcher.execute(.ptzAddTarget(target))
                }
            }
        }
    }
}

/// The placeholder row while no camera is configured, split out so
/// `@ObservedObject` can subscribe to the store directly.
private struct PTZEmptyRow: View {
    @ObservedObject var store: PTZPresetStore

    var body: some View {
        if store.targets.isEmpty {
            SettingsEmptyRow("No PTZ cameras yet.")
        }
    }
}

/// The cameras' sections, split out so `@ObservedObject` can subscribe to
/// the store/controller directly (the page view itself only observes the
/// dispatcher from the environment).
private struct PTZTargetListContent: View {
    @ObservedObject var store: PTZPresetStore
    @ObservedObject var controller: PTZController
    let stagedSceneID: SceneID?
    let dispatcher: StudioCommandDispatcher

    var body: some View {
        ForEach(store.targets) { target in
            PTZTargetControlView(target: target,
                                 store: store,
                                 controller: controller,
                                 stagedSceneID: stagedSceneID,
                                 dispatcher: dispatcher)
        }
    }
}

/// One camera: a section with its connection, the movement pad, zoom and the
/// speeds, then a section with its presets and the staged scene's recall
/// link.
private struct PTZTargetControlView: View {
    let target: PTZTarget
    @ObservedObject var store: PTZPresetStore
    @ObservedObject var controller: PTZController
    let stagedSceneID: SceneID?
    let dispatcher: StudioCommandDispatcher

    @State private var panSpeed: Double = 12
    @State private var tiltSpeed: Double = 10
    @State private var zoomSpeed: Double = 4
    @State private var presetName = ""

    private var presets: [PTZPreset] { store.presets(forTargetID: target.id) }
    private var recallLink: PTZSceneRecallLink? {
        guard let stagedSceneID else { return nil }
        return store.recallLinks(forSceneID: stagedSceneID.rawValue)
            .first(where: { $0.targetID == target.id })
    }

    var body: some View {
        SettingsSection(target.name,
                        footer: "Hold an arrow or a zoom button to move the camera, and release it to stop.") {
            connectionRow
            if case .failed(let reason) = controller.connectionStates[target.id] {
                SettingsNotice(reason)
            }
            LabeledContent("Pan and Tilt") {
                movementPad
            }
            LabeledContent("Zoom") {
                zoomRow
            }
            speedSliders
        }
        SettingsSection("\(target.name) Presets",
                        footer: "Click an empty slot to save the camera's current position in it, with the name you typed. Click a saved preset to move the camera to it, or Control-click it to remove it.") {
            TextField("New Preset Name", text: $presetName, prompt: Text("Optional"))
            presetGrid
            sceneRecallRows
        }
    }

    // MARK: Connection

    private var connectionLabel: String {
        switch controller.connectionStates[target.id] ?? .disconnected {
        case .disconnected: return "Idle"
        case .connecting: return "Connecting…"
        case .connected: return "Connected"
        case .failed: return "Unreachable"
        }
    }

    /// Where the camera is and whether Stream can reach it, with Remove.
    private var connectionRow: some View {
        LabeledContent {
            Button("Remove", role: .destructive) {
                dispatcher.execute(.ptzRemoveTarget(target.id))
            }
            .accessibilityLabel("Remove \(target.name)")
        } label: {
            SettingsRowLabel(title: "\(target.host):\(target.port)",
                             subtitle: "\(connectionLabel) · \(target.kind.displayName) · VISCA address \(target.cameraAddress)",
                             systemImage: "video.fill", tint: .gray)
        }
        .onDisappear {
            // This camera's controls are gone — stop outstanding motion.
            controller.endInteractiveControl()
        }
    }

    // MARK: Movement pad (press to drive, release to stop)

    private var movementPad: some View {
        Grid(horizontalSpacing: 4, verticalSpacing: 4) {
            GridRow {
                moveButton(.upLeft, systemImage: "arrow.up.left")
                moveButton(.up, systemImage: "arrow.up")
                moveButton(.upRight, systemImage: "arrow.up.right")
            }
            GridRow {
                moveButton(.left, systemImage: "arrow.left")
                Button("Stop") { dispatcher.execute(.ptzStop(target.id)) }
                    .controlSize(.small)
                moveButton(.right, systemImage: "arrow.right")
            }
            GridRow {
                moveButton(.downLeft, systemImage: "arrow.down.left")
                moveButton(.down, systemImage: "arrow.down")
                moveButton(.downRight, systemImage: "arrow.down.right")
            }
        }
    }

    private func moveButton(_ direction: PTZMoveDirection, systemImage: String) -> some View {
        PTZMotionButton(title: "", systemImage: systemImage,
            accessibilityLabel: "\(target.name): Pan/Tilt \(direction.displayName)",
            onNudge: { beginInput(.ptzNudge(target.id, direction: direction,
                panSpeed: Int(panSpeed), tiltSpeed: Int(tiltSpeed))) },
            onPress: { beginInput(.ptzMove(target.id, direction: direction,
                panSpeed: Int(panSpeed), tiltSpeed: Int(tiltSpeed))) },
            onStop: { controller.stop($0) },
            onWindowDeactivated: { controller.endInteractiveControl() })
            .frame(width: 28, height: 28)
    }

    private var zoomRow: some View {
        HStack {
            zoomButton(.wide, title: "Zoom Out")
            zoomButton(.tele, title: "Zoom In")
        }
    }

    private func zoomButton(_ direction: PTZZoomDirection, title: String) -> some View {
        PTZMotionButton(title: title, accessibilityLabel: "\(target.name): \(title)",
            onNudge: { beginInput(.ptzZoomNudge(target.id, direction: direction, speed: Int(zoomSpeed))) },
            onPress: { beginInput(.ptzZoom(target.id, direction: direction, speed: Int(zoomSpeed))) },
            onStop: { controller.stop($0) },
            onWindowDeactivated: { controller.endInteractiveControl() })
            .fixedSize()
    }

    private func beginInput(_ command: StudioCommand) -> PTZController.MotionLease? {
        let result = dispatcher.execute(command)
        return result.error == nil ? controller.motionLease(for: target.id) : nil
    }

    /// How fast the pad and the zoom buttons drive the camera. Whole steps,
    /// as the camera takes them.
    @ViewBuilder
    private var speedSliders: some View {
        SettingsSliderRow(title: "Pan Speed", accessibilityLabel: "\(target.name) pan speed",
                          value: $panSpeed, range: 1...Double(VISCAPacket.maxPanSpeed), step: 1,
                          valueText: String(Int(panSpeed)), accessibilityValue: String(Int(panSpeed)))
        SettingsSliderRow(title: "Tilt Speed", accessibilityLabel: "\(target.name) tilt speed",
                          value: $tiltSpeed, range: 1...Double(VISCAPacket.maxTiltSpeed), step: 1,
                          valueText: String(Int(tiltSpeed)), accessibilityValue: String(Int(tiltSpeed)))
        SettingsSliderRow(title: "Zoom Speed", accessibilityLabel: "\(target.name) zoom speed",
                          value: $zoomSpeed, range: 0...Double(VISCAPacket.maxZoomSpeed), step: 1,
                          valueText: String(Int(zoomSpeed)), accessibilityValue: String(Int(zoomSpeed)))
    }

    // MARK: Presets

    /// The camera's eight preset slots: a saved one recalls, an empty one
    /// stores the current position.
    private var presetGrid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 88), spacing: 6)], spacing: 6) {
            ForEach(0..<8, id: \.self) { slot in
                presetButton(UInt8(slot))
            }
        }
    }

    private func presetButton(_ number: UInt8) -> some View {
        let preset = store.preset(number: number, forTargetID: target.id)
        let title: String = preset.map { "\($0.number): \($0.name)" } ?? "\(number)"
        return Button {
            if preset != nil {
                dispatcher.execute(.ptzRecallPreset(target.id, number: number))
            } else {
                let name = presetName.trimmingCharacters(in: .whitespacesAndNewlines)
                dispatcher.execute(.ptzStorePreset(target.id,
                                                   number: number,
                                                   name: name.isEmpty ? nil : name))
            }
        } label: {
            Text(title)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
        }
        .modifier(StudioGlassButtonStyle(prominent: false))
        .tint(preset == nil ? nil : .accentColor)
        .help(preset == nil
              ? "Save the camera's current position in slot \(number)."
              : "Move the camera to preset \(number).")
        .contextMenu {
            if preset != nil {
                Button("Remove Preset", role: .destructive) {
                    dispatcher.execute(.ptzRemovePreset(target.id, number: number))
                }
            }
        }
    }

    // MARK: Scene-linked recall (explicit opt-in, fires on Take to program)

    @ViewBuilder
    private var sceneRecallRows: some View {
        if let stagedSceneID, !presets.isEmpty {
            let link = recallLink
            Toggle(isOn: Binding(
                get: { link?.recallOnProgramEntry ?? false },
                set: { armed in
                    let preset = link?.presetNumber ?? presets[0].number
                    dispatcher.execute(.ptzSetSceneRecall(PTZSceneRecallLink(
                        id: link?.id ?? UUID(),
                        sceneID: stagedSceneID.rawValue,
                        targetID: target.id,
                        presetNumber: preset,
                        recallOnProgramEntry: armed)))
                })
            ) {
                SettingsRowLabel(title: "Recall Preset When Scene Goes Live",
                                 subtitle: "For the scene staged in Preview. The camera moves only when you take that scene to Program, never while you preview it.")
            }
            if let link {
                Picker("Preset", selection: Binding(
                    get: { link.presetNumber },
                    set: { number in
                        var updated = link
                        updated.presetNumber = number
                        dispatcher.execute(.ptzSetSceneRecall(updated))
                    })) {
                        ForEach(presets) { preset in
                            Text("\(preset.number): \(preset.name)").tag(preset.number)
                        }
                    }
                    .disabled(!link.recallOnProgramEntry)
                    .padding(.leading, 16)
            }
        }
    }
}

/// Add-target sheet: host/port/protocol/address, with the protocol's default
/// port pre-filled (52381; PTZOptics/AViPAS use 1259 UDP / 5678 TCP — the
/// operator overrides the port when configuring those).
private struct PTZTargetEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onSave: (PTZTarget) -> Void

    @State private var name = ""
    @State private var host = ""
    @State private var portText = ""
    @State private var kind: PTZProtocolKind = .viscaOverUDP
    @State private var cameraAddress: Int = 1

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Network Camera")
                .studioTextStyle(.headline)
            TextField("Name", text: $name, prompt: Text("Name, such as Stage Left"))
            TextField("Address", text: $host, prompt: Text("IP address or hostname"))
            Picker("Protocol", selection: $kind) {
                ForEach(PTZProtocolKind.allCases, id: \.self) { kind in
                    Text(kind.displayName).tag(kind)
                }
            }
            TextField("Port", text: $portText, prompt: Text("Port (\(String(kind.defaultPort)) if left empty)"))
            Stepper("VISCA Address: \(cameraAddress)", value: $cameraAddress, in: 1...7)
            Text("Stream sends serial-format VISCA commands, one per packet, without the Sony VISCA over IP header. Pan speed runs from 1 to 24 and tilt speed from 1 to 20. Presets use VISCA slots 0 to 89.")
                .studioTextStyle(.callout)
                .foregroundStyle(.studioSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Add") {
                    onSave(PTZTarget(
                        name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                        host: host.trimmingCharacters(in: .whitespacesAndNewlines),
                        port: UInt16(portText) ?? kind.defaultPort,
                        kind: kind,
                        cameraAddress: UInt8(cameraAddress)))
                    dismiss()
                }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          || host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 360)
    }
}
