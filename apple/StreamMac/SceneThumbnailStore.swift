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
        let activeIDs = Set(scenes.keys)
        await worker.retainScenes(activeIDs)
        var changed = images.keys.contains { !activeIDs.contains($0) }
        var updated = images.filter { activeIDs.contains($0.key) }
        for scene in request.scenes {
            guard !Task.isCancelled else { return }
            if let result = await worker.render(scene, request.canvasSize, frames, scenes, overlays, payloads),
               result.changed || updated[scene.id] == nil {
                updated[scene.id] = NSImage(cgImage: result.image, size: .zero)
                changed = true
            }
        }
        guard !Task.isCancelled, changed else { return }
        images = updated
    }
}

actor SceneThumbnailWorker {
    private let renderer = SceneRenderer()

    private struct Snapshot {
        let fingerprint: Int
        let missingSources: Int
        let hasLiveSources: Bool
        let renderedAt: TimeInterval
        let image: CGImage
    }
    private var snapshots: [SceneID: Snapshot] = [:]

    func retainScenes(_ ids: Set<SceneID>) {
        snapshots = snapshots.filter { ids.contains($0.key) }
    }

    func render(_ scene: Scene, _ canvas: CGSize, _ frames: SourceFrameLookup,
                _ scenes: [SceneID: Scene], _ overlays: OverlayContext,
                _ payloads: [SourceDefinitionID: LayerPayload], refreshInterval: TimeInterval? = nil) -> (image: CGImage, changed: Bool)? {
        let layers = SceneGraph.flattenedVisibleLayers(of: scene, in: scenes) + overlays.overlays(for: scene)
        var fingerprint = Hasher()
        fingerprint.combine(scene)
        fingerprint.combine(canvas.width)
        fingerprint.combine(canvas.height)
        fingerprint.combine(overlays)
        if case .image(let background) = scene.background {
            fingerprint.combine(ImageLayerImageStore.shared.image(for: background).map(ObjectIdentifier.init))
        }
        var missing = 0
        var hasLiveSources = false
        for layer in layers {
            let payload = layer.sourceID.flatMap { payloads[$0] } ?? layer.payload
            fingerprint.combine(layer)
            fingerprint.combine(payload)
            switch payload {
            case .image(let image):
                // A library image can finish decoding after the first thumbnail render.
                fingerprint.combine(ImageLayerImageStore.shared.image(for: image).map(ObjectIdentifier.init))
            case .camera(let camera):
                hasLiveSources = true
                if frames.camera(.camera(camera)) == nil { missing += 1 }
            case .screen(let screen):
                hasLiveSources = true
                if frames.screen(.screen(screen)) == nil { missing += 1 }
            case .syphon(let syphon):
                hasLiveSources = true
                if frames.screen(.syphon(syphon)) == nil { missing += 1 }
            case .media:
                hasLiveSources = true
                if let id = layer.sourceID, frames.media?(.media(id)) == nil { missing += 1 }
            default: break
            }
        }
        let key = fingerprint.finalize()
        let now = ProcessInfo.processInfo.systemUptime
        if let previous = snapshots[scene.id], previous.fingerprint == key {
            // Static scenes never need periodic re-rendering; live scenes skip
            // re-rendering when more sources went missing or within 4 seconds.
            if (refreshInterval == nil && !hasLiveSources) || previous.missingSources < missing
                || (previous.missingSources == missing && now - previous.renderedAt < (refreshInterval ?? 4.0)) {
                return (previous.image, false)
            }
        }
        let thumbCanvas = Self.thumbnailCanvas(for: canvas)
        guard let image = autoreleasepool(invoking: {
            renderer.thumbnail(scene: scene, canvasSize: thumbCanvas, frames: frames,
                               scenes: scenes, overlays: overlays, payloads: payloads)
        }) else { return nil }
        snapshots[scene.id] = Snapshot(fingerprint: key, missingSources: missing,
                                       hasLiveSources: hasLiveSources, renderedAt: now, image: image)
        return (image, true)
    }

    func deckImages(ids: Set<UUID>, programID: SceneID?, programImage: CGImage?,
                    scenes: [SceneID: Scene], canvas: CGSize, frames: SourceFrameLookup,
                    overlays: OverlayContext, payloads: [SourceDefinitionID: LayerPayload]) -> [String: Data] {
        retainScenes(Set(ids.map { SceneID($0) }))
        var images: [String: Data] = [:]
        for uuid in ids {
            guard !Task.isCancelled, let scene = scenes[SceneID(uuid)] else { continue }
            let onProgram = scene.id == programID
            let frame = (onProgram ? programImage : nil)
                ?? render(scene, canvas, frames, scenes, overlays, payloads, refreshInterval: 1)?.image
            guard let frame, let bitmap = CGContext(data: nil, width: 144, height: 144, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { continue }
            let bounds = CGRect(x: 0, y: 0, width: 144, height: 144)
            bitmap.setFillColor(CGColor(gray: 0.06, alpha: 1))
            bitmap.fill(bounds)
            let scale = min(144 / CGFloat(frame.width), 112 / CGFloat(frame.height))
            let size = CGSize(width: CGFloat(frame.width) * scale, height: CGFloat(frame.height) * scale)
            bitmap.interpolationQuality = .medium
            bitmap.draw(frame, in: CGRect(x: (144 - size.width) / 2, y: 32 + (112 - size.height) / 2,
                                          width: size.width, height: size.height))
            if onProgram {
                bitmap.setStrokeColor(CGColor(red: 0.95, green: 0.25, blue: 0.25, alpha: 1))
                bitmap.setLineWidth(4)
                bitmap.stroke(bounds.insetBy(dx: 2, dy: 2))
            }
            if let image = bitmap.makeImage() {
                images[uuid.uuidString.lowercased()] = NSBitmapImageRep(cgImage: image)
                    .representation(using: .jpeg, properties: [.compressionFactor: 0.75])
            }
        }
        return images
    }

    private static func thumbnailCanvas(for canvas: CGSize) -> CGSize {
        let maxEdge: CGFloat = 384
        let longest = max(canvas.width, canvas.height)
        guard longest > maxEdge else { return canvas }
        let scale = maxEdge / longest
        return CGSize(width: max(16, (canvas.width * scale / 2).rounded() * 2),
                      height: max(16, (canvas.height * scale / 2).rounded() * 2))
    }
}
