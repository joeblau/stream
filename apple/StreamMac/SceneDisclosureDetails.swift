import StreamCore
import SwiftUI
import UniformTypeIdentifiers

struct SceneDisclosureDetails<Actions: View>: View {
    let scene: Scene
    let importImage: (URL, SceneID) async -> Void
    @ViewBuilder var actions: () -> Actions
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher
    @EnvironmentObject private var sceneStore: SceneStore
    @EnvironmentObject private var previewProgram: PreviewProgramModel
    @EnvironmentObject private var permissions: PermissionsManager
    @EnvironmentObject private var capturePool: CaptureSourcePool
    @FocusState private var focusedLayerID: LayerID?
    @State private var dropTarget: LayerID?
    @State private var picking = false
    @State private var fileKind = FileKind.image
    @State private var importError: String?

    private enum FileKind {
        case image, animatedImage, alphaVideo, movie
        var types: [UTType] {
            switch self {
            case .image: ImageAssetClassifier.allowedContentTypes
            case .animatedImage: [.gif, .png, .heic, .heif, .webP]
            case .alphaVideo, .movie: [.movie, .quickTimeMovie, .mpeg4Movie]
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Button(role: .destructive) {
                    dispatcher.execute(.deleteScene(scene.id))
                } label: {
                    actionIcon("trash")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Delete scene \(scene.name)")
                .help("Delete scene")
                .disabled(!dispatcher.canExecute(.deleteScene(scene.id)))
                Spacer(minLength: 0)
                Menu(content: actions) { Image(systemName: "ellipsis") }
                    .frame(width: 24, height: 24)
                    .studioInteractiveGlass(in: Circle())
                    .accessibilityLabel("Actions for \(scene.name)")
                    .help("Scene actions")
                Menu { addMenu } label: { Image(systemName: "plus") }
                    .frame(width: 24, height: 24)
                    .studioInteractiveGlass(in: Circle())
                    .accessibilityLabel("Add to \(scene.name)")
                    .help("Add to scene")
                    .disabled(sceneStore.isLocked(scene.id))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: false, vertical: true)

            Divider()

            if scene.layers.isEmpty {
                Text("No layers")
                    .studioTextStyle(.caption)
                    .foregroundStyle(.studioSecondary)
            }
            ForEach(scene.frontToBackLayers) { layer in
                layerRow(layer)
            }
        }
        .padding(10)
        .background { StudioCardSurface() }
        .fileImporter(isPresented: $picking, allowedContentTypes: fileKind.types) { result in
            if case .success(let url) = result {
                let kind = fileKind
                Task { await importFile(url, kind: kind) }
            }
        }
        .alert("Unable to Add Layer", isPresented: Binding(get: { importError != nil },
                                                           set: { if !$0 { importError = nil } })) {
            Button("OK") { importError = nil }
        } message: { Text(importError ?? "") }
    }

    private func actionIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .frame(width: 24, height: 24)
            .studioInteractiveGlass(in: Circle())
    }

