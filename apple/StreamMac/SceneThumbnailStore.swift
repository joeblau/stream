import AppKit
import SwiftUI

struct SceneThumbnailRequest: Equatable, Sendable {
    let scenes: [Scene]
    let canvasSize: CGSize
}

@MainActor
final class SceneThumbnailStore: ObservableObject {
    @Published private(set) var images: [SceneID: NSImage] = [:]
    private let worker = SceneThumbnailWorker()

    func refresh(_ request: SceneThumbnailRequest, frames: SourceFrameLookup) async {
        let scenes = Dictionary(uniqueKeysWithValues: request.scenes.map { ($0.id, $0) })
        let overlays = ProjectOverlayStore.shared.snapshot()
        let payloads = SourcePayloadStore.shared.snapshot()
        await worker.retainScenes(Set(scenes.keys))
        var updated: [SceneID: NSImage] = [:]
        for scene in request.scenes {
            guard !Task.isCancelled else { return }
            if let image = await worker.render(scene, request.canvasSize, frames, scenes, overlays, payloads) {
                updated[scene.id] = NSImage(cgImage: image, size: .zero)
            }
        }
        guard !Task.isCancelled else { return }
        images = updated
    }
}

private actor SceneThumbnailWorker {
    private let renderer = SceneRenderer()

    private struct Snapshot {
        let fingerprint: Int
        let missingSources: Int
        let image: CGImage
    }
    private var snapshots: [SceneID: Snapshot] = [:]

    func retainScenes(_ ids: Set<SceneID>) {
        snapshots = snapshots.filter { ids.contains($0.key) }
    }

    func render(_ scene: Scene, _ canvas: CGSize, _ frames: SourceFrameLookup,
                _ scenes: [SceneID: Scene], _ overlays: OverlayContext,
                _ payloads: [SourceDefinitionID: LayerPayload]) -> CGImage? {
        let layers = SceneGraph.flattenedVisibleLayers(of: scene, in: scenes) + overlays.overlays(for: scene)
        var fingerprint = Hasher()
        fingerprint.combine(scene)
        fingerprint.combine(canvas.width)
        fingerprint.combine(canvas.height)
        fingerprint.combine(overlays)
        var missing = 0
        for layer in layers {
            let payload = layer.sourceID.flatMap { payloads[$0] } ?? layer.payload
            fingerprint.combine(layer)
            fingerprint.combine(payload)
            switch payload {
            case .camera(let camera):
                if frames.camera(.camera(camera)) == nil { missing += 1 }
            case .screen(let screen):
                if frames.screen(.screen(screen)) == nil { missing += 1 }
            case .syphon(let syphon):
                if frames.screen(.syphon(syphon)) == nil { missing += 1 }
            case .media:
                if let id = layer.sourceID, frames.media?(.media(id)) == nil { missing += 1 }
            default: break
            }
        }
        let key = fingerprint.finalize()
        if let previous = snapshots[scene.id], previous.fingerprint == key,
           previous.missingSources < missing {
            return previous.image
        }
        guard let image = renderer.thumbnail(scene: scene, canvasSize: canvas, frames: frames,
                scenes: scenes, overlays: overlays, payloads: payloads) else { return nil }
        snapshots[scene.id] = Snapshot(fingerprint: key, missingSources: missing, image: image)
        return image
    }
}
