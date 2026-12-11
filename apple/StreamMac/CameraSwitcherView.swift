import AVFoundation
import CoreImage
import SwiftUI

/// C01 (issue #76): the camera source UI — a thumbnail switcher strip plus
/// the camera-source registry section for the Sources inspector, mirroring
/// C02's screen-source surfaces.
///
/// `CameraSwitcherView` is a horizontal strip embedded in the studio window
/// (above the canvas monitors): one tile per registered camera source,
/// showing the LIVE frame while its capture runs and the device icon
/// otherwise, plus one tile per connected-but-unregistered device so a
/// hot-plugged camera appears immediately (DeviceMonitor publishes it).
/// Clicking a tile assigns that camera to the selected camera layer — a
/// rebind that keeps the layer's transform, so framing is preserved — or,
/// with no camera layer selected, adds a new camera layer bound to the
/// source (fullscreen when the scene has no camera yet, PIP otherwise).
/// Every assignment routes through the dispatcher's `.updateScene`, so it is
/// undoable and lands on the staged scene like any other layer edit.
///
/// `CameraSourcesSectionView` manages the registry entries themselves
/// (add/rename/retarget/remove) with the pool's per-source capture status
/// (capturing / idle / error, keyed by payload identity — the same key
/// capture demand uses).
struct CameraSwitcherView: View {
    @EnvironmentObject private var sceneStore: SceneStore
    @EnvironmentObject private var previewProgram: PreviewProgramModel
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher
    @EnvironmentObject private var capturePool: CaptureSourcePool
    @EnvironmentObject private var deviceMonitor: DeviceMonitor

    private var cameraSources: [SourceDefinition] {
        sceneStore.sources.filter { $0.payload.isCamera }
    }

    /// Connected devices no registry camera source pins — hot-plugged
    /// cameras the user can register straight from the strip.
    private var unregisteredDevices: [AVCaptureDevice] {
        let pinned = Set(cameraSources.compactMap { source -> String? in
            guard case .camera(let payload) = source.payload else { return nil }
            return payload.deviceID
        })
        return deviceMonitor.videoDevices.filter { !pinned.contains($0.uniqueID) }
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(cameraSources) { source in
                    CameraSourceTile(source: source) {
                        assign(source)
                    }
                }
                ForEach(unregisteredDevices, id: \.uniqueID) { device in
                    UnregisteredDeviceTile(device: device) {
                        let source = sceneStore.addSource(SourceDefinition(
                            name: device.localizedName,
                            payload: .camera(CameraSourcePayload(deviceID: device.uniqueID))))
                        assign(source)
                    }
                }
                if cameraSources.isEmpty, unregisteredDevices.isEmpty {
                    Label("No camera connected", systemImage: "video.slash")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help(ContinuitySetupGuidance.emptyStateHint)
                        .frame(height: 72)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .frame(maxWidth: .infinity)
    }

    /// The switcher's selection semantics: a selected camera layer takes the
    /// new source in place (sourceID + payload swap; transform untouched, so
    /// framing survives the camera change); otherwise a new camera layer
    /// bound to the source lands at the front and becomes the selection.
    private func assign(_ source: SourceDefinition) {
        guard var scene = previewProgram.stagedScene else { return }
        if let index = scene.layers.firstIndex(where: {
            sceneStore.selectedLayerIDs.contains($0.id) && $0.payload.isCamera
        }) {
            scene.layers[index].sourceID = source.id
            scene.layers[index].payload = source.payload
        } else {
            var layer = scene.layers.contains(where: { $0.payload.isCamera })
                ? LayerNode.cameraPIP(corner: .bottomRight, scale: 0.28, sourceID: source.id)
                : LayerNode.fullscreenCamera(sourceID: source.id)
            layer.name = source.name
            layer.payload = source.payload
            scene.layers.append(layer)
            sceneStore.selectedLayerIDs = [layer.id]
        }
        dispatcher.execute(.updateScene(scene))
    }
}

/// One camera-source tile in the switcher: live thumbnail while capturing,
/// device icon otherwise, with the C10 per-source health badge (capturing /
/// idle / error) the capture pool publishes for the source's payload key.
/// C05: iPhone/iPad devices carry their connection badge (Continuity / Desk
/// View / USB), a suspended feed shows a paused overlay, and Continuity
/// devices get the capability-gated effects menu.
private struct CameraSourceTile: View {
    let source: SourceDefinition
    let onSelect: () -> Void