    private func layerRow(_ layer: LayerNode) -> some View {
        let isSelected = previewProgram.stagedScene?.id == scene.id && sceneStore.selectedLayerIDs.contains(layer.id)
        let isLocked = sceneStore.isLocked(scene.id) || scene.isEffectivelyLocked(layer)
        let warning = missingReason(for: layer)
        return Button {
            selectLayer(layer)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: layer.payload.systemImage)
                    .foregroundStyle(layer.isVisible ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.studioSecondary))
                    .frame(width: 16)
                    .accessibilityHidden(true)
                Text(layer.name).lineLimit(1)
                if let warning {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                        .imageScale(.small)
                        .help(warning)
                        .accessibilityHidden(true)
                }
                Spacer(minLength: 0)
                if isLocked {
                    Image(systemName: "lock.fill")
                        .accessibilityHidden(true)
                }
                if !layer.isVisible {
                    Image(systemName: "eye.slash")
                        .accessibilityHidden(true)
                }
            }
            .studioTextStyle(.callout)
            .foregroundStyle(layer.isVisible ? AnyShapeStyle(Color.primary) : AnyShapeStyle(.studioSecondary))
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
            .background {
                if dropTarget == layer.id || isSelected {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.accentColor.opacity(0.16))
                }
            }
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(.plain)
        .focused($focusedLayerID, equals: layer.id)
        .focusEffectDisabled(true)
        .studioKeyboardFocusRing(isFocused: focusedLayerID == layer.id, cornerRadius: 8)
        .onKeyPress(.return) {
            selectLayer(layer)
            return .handled
        }
        .accessibilityLabel(layer.name)
        .accessibilityValue(layerAccessibilityValue(layer, isSelected: isSelected, isLocked: isLocked, warning: warning))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityActions {
            Button("Select") { selectLayer(layer) }
            if !isLocked {
                Button(layer.isVisible ? "Hide" : "Show") { toggleVisibility(layer) }
                if canMoveLayer(layer, offset: 1) {
                    Button("Move Forward") { moveLayer(layer, offset: 1) }
                }
                if canMoveLayer(layer, offset: -1) {
                    Button("Move Backward") { moveLayer(layer, offset: -1) }
                }
            }
        }
        .draggable("\(scene.id.rawValue.uuidString)/\(layer.id.rawValue.uuidString)")
        .dropDestination(for: String.self) { items, _ in
            guard !sceneStore.isLocked(scene.id), let item = items.first else { return false }
            let parts = item.split(separator: "/")
            guard parts.count == 2, parts[0] == scene.id.rawValue.uuidString,
                  let uuid = UUID(uuidString: String(parts[1])) else { return false }
            return dispatcher.execute(.reorderSceneLayer(LayerID(uuid), onto: layer.id, in: scene.id)).error == nil
        } isTargeted: { targeted in
            if targeted { dropTarget = layer.id }
            else if dropTarget == layer.id { dropTarget = nil }
        }
    }

    private func selectLayer(_ layer: LayerNode) {
        if previewProgram.stagedScene?.id == scene.id {
            sceneStore.selectedLayerIDs = [layer.id]
        }
    }

    private func toggleVisibility(_ layer: LayerNode) {
        guard !sceneStore.isLocked(scene.id), !scene.isEffectivelyLocked(layer) else { return }
        if previewProgram.stagedScene?.id == scene.id {
            dispatcher.execute(.setLayerVisibility(layer.id, visible: !layer.isVisible, in: scene.id))
        } else if let index = scene.layers.firstIndex(where: { $0.id == layer.id }) {
            var updated = scene
            updated.layers[index].isVisible.toggle()
            dispatcher.execute(.updateScene(updated))
        }
    }

    private func canMoveLayer(_ layer: LayerNode, offset: Int) -> Bool {
        guard !sceneStore.isLocked(scene.id), !scene.isEffectivelyLocked(layer),
              let index = scene.layers.firstIndex(where: { $0.id == layer.id }) else { return false }
        return scene.layers.indices.contains(index + offset)
    }

    private func moveLayer(_ layer: LayerNode, offset: Int) {
        guard !sceneStore.isLocked(scene.id), !scene.isEffectivelyLocked(layer),
              let index = scene.layers.firstIndex(where: { $0.id == layer.id }) else { return }
        let targetIndex = index + offset
        guard scene.layers.indices.contains(targetIndex) else { return }
        dispatcher.execute(.reorderSceneLayer(layer.id, onto: scene.layers[targetIndex].id, in: scene.id))
    }

    private func layerAccessibilityValue(_ layer: LayerNode, isSelected: Bool, isLocked: Bool, warning: String?) -> String {
        var parts = [layer.isVisible ? "Visible" : "Hidden"]
        if isLocked { parts.append("Locked") }
        if isSelected { parts.append("Selected") }
        if !layer.payload.isRenderable { parts.append("Not rendered") }
        if let warning { parts.append("Warning: \(warning)") }
        return parts.joined(separator: ", ")
    }

    private func missingReason(for layer: LayerNode) -> String? {
        switch layer.payload {
        case .camera where permissions.status(for: .camera) != .granted:
            return "Camera permission is not granted."
        case .screen where permissions.status(for: .screenCapture) == .unavailable:
            return permissions.repairAction(for: .screenCapture)?.message
        case .screen where permissions.status(for: .screenCapture) != .granted:
            return "Screen recording permission is not granted."
        case .camera, .screen, .syphon:
            guard let key = captureSourceKey(for: layer) else { return nil }
            return capturePool.problem(for: key) ?? capturePool.windowSizingNotice(for: key)
        case .media:
            guard let sourceID = layer.sourceID else {
                return "Media layer is not linked to a media source."
            }
            let status = capturePool.mediaStatus(for: sourceID)
            return status.phase == .error ? status.errorMessage : nil
        case .scene(let reference):
            return sceneStore.scenes.contains(where: { $0.id == reference.sceneID })
                ? nil : "Referenced scene is missing."
        default:
            return nil
        }
    }

    private func captureSourceKey(for layer: LayerNode) -> CaptureSourceKey? {
        let payload = layer.sourceID
            .flatMap { sceneStore.source(withID: $0) }?.payload
            ?? layer.payload
        switch payload {
        case .camera(let camera): return .camera(camera)
        case .screen(let screen): return .screen(screen)
        case .syphon(let syphon): return .syphon(syphon)
        default: return nil
        }
    }

    @ViewBuilder private var addMenu: some View {
        Section("Overlay") {
            Button("Text", systemImage: "textformat") { add(.text(TextSourcePayload(text: "Text"))) }
            Button("Shape", systemImage: "square.on.circle") { add(.shape(ShapeSourcePayload())) }
            Button("Animated Image…", systemImage: "photo.stack") { pick(.animatedImage) }
            Button("Alpha Video…", systemImage: "film.stack") { pick(.alphaVideo) }
        }
        Section("Layer") {
            Button("Camera", systemImage: "video") { add(.camera(CameraSourcePayload())) }
            Button("Screen", systemImage: "display") { add(.screen(ScreenSourcePayload())) }
            Button("Image…", systemImage: "photo") { pick(.image) }
            Button("Media…", systemImage: "play.rectangle") { pick(.movie) }
            Button("Browser", systemImage: "globe") { add(.web(WebSourcePayload())) }
            Button("Timer", systemImage: "timer") { add(.text(TextSourcePayload(timer: TimerOverlayConfiguration()))) }
            Button("Ticker", systemImage: "text.line.first.and.arrowtriangle.forward") {
                add(.text(TextSourcePayload(text: "Announcements", ticker: TickerOverlayConfiguration())))
            }
            Menu("Existing Source", systemImage: "square.stack") {
                ForEach(sceneStore.sources) { source in
                    Button(source.name) { add(source.payload, sourceID: source.id) }
                        .disabled(!source.payload.isRenderable)
                }
            }
            .disabled(sceneStore.sources.isEmpty)
            Menu("Scene", systemImage: "rectangle.stack") {
                ForEach(sceneStore.scenes.filter { $0.id != scene.id }) { other in
                    let payload = LayerPayload.scene(SceneReferencePayload(sceneID: other.id))
                    Button(other.name) { add(payload) }
                        .disabled(!dispatcher.canExecute(.insertSceneLayer(payload, sourceID: nil, in: scene.id)))
                }
            }
            .disabled(sceneStore.scenes.count < 2)
        }
    }

    private func add(_ payload: LayerPayload, sourceID: SourceDefinitionID? = nil) {
        dispatcher.execute(.insertSceneLayer(payload, sourceID: sourceID, in: scene.id))
    }

    private func pick(_ kind: FileKind) {
        fileKind = kind
        picking = true
    }

    private func importFile(_ url: URL, kind: FileKind) async {
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        switch kind {
        case .image:
            await importImage(url, scene.id)
            return
        case .animatedImage:
            if case .failure(let error) = MediaOverlayClassifier.probeAnimatedImage(url: url) {
                importError = error.message
                return
            }
        case .alphaVideo:
            if case .failure(let error) = await MediaOverlayClassifier.probeAlphaVideo(url: url) {
                importError = error.message
                return
            }
        case .movie: break
        }
        guard let payload = MediaSourceFactory.payload(forPickedFile: url) else {
            importError = "Studio could not open the selected file."
            return
        }
        add(.media(payload))
    }
}
