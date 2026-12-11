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
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Button(role: .destructive) {
                    dispatcher.execute(.deleteScene(scene.id))
                } label: {
                    actionIcon("xmark")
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
                Text("No layers").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(scene.frontToBackLayers) { layer in
                HStack(spacing: 6) {
                    Image(systemName: layer.payload.systemImage).frame(width: 16)
                    Text(layer.name).lineLimit(1)
                    Spacer(minLength: 0)
                    if layer.isLocked { Image(systemName: "lock.fill") }
                    if !layer.isVisible { Image(systemName: "eye.slash") }
                }
                .font(.callout)
                .foregroundStyle(layer.isVisible ? Color.primary : .secondary)
                .padding(.vertical, 2)
                .background {
                    if dropTarget == layer.id || (previewProgram.stagedScene?.id == scene.id && sceneStore.selectedLayerIDs.contains(layer.id)) {
                        RoundedRectangle(cornerRadius: 4).fill(Color.accentColor.opacity(0.16))
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    if previewProgram.stagedScene?.id == scene.id { sceneStore.selectedLayerIDs = [layer.id] }
                }
                .draggable("\(scene.id.rawValue.uuidString)/\(layer.id.rawValue.uuidString)")
                .dropDestination(for: String.self) { items, _ in
                    guard let item = items.first else { return false }
                    let parts = item.split(separator: "/")
                    guard parts.count == 2, parts[0] == scene.id.rawValue.uuidString,
                          let uuid = UUID(uuidString: String(parts[1])) else { return false }
                    return dispatcher.execute(.reorderSceneLayer(LayerID(uuid), onto: layer.id, in: scene.id)).error == nil
                } isTargeted: { targeted in
                    if targeted { dropTarget = layer.id }
                    else if dropTarget == layer.id { dropTarget = nil }
                }
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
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

    @ViewBuilder private var addMenu: some View {
        Section("Overlay") {
            Button("Text") { add(.text(TextSourcePayload(text: "Text"))) }
            Button("Shape") { add(.shape(ShapeSourcePayload())) }
            Button("Animated Image…") { pick(.animatedImage) }
            Button("Alpha Video…") { pick(.alphaVideo) }
        }
        Section("Layer") {
            Button("Camera") { add(.camera(CameraSourcePayload())) }
            Button("Screen") { add(.screen(ScreenSourcePayload())) }
            Button("Image…") { pick(.image) }
            Button("Media…") { pick(.movie) }
            Button("Browser") { add(.web(WebSourcePayload())) }
            Button("Timer") { add(.text(TextSourcePayload(timer: TimerOverlayConfiguration()))) }
            Button("Ticker") { add(.text(TextSourcePayload(text: "Announcements", ticker: TickerOverlayConfiguration()))) }
            Menu("Existing Source") {
                ForEach(sceneStore.sources) { source in
                    Button(source.name) { add(source.payload, sourceID: source.id) }
                        .disabled(!source.payload.isRenderable)
                }
            }
            .disabled(sceneStore.sources.isEmpty)
            Menu("Scene") {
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