    @EnvironmentObject private var capturePool: CaptureSourcePool
    @EnvironmentObject private var deviceMonitor: DeviceMonitor

    private var key: CaptureSourceKey? {
        guard case .camera(let payload) = source.payload else { return nil }
        return .camera(payload)
    }

    /// The physical device this source pins (nil for the system default).
    private var device: AVCaptureDevice? {
        guard case .camera(let payload) = source.payload,
              let deviceID = payload.deviceID else { return nil }
        return AVCaptureDevice(uniqueID: deviceID)
    }

    private var problem: String? {
        key.flatMap { capturePool.problem(for: $0) }
    }

    private var isCapturing: Bool {
        key.map { capturePool.activeSources.contains($0) } ?? false
    }

    /// C05: the pinned device's feed is suspended (iPhone locked / paused).
    private var isSuspended: Bool {
        guard case .camera(let payload) = source.payload,
              let deviceID = payload.deviceID else { return false }
        return deviceMonitor.suspendedCameraIDs.contains(deviceID)
    }

    var body: some View {
        Button(action: onSelect) {
            VStack(spacing: 4) {
                ZStack(alignment: .bottomTrailing) {
                    thumbnail
                    statusBadge
                        .padding(4)
                }
                Text(source.name)
                    .font(.caption)
                    .lineLimit(1)
                    .frame(maxWidth: 96)
                if let badge = device?.streamCameraKind.badge {
                    Text(badge)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .buttonStyle(.plain)
        .help(problem ?? (isCapturing ? "Capturing — click to use \(source.name)"
                                      : "Click to use \(source.name)"))
        .contextMenu {
            // Capability gate: effects only exist for Continuity-family
            // devices (Center Stage / Portrait / Studio Light).
            if let device, device.streamCameraKind.isAppleMobileDevice {
                ContinuityEffectsMenuContent(device: device)
            }
        }
    }

    @ViewBuilder
    private var thumbnail: some View {
        if let key, isCapturing {
            LiveCameraThumbnail(key: key)
        } else {
            ZStack {
                Image(systemName: device?.streamCameraKind.iconName ?? "video.fill")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                if isSuspended {
                    Image(systemName: "pause.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.orange)
                }
            }
            .frame(width: 96, height: 54)
            .background(.quaternary)
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        if problem != nil {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .imageScale(.small)
        } else if isCapturing {
            Circle()
                .fill(.green)
                .frame(width: 8, height: 8)
        }
    }
}

/// A tile for a connected camera with no registry source yet: one click
/// registers it (named after the device) and assigns it like any other tile.
/// C05: iPhone/iPad devices show the phone icon and their connection badge.
private struct UnregisteredDeviceTile: View {
    let device: AVCaptureDevice
    let onAdd: () -> Void

    var body: some View {
        Button(action: onAdd) {
            VStack(spacing: 4) {
                ZStack(alignment: .bottomTrailing) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4]))
                            .foregroundStyle(.secondary)
                        Image(systemName: device.streamCameraKind.iconName)
                            .font(.title2)
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "plus.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(4)
                }
                .frame(width: 96, height: 54)
                Text(device.localizedName)
                    .font(.caption)
                    .lineLimit(1)
                    .frame(maxWidth: 96)
                if let badge = device.streamCameraKind.badge {
                    Text(badge)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .buttonStyle(.plain)
        .help("Add \(device.streamSourceDisplayName) as a camera source — \(device.streamFormatSummary)")
    }
}

/// The switcher's live tile content: pulls the source's OWN latest frame
/// from the pool's keyed providers a few times a second (never another
/// source's pixels — an unkeyed read would show the wrong camera) and
/// mirrors it like the compositor does. Falls back to the device icon
/// whenever the capture has no fresh frame.
private struct LiveCameraThumbnail: View {
    let key: CaptureSourceKey

    @State private var image: CGImage?
    private let timer = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()
    private static let ciContext = CIContext()

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "video.fill")
                    .font(.title2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 96, height: 54)
        .background(.quaternary)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .onReceive(timer) { _ in refresh() }
        .onAppear(perform: refresh)
    }

    private func refresh() {
        guard let frame = SourceFrameProviders.shared.cameraFrame(for: key) else {
            image = nil
            return
        }
        let orientation: CGImagePropertyOrientation =
            frame.position == .front ? .upMirrored : .up
        let ciImage = CIImage(cvPixelBuffer: frame.buffer).oriented(orientation)
        image = Self.ciContext.createCGImage(ciImage, from: ciImage.extent)
    }
}

/// C01 (issue #76): Sources › Cameras in Settings — the camera-source
/// registry as one grouped-form section. Each camera source is a row with
/// the pool's live capture status, Rename and Remove, and beneath it the
/// device it uses (changing it relinks through the S05 registry path, so
/// every bound layer follows). Add offers the system default camera and
/// every connected device (built-in, USB, and virtual cameras — everything
/// `DeviceMonitor.videoDevices` exposes).
///
/// C05 (issue #105): the Add menu groups iPhone/iPad devices (Continuity,
/// Desk View, wired USB) under their own heading with an explicit connection
/// badge, the footer says how to connect one while none is, rows describe a
/// suspended Continuity feed honestly, and Continuity devices carry the
/// capability-gated effects menu (Center Stage toggle; Portrait/Studio Light
/// state pointing at Control Center).
struct CameraSourcesSectionView: View {
    @EnvironmentObject private var sceneStore: SceneStore
    @EnvironmentObject private var controller: StreamController
    @EnvironmentObject private var deviceMonitor: DeviceMonitor

    @State private var renameTarget: SourceDefinition?
    @State private var draftName = ""

    private var cameraSources: [SourceDefinition] {
        sceneStore.sources.filter { $0.payload.isCamera }
    }

    /// C05: connected iPhone/iPad-sourced devices (Continuity, Desk View,
    /// USB) — the "iPhone & iPad" group of the Add menu.
    private var mobileDevices: [AVCaptureDevice] {
        deviceMonitor.videoDevices.filter { $0.streamCameraKind.isAppleMobileDevice }
    }

    private var otherDevices: [AVCaptureDevice] {
        deviceMonitor.videoDevices.filter { !$0.streamCameraKind.isAppleMobileDevice }
    }

    /// A camera's own rows sit in from its name, level with the title beside
    /// the icon tile.
    private var subRowInset: CGFloat { StudioSettingsMetrics.rowTile + 10 }

    private func addSource(for device: AVCaptureDevice) {
        sceneStore.addSource(SourceDefinition(
            name: device.localizedName,
            payload: .camera(CameraSourcePayload(deviceID: device.uniqueID))))
    }

    private func beginRename(_ source: SourceDefinition) {
        draftName = source.name
        renameTarget = source
    }

    /// Points a source at another camera (nil = the system default). The
    /// registry relink moves every layer bound to the source with it.
    private func relink(_ source: SourceDefinition, toDeviceID deviceID: String?) {
        sceneStore.relinkSource(source.id, to: .camera(CameraSourcePayload(deviceID: deviceID)))
    }

    var body: some View {
        SettingsSection("Cameras", footer: footer) {
            if cameraSources.isEmpty {
                SettingsEmptyRow("No cameras yet.")
            }
            ForEach(cameraSources) { source in
                sourceRows(source)
            }
            LabeledContent("Add Camera") {
                addMenu
            }
            .alert("Rename Source", isPresented: renamePresented) {
                TextField("Name", text: $draftName)
                Button("Rename") {
                    if let renameTarget {
                        let trimmed = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            sceneStore.renameSource(renameTarget.id, to: trimmed)
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }

    /// What a camera source is, then — only while it applies — how to get an
    /// iPhone, iPad or DSLR to show up in the Add menu.
    private var footer: String {
        var sentences = [
            "Cameras you add here can be used in any scene. A camera captures only while a visible layer uses it, and choosing a different device changes the camera in every layer that uses it."
        ]
        // C05 (issue #105): with no iPhone or iPad connected, say HOW to add
        // one instead of leaving an empty group.
        if mobileDevices.isEmpty {
            sentences.append("To use an iPhone or iPad, connect it over USB and tap Trust on the unlocked device, or use Continuity Camera: sign in to the same Apple Account, turn on Wi-Fi and Bluetooth, and turn on Continuity Camera in iPhone Settings › General › AirPlay & Continuity.")
        }
        // C08 (issue #162): with no external capture hardware connected, say
        // HOW a DSLR/mirrorless becomes a camera here — PTP/tether modes
        // never enumerate, so the menu would otherwise look like the camera
        // is unsupported.
        if otherDevices.allSatisfy({ $0.streamCameraKind == .builtIn }) {
            sentences.append("To use a DSLR or mirrorless camera, switch it to its USB webcam or streaming mode, or connect its HDMI output through a capture card. Tethering and PC remote modes don't appear as cameras on macOS.")
        }
        return sentences.joined(separator: " ")
    }

    // MARK: - Add

    private var addMenu: some View {
        Menu("Choose…") {
            Button("System Default Camera") {
                sceneStore.addSource(SourceDefinition(
                    name: "Camera", payload: .camera(CameraSourcePayload())))
            }
            // C05 (issue #105): iPhone/iPad devices group first with their
            // connection badge; the group stays when none is connected.
            Section("iPhone & iPad") {
                if mobileDevices.isEmpty {
                    Text("None Connected")
                } else {
                    ForEach(mobileDevices, id: \.uniqueID) { device in
                        Button(device.streamSourceDisplayName) {
                            addSource(for: device)
                        }
                    }
                }
            }
            Section("Cameras") {
                if otherDevices.isEmpty {
                    Text("None Connected")
                }
                ForEach(otherDevices, id: \.uniqueID) { device in
                    Button(device.streamSourceDisplayName) {
                        addSource(for: device)
                    }
                }
            }
        }
        .fixedSize()
        .accessibilityLabel("Add Camera")
    }

    // MARK: - Rows

    /// One camera source: its name and state with Rename and Remove, then
    /// its device, its video effects (iPhone and iPad only) and any capture
    /// problem as rows of its own.
    @ViewBuilder
    private func sourceRows(_ source: SourceDefinition) -> some View {
        let device = captureDevice(for: source)
        LabeledContent {
            HStack(spacing: 8) {
                Button("Rename…") { beginRename(source) }
                    .accessibilityLabel("Rename \(source.name)")
                Button("Remove", role: .destructive) {
                    sceneStore.removeSource(source.id)
                }
                .accessibilityLabel("Remove \(source.name)")
            }
        } label: {
            SettingsRowLabel(title: source.name, subtitle: summary(for: source, device: device),
                             systemImage: device?.streamCameraKind.iconName ?? "video.fill", tint: .blue)
        }
        .contextMenu {
            Button("Rename…") { beginRename(source) }
            Menu("Change Camera") {
                Button("System Default Camera") { relink(source, toDeviceID: nil) }
                ForEach(deviceMonitor.videoDevices, id: \.uniqueID) { device in
                    Button(device.streamSourceDisplayName) { relink(source, toDeviceID: device.uniqueID) }
                }
            }
            // C05: Continuity-family devices expose the capability-gated
            // effects (Center Stage toggle; Portrait/Studio Light state).
            if let device, device.streamCameraKind.isAppleMobileDevice {
                Divider()
                ContinuityEffectsMenuContent(device: device)
            }
            Divider()
            Button("Remove Source", role: .destructive) {
                sceneStore.removeSource(source.id)
            }
        }

        devicePicker(for: source, device: device)
            .padding(.leading, subRowInset)

        if let device, device.streamCameraKind.isAppleMobileDevice {
            LabeledContent {
                Menu("Options") {
                    ContinuityEffectsMenuContent(device: device)
                }
                .fixedSize()
                .accessibilityLabel("Video effects for \(source.name)")
            } label: {
                SettingsRowLabel(title: "Video Effects",
                                 subtitle: "Center Stage, Portrait and Studio Light.")
            }
            .padding(.leading, subRowInset)
        }

        if case .error(let message) = status(for: source) {
            SettingsNotice(message)
                .padding(.leading, subRowInset)
        }
    }

    /// The camera a source uses. A pinned camera that isn't connected stays
    /// listed, so the row never shows an empty choice.
    private func devicePicker(for source: SourceDefinition, device: AVCaptureDevice?) -> some View {
        let pinnedID = pinnedDeviceID(for: source)
        return Picker(selection: Binding(
            get: { pinnedID ?? "" },
            set: { relink(source, toDeviceID: $0.isEmpty ? nil : $0) }
        )) {
            Text("System Default Camera").tag("")
            ForEach(deviceMonitor.videoDevices, id: \.uniqueID) { device in
                Text(device.streamSourceDisplayName).tag(device.uniqueID)
            }
            if let pinnedID, !deviceMonitor.videoDevices.contains(where: { $0.uniqueID == pinnedID }) {
                Text(device?.streamSourceDisplayName ?? "Not Connected").tag(pinnedID)
            }
        } label: {
            // C08: virtual cameras and capture cards carry their caveat (the
            // feed comes from software / from whatever HDMI source is attached).
            SettingsRowLabel(title: "Device", subtitle: device?.streamCameraKind.hint)
        }
        .accessibilityLabel("\(source.name) device")
        .help("Use a different camera for “\(source.name)”. Every layer that uses it follows.")
    }

    // MARK: - Status

    private enum SourceStatus {
        case capturing, idle, error(String)
    }

    /// The pool's live view of this source, keyed by its payload identity —
    /// the same key capture demand uses, so a status here always matches what
    /// the pool is actually doing.
    private func status(for source: SourceDefinition) -> SourceStatus {
        guard case .camera(let payload) = source.payload else { return .idle }
        let key = CaptureSourceKey.camera(payload)
        if controller.capturePool.activeSources.contains(key) {
            return .capturing
        }
        if let message = controller.capturePool.sourceErrors[key] {
            return .error(message)
        }
        return .idle
    }

    // MARK: - Descriptions

    /// The device identifier a source pins (nil for the system default).
    private func pinnedDeviceID(for source: SourceDefinition) -> String? {
        guard case .camera(let payload) = source.payload else { return nil }
        return payload.deviceID
    }

    /// The physical device a source pins (nil for the system default or a
    /// device that no longer resolves).
    private func captureDevice(for source: SourceDefinition) -> AVCaptureDevice? {
        pinnedDeviceID(for: source).flatMap { AVCaptureDevice(uniqueID: $0) }
    }

    /// The line under a camera's name: its state, then the format it
    /// delivers. The device itself is named in the row beneath.
    private func summary(for source: SourceDefinition, device: AVCaptureDevice?) -> String {
        let state: String
        switch status(for: source) {
        case .capturing: state = "Capturing"
        case .idle: state = "Idle"
        case .error: state = "Unavailable"
        }
        // The system default camera resolves only when capture starts.
        guard pinnedDeviceID(for: source) != nil else { return state }
        guard let device else { return "Not connected" }
        // C05: an honest paused state for a suspended Continuity feed (iPhone
        // locked / paused in Control Center).
        if device.isSuspended {
            return "Feed paused. Unlock the device to resume."
        }
        return "\(state) · \(device.streamFormatSummary)"
    }

    // MARK: - Rename alert

    private var renamePresented: Binding<Bool> {
        Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } })
    }
}

extension AVCaptureDevice {
    /// C01: the device's highest-resolution format and its peak frame rate,
    /// plus whether the device carries muxed (embedded) audio — the format
    /// exposure issue #76 asks the source UI to show.
    ///
    /// C08 (issue #162): only real VIDEO formats compete for "best". A wired
    /// iPhone/iPad mixes muxed (screen+audio) formats into `formats` — those
    /// report 0×0 dimensions and a muxed-only device would render as
    /// "0×0 · up to 0 fps" — and capture devices can expose formats whose
    /// frame-rate ranges are empty or degenerate, so a 0 fps reading is
    /// omitted rather than shown as "up to 0 fps".
    var streamFormatSummary: String {
        let videoFormats = formats.filter {
            CMFormatDescriptionGetMediaType($0.formatDescription) == kCMMediaType_Video
        }
        guard let best = videoFormats.max(by: { Self.streamPixelArea(of: $0) < Self.streamPixelArea(of: $1) })
        else { return "Video device" }
        let dimensions = CMVideoFormatDescriptionGetDimensions(best.formatDescription)
        let maxFPS = best.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
        var summary = "\(dimensions.width)×\(dimensions.height)"
        if maxFPS > 0 {
            summary += " · up to \(Int(maxFPS.rounded())) fps"
        }
        let hasMuxedAudio = formats.contains {
            CMFormatDescriptionGetMediaType($0.formatDescription) == kCMMediaType_Muxed
        }
        if hasMuxedAudio {
            summary += " · embedded audio"
        }
        return summary
    }

    private static func streamPixelArea(of format: AVCaptureDevice.Format) -> Int {
        let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        return Int(dimensions.width) * Int(dimensions.height)
    }
}
