import AppKit
import CoreImage
import CoreMedia
import CoreText
import CoreVideo
import Metal
import StreamCore

/// Composites one scene graph onto the output-profile canvas using a single
/// reused Metal-backed `CIContext` and a `CVPixelBufferPool` sized to the
/// canvas. Runs entirely inside the `CompositionEngine` actor (never on the
/// main actor); not thread-confined beyond that.
///
/// Layer model (S01): `scene.layers` is back-to-front; only `isVisible` layers
/// paint. Transforms are normalized 0…1 canvas coordinates with an anchor, so
/// the graph renders identically at any canvas size.
///
/// S07 (issue #74) compositing order, back to front: the explicit background
/// (`scene.background`, else the project default from `overlayContext`, else
/// the documented implicit black canvas) → the scene's visible layers → the
/// project-wide overlays from `overlayContext`, minus the scene's
/// `hiddenOverlayIDs` per-scene overrides. Overlays are shared branding —
/// stored once at document level, painted above every scene.
///
/// Source fallback (documented contract): a visible layer whose source has no
/// current pixels — screen capture not started, camera stalled past
/// `LatestCameraFrame`'s freshness window, media playout loading/errored/
/// stopped (A02), an image layer whose asset is missing/unresolved (G01), or
/// a payload kind with no renderer yet (pdf/guest/…) — paints NOTHING, so
/// the background shows through. The tick is never gated on a source: the
/// composition always renders at the output fps from the latest sample each
/// source produced.
///
/// Image layers (G01, issue #81): the payload names a decoded asset in the
/// shared `ImageLayerImageStore` (library-published or decoded on demand
/// from the payload's own security-scoped bookmark). The full-resolution
/// decode composites with alpha, color space, and pixel aspect preserved —
/// `.fit` keeps transparent margins transparent (the logo case), `.fill`
/// crops through the alpha. G03 styling applies unchanged (the placement
/// tail is the sourced-layer one), and image backgrounds take the same
/// provider, aspect-FILL covering the canvas.
///
/// Media layers (A02, issue #97) take the standard transform path: the pulled
/// frame aspect-FITS centered into the layer's anchor-resolved rect, exactly
/// like screen layers — a fullscreen media layer letterboxes a mismatched
/// file aspect rather than cropping it (fill-crop remains the camera PIP
/// behavior only). Pause and the HOLD end action keep painting the last
/// pulled frame; the STOP end action and missing/unlinked sources clear it.
///
/// Generated content (S07): solid-color shape and text layers have no
/// external source — the renderer rasterizes them itself (Core Graphics /
/// Core Text, off-main on the engine actor) at the layer's transform rect and
/// caches the raster by content + pixel size, so a static overlay costs
/// nothing per frame after its first paint.
///
/// Nested scenes (S06, issue #96): a `.scene` layer renders the referenced
/// scene's own layer stack recursively, rasterized at the layer rect's pixel
/// size and styled through the same anchor/rotation/effects path as generated
/// content. The reference resolves LIVE against the scene registry passed
/// into each render — never a copy — so a Taken edit to the referenced scene
/// updates every nesting site on the next tick. Background policy (documented
/// choice): the nested scene's EXPLICIT `Scene.background` is honored, but
/// there is no fallback to the project default or black — a nested scene
/// without its own background composites TRANSPARENT so the parent scene
/// shows through (the overlay-friendly default), and project overlays never
/// paint inside a nested scene (they are output-scope branding above the
/// top-level composition). Missing/dangling references and reference loops
/// paint nothing (the documented fallback); recursion is additionally capped
/// at `SceneGraph.maxNestingDepth` beyond the edit-time cycle check. A nested
/// scene whose entire (transitive) content is generated — text/shape only —
/// is STATIC: its raster is cached by transitive content fingerprint + pixel
/// size and baked through the CIContext, so it costs one texture draw per
/// frame after its first paint. A nested scene containing camera/screen
/// layers re-composites every frame, like any live source.
///
/// G03 (issue #106) layer styling (`LayerNode.style`) is a non-destructive,
/// alpha-preserving pass over the placed layer image, identical for sourced,
/// generated, and nested layers: shape MASK (rectangle/circle/custom —
/// custom assets are the P03 seam and render unmasked until resolvable) and
/// BORDER before rotation, PERSPECTIVE tilt (corner projection through
/// `CIPerspectiveTransform`) around the layer center, then the S04 rotation,
/// then OPACITY (the style's resting opacity multiplies any legacy
/// `.opacity` effect) and the drop SHADOW (the styled silhouette, tinted,
/// blurred, offset, composited underneath). All pixel measurements are
/// 1080p-reference pixels scaled by the render height. The shadow is
/// decorative and excluded from the canvas selection bounds; the perspective
/// quad IS the selection bounds (see CanvasInteractionView).
///
/// Visual parity with the legacy `FacecamCompositor` path: camera layers are
/// mirrored (macOS cameras behave as `.front`); a camera layer narrower than
/// the canvas renders as the classic PIP — aspect-FILL cropped to a rounded
/// box (`size.width` is the classic 0.10…0.40 scale, height derived from the
/// source aspect, 24 px canvas-edge inset); fullscreen layers aspect-FIT
/// centered into their rect. `.opacity` and `.cornerRadius` effects are
/// honored; other effects are ignored per the LayerGraph contract. E01 (issue
/// #101) source effects are a separate model (`LayerNode.effectOverrides` /
/// `SourceDefinition.effectDefaults`): framing reframes the source before
/// placement, picture adjustments recolor it after, and a bypassed stack is a
/// render no-op. E03 (issue #164) extends that model with a person-
/// segmentation background effect on camera layers: the mask is produced off
/// the render tick (`PersonSegmentationCoordinator`), blended here when
/// fresh, and falls back to the unmodified source whenever it isn't.
///
/// G02 (issue #110) text layers: the full `TextSourcePayload` style surface
/// (alignment, background bar, padding, auto-sized vs fixed box, wrapping,
/// overflow) rasterizes through the generated-content path — cached by
/// content + pixel size like shapes — and inherits G03 `LayerStyle` styling
/// unchanged through `stylePlaced`. `{token}` host/guest names resolve per
/// tick against `tokenProvider` and are part of the cache descriptor, so a
/// published name change re-rasterizes exactly once. Fonts resolve through
/// the pinned `TitleFontFallback` chain, so an exported/reopened document
/// renders deterministically on a machine missing the requested font, and
/// Unicode/emoji ride the same pinned per-glyph cascade. Timed/fly-in
/// visibility is RENDERER-SIDE and timestamp-parametrized (the documented
/// preference over an engine change): the model carries only durations, the
/// renderer anchors elapsed time to the first tick the layer paints after
/// being absent (a hide → show replays the animation), and applies the
/// fly-in/fade-out as a translate+alpha pass over the placed image — the
/// cached raster is never animation-keyed, and S09's
/// `layerOpacity`/`exitingLayers` fades stay the edit-driven visibility
/// seam.
///
/// S09 (issue #100): the per-frame parameters of a scene blend transition
/// (everything except stingers, which are a base-scene swap under a video
/// mask and ride the normal `render` path's `stinger:` parameter).
struct SceneBlend: Sendable {
    var style: SceneTransitionStyle
    /// 0...1 — 0 paints the outgoing scene, 1 the incoming one.
    var progress: Double
    var direction: TransitionDirection
    var dipColorHex: String
    var motionEasing: MotionEasing = .easeInOut
    var motionFallback: MotionFallback = .dissolve
}

/// S09 (issue #100): `renderTransition` cross-fades/wipes/slides/dips
/// between two FULL scene composites per tick (project overlays stable above
/// the blend); stingers ride the normal `render` path's `stinger:` parameter
/// (the video mask composites above everything and the scene swaps under
/// it); per-layer show/hide fades ride `layerOpacity:`/`exitingLayers:`.
final class SceneRenderer {

    private let ciContext: CIContext
    private let usesSoftwareRendering: Bool
    private let workingColorSpace = CGColorSpaceCreateDeviceRGB()
    private var frameAllocator: RawVideoResourceBank?
    private var pool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0
    private var formatDescription: CMVideoFormatDescription?

    /// Reused corner-rounding mask generator + cache (same rationale as
    /// FacecamCompositor: filter allocation at output fps is pure churn, and
    /// the PIP mask only changes when the box geometry does).
    private let roundedRectangleGenerator = CIFilter(name: "CIRoundedRectangleGenerator")
    private struct RoundedMaskKey: Hashable {
        let x: Int, y: Int, width: Int, height: Int, radiusTenths: Int
    }
    private var roundedMaskCache: [RoundedMaskKey: CIImage] = [:]
    private var roundedMaskOrder: [RoundedMaskKey] = []

    /// Reused gradient generator for gradient backgrounds (S07): same
    /// per-frame filter-allocation churn rationale as the PIP mask above.
    private let linearGradientGenerator = CIFilter(name: "CILinearGradient")

    /// E01 (issue #101): where the renderer snapshots the source registry's
    /// effect-defaults index — the lookup a bound layer WITHOUT its own
    /// `effectOverrides` inherits its framing/picture adjustments through.
    /// Defaults to the shared `SourceEffectsStore` (fed by `SceneStore`), so
    /// existing call sites need no new argument; tests can inject a fixed map.
    private let sourceEffectsProvider: () -> [SourceDefinitionID: SourceEffects]

    /// E03 (issue #164): the person-segmentation coordinator camera layers
    /// with a background effect submit to (non-blocking) and pull the latest
    /// mask from. Defaults to the process-wide shared instance, so the
    /// preview and program engines share one segmentation per camera instead
    /// of paying for it twice.
    private let segmentation: PersonSegmentationCoordinator

    /// G02 (issue #110): where the renderer snapshots the live title-token
    /// values (`{host}`/`{guest}` display names) each text layer resolves
    /// against. Defaults to the shared `TitleTokenStore`; tests can inject a
    /// fixed map.
    private let tokenProvider: () -> [String: String]
    private let guestSlotProvider: () -> [UUID: GuestSlot]

    /// G01 (issue #81): where the renderer resolves an image layer's payload
    /// to its decoded image (alpha/color space/pixel aspect preserved by the
    /// ImageIO decode). Defaults to the shared `ImageLayerImageStore` — fed
    /// by the `ImageLayerCoordinator` for library-registered assets and
    /// self-decoding for bookmark-carrying payloads; tests can inject a
    /// fixed lookup. Nil = the documented paint-nothing fallback (a missing
    /// or unresolved asset NEVER paints black or crashes — the G03
    /// custom-mask precedent).
    private let imageProvider: (ImageSourcePayload) -> CIImage?

    /// E03: the current tick's frame interval in milliseconds, set by
    /// `render`/`renderTransition` before any layer work so the segmentation
    /// governor budgets against the real cadence. Renderer state is
    /// engine-actor-confined, so a per-tick property is safe.
    private var currentFrameIntervalMs = 33.3

    /// G02 (issue #110): the current tick's clock seconds, set by
    /// `render`/`renderTransition` before any layer work — the timestamp the
    /// timed/fly-in title visibility samples against.
    private var currentPresentationSeconds = 0.0
    private var currentGuestPresentationTime: CMTime = .invalid
    /// G02: per-layer timed-visibility anchors — the clock seconds at which
    /// each timed text layer FIRST painted after being absent. A layer absent
    /// from a tick is pruned (`textTimingSeen` is rebuilt per render call),
    /// so a hide → show replays the fly-in. Engine-actor-confined state,
    /// same rule as `currentFrameIntervalMs`.
    private var textTimingStart: [LayerID: Double] = [:]
    private var textTimingSeen: Set<LayerID> = []

    /// S07 raster cache for generated content (shape/text layers): keyed by
    /// the full content + pixel-size descriptor, so a static overlay draws
    /// once and is composited from cache every frame after. Bounded — a
    /// resize drag churns sizes, so the cache clears itself past the cap.
    private struct GeneratedKey: Hashable {
        let descriptor: String
        let width: Int
        let height: Int
    }
    private var generatedCache: [GeneratedKey: CIImage] = [:]
    private var generatedCacheOrder: [GeneratedKey] = []
    private let generatedCacheLimit = 64
    private var generatedCacheBytes = 0
    static let generatedCacheByteLimit = 64 * 1_024 * 1_024
    private final class BrandIconStore: @unchecked Sendable {
        private let lock = NSLock()
        private var cache: [String: CGImage] = [:]

        func get(_ name: String) -> CGImage? { lock.withLock { cache[name] } }
        func set(_ name: String, image: CGImage) { lock.withLock { cache[name] = image } }
    }
    private static let brandIcons = BrandIconStore()
    private var tickerLines: [String: CTLine] = [:]
    private let titleFonts = TitleRenderFontCache()
    private var titleFontGeneration: UInt64?
    private var layerMotionPlan: LayerMotionPlan?
    private var layerMotionProgress = 0.0
    /// Alpha contributions follow the same placement, opacity, transitions and
    /// upper-layer occlusion as the pixels. They contain IDs/hashes only.
    private var chatMasks: [RecordingChatPaint: CIImage] = [:]
    private var collectingChat = false
    private struct CommentLayoutKey: Hashable {
        let text: String, fontName: String?, fontSize: Double, headerLength: Int, width: Double, height: Double
        let alignment: TextHorizontalAlignment
        let fontGeneration: UInt64
    }
    private var commentLayouts: [CommentLayoutKey: CommentTextLayout] = [:]
    private var renderedCommentPages: [LayerID: (NSRange, Int, Int)] = [:]
    private var placedNestedChat: [LayerID: [RecordingChatPaint: CIImage]] = [:]

    /// S06 raster cache for STATIC nested scenes (transitively text/shape
    /// only): keyed by the transitive content fingerprint + pixel size, with
    /// rasters baked through the CIContext so a hit is one texture draw.
    /// Shares the generated cache's bound and clear-on-cap policy.
    private var nestedCache: [GeneratedKey: CIImage] = [:]

    #if DEBUG
    /// Direct Core Text raster inspection when CI/Metal services are unavailable.
    func debugGeneratedRasters() -> [CGImage] {
        generatedCache.sorted { $0.key.descriptor < $1.key.descriptor }.compactMap { $0.value.cgImage }
    }
    var debugNestedCacheCount: Int { nestedCache.count }
    #endif

    private(set) var kernelMetrics = CompositionKernelMetrics()
    private var completedRenderCount = 0

    init(sourceEffectsProvider: @escaping () -> [SourceDefinitionID: SourceEffects] =
            { SourceEffectsStore.shared.snapshot() },
         segmentation: PersonSegmentationCoordinator = .shared,
         tokenProvider: @escaping () -> [String: String] =
            { TitleTokenStore.shared.snapshot() },
         guestSlotProvider: @escaping () -> [UUID: GuestSlot] =
            { GuestSlotRenderStore.shared.snapshot() },
         imageProvider: @escaping (ImageSourcePayload) -> CIImage? =
            { ImageLayerImageStore.shared.image(for: $0) },
         usesSoftwareRendering: Bool = false,
         frameAllocator: RawVideoResourceBank? = nil) {
        self.frameAllocator = frameAllocator
        self.sourceEffectsProvider = sourceEffectsProvider
        self.segmentation = segmentation
        self.tokenProvider = tokenProvider
        self.guestSlotProvider = guestSlotProvider
        self.imageProvider = imageProvider
        self.usesSoftwareRendering = usesSoftwareRendering
        var options: [CIContextOption: Any] = [
            .workingColorSpace: NSNull(),
            .cacheIntermediates: false
        ]
        if usesSoftwareRendering { options[.useSoftwareRenderer] = true }
        if !usesSoftwareRendering, let device = MTLCreateSystemDefaultDevice() {
            ciContext = CIContext(mtlDevice: device, options: options)
            kernelMetrics.backend = "Core Image on Metal: \(String(device.name.prefix(128)))"
        } else {
            ciContext = CIContext(options: options)
            kernelMetrics.unavailableReason = usesSoftwareRendering ? "Software renderer selected." : "No Metal device available."
        }
    }

    /// Uses output coordinates so pixel-based styling and crops match the monitor.
    /// Called only on the scene browser's dedicated renderer.
    func thumbnail(scene: Scene, canvasSize: CGSize, frames: SourceFrameLookup,
                   scenes: [SceneID: Scene], overlays: OverlayContext,
                   payloads: [SourceDefinitionID: LayerPayload]) -> CGImage? {
        let canvas = CGRect(origin: .zero, size: canvasSize)
        guard canvas.width > 0, canvas.height > 0 else { return nil }
        currentGuestPresentationTime = CMClockGetTime(CMClockGetHostTimeClock())
        currentPresentationSeconds = currentGuestPresentationTime.seconds
        textTimingSeen.removeAll()
        let base = sceneComposite(scene, overlayContext: overlays, canvas: canvas,
                                  frames: frames, sourcePayloads: payloads, scenes: scenes,
                                  layerOpacity: [:], exitingLayers: [])
        let composite = applyingOverlays(base, overlayContext: overlays, scene: scene,
                                         canvas: canvas, frames: frames, sourcePayloads: payloads,
                                         scenes: scenes)
        pruneTextTimingAnchors()
        let scale = min(1, 320 / max(canvas.width, canvas.height))
        let image = composite.cropped(to: canvas).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return ciContext.createCGImage(image, from: image.extent.integral)
    }

    /// Composites the background, the scene's visible layers (back-to-front),
    /// and the project overlays onto a pooled canvas-sized buffer, then wraps
    /// it in a `CMSampleBuffer` timed on the engine's shared clock. `scenes`
    /// is the live scene-registry snapshot S06 nested-scene references
    /// resolve against. `frames` is the C01 per-source read path: each
    /// camera/screen layer resolves its capture identity (registry payload
    /// winning over inline, via `sourcePayloads`) and pulls THAT source's
    /// latest frame, so two camera layers paint two different cameras.
    ///
    /// S09 (issue #100) additions:
    /// - `layerOpacity`: per-layer alpha multipliers for in-flight
    ///   show/hide fades (1 = normal; absent = normal).
    /// - `exitingLayers`: layers mid fade-OUT after a hide/remove — their
    ///   old content composites ABOVE the scene's new stack (back-to-front
    ///   among themselves) until the fade completes.
    /// - `stinger`: the stinger transition's current video frame, composited
    ///   fullscreen (aspect-fill, alpha preserved) ABOVE everything — the
    ///   scene swap happens under it.
    func render(scene: Scene,
                overlayContext: OverlayContext,
                canvasSize: CGSize,
                frames: SourceFrameLookup,
                sourcePayloads: [SourceDefinitionID: LayerPayload],
                scenes: [SceneID: Scene],
                presentationTime: CMTime,
                frameDuration: CMTime,
                sequence: Int64,
                layerOpacity: [LayerID: Double] = [:],
                exitingLayers: [LayerNode] = [],
                stinger: CVPixelBuffer? = nil,
                annotations: AnnotationRenderSnapshot = .empty) -> CompositedFrame? {
        refreshTitleFontResources()
        let outWidth = Int(canvasSize.width.rounded())
        let outHeight = Int(canvasSize.height.rounded())
        guard outWidth > 1, outHeight > 1 else { return nil }
        let canvas = CGRect(x: 0, y: 0, width: outWidth, height: outHeight)
        currentFrameIntervalMs = max(1, CMTimeGetSeconds(frameDuration) * 1000)
        // G02: timed/fly-in titles sample against the engine clock; the seen
        // set rebuilds each call so an absent layer's anchor prunes (and its
        // next appearance replays the timing).
        currentPresentationSeconds = CMTimeGetSeconds(presentationTime)
        currentGuestPresentationTime = presentationTime
        textTimingSeen.removeAll()
        chatMasks.removeAll(keepingCapacity: true)
        placedNestedChat.removeAll(keepingCapacity: true)
        renderedCommentPages.removeAll(keepingCapacity: true)
        collectingChat = RecordingChatPaintDemand.shared.isRequested
        layerMotionPlan = nil

        var output = sceneComposite(scene, overlayContext: overlayContext, canvas: canvas,
                                    frames: frames, sourcePayloads: sourcePayloads,
                                    scenes: scenes, layerOpacity: layerOpacity,
                                    exitingLayers: exitingLayers)
        output = applyingOverlays(output, overlayContext: overlayContext, scene: scene,
                                  canvas: canvas, frames: frames,
                                  sourcePayloads: sourcePayloads, scenes: scenes)
        // G11 (issue #117): program annotations composite above the scene and
        // project overlays, below the stinger mask.
        if !chatMasks.isEmpty {
            let clear = CIImage(color: .clear).cropped(to: canvas)
            let annotation = AnnotationRenderer.composite(strokes: annotations.strokes[scene.id] ?? [],
                pointer: annotations.pointer?.sceneID == scene.id ? annotations.pointer?.point : nil,
                onto: clear, canvas: canvas)
            occludeChat(with: annotation)
        }
        output = AnnotationRenderer.composite(strokes: annotations.strokes[scene.id] ?? [],
                                              pointer: annotations.pointer?.sceneID == scene.id
                                                  ? annotations.pointer?.point : nil,
                                              onto: output, canvas: canvas)
        output = applyingStinger(output, stinger: stinger, canvas: canvas)
        pruneTextTimingAnchors()
        return finish(output, canvas: canvas, width: outWidth, height: outHeight,
                      presentationTime: presentationTime, frameDuration: frameDuration,
                      sequence: sequence)
    }

    /// S09 (issue #100): one frame of a scene blend transition — the
    /// outgoing and incoming scenes are BOTH composited this tick (shared
    /// sources keep pulling their latest frames, so neither side ever shows
    /// a missing frame) and blended at `blend.progress`. Project overlays
    /// composite ABOVE the blend (stable across the transition), under the
    /// INCOMING scene's per-scene visibility overrides from the first frame.
    func renderTransition(from: Scene,
                          to: Scene,
                          blend: SceneBlend,
                          overlayContext: OverlayContext,
                          canvasSize: CGSize,
                          frames: SourceFrameLookup,
                          sourcePayloads: [SourceDefinitionID: LayerPayload],
                          scenes: [SceneID: Scene],
                          presentationTime: CMTime,
                          frameDuration: CMTime,
                          sequence: Int64) -> CompositedFrame? {
        refreshTitleFontResources()
        let outWidth = Int(canvasSize.width.rounded())
        let outHeight = Int(canvasSize.height.rounded())
        guard outWidth > 1, outHeight > 1 else { return nil }
        let canvas = CGRect(x: 0, y: 0, width: outWidth, height: outHeight)
        currentFrameIntervalMs = max(1, CMTimeGetSeconds(frameDuration) * 1000)
        currentPresentationSeconds = CMTimeGetSeconds(presentationTime)
        currentGuestPresentationTime = presentationTime
        textTimingSeen.removeAll()
        chatMasks.removeAll(keepingCapacity: true)
        placedNestedChat.removeAll(keepingCapacity: true)
        renderedCommentPages.removeAll(keepingCapacity: true)
        collectingChat = RecordingChatPaintDemand.shared.isRequested
        layerMotionPlan = nil
        defer { layerMotionPlan = nil }

        var output: CIImage
        if blend.style == .layerMotion {
            let defaults = sourceEffectsProvider()
            let plan = LayerMotionPlan(from: from, to: to, easing: blend.motionEasing,
                                       fallback: blend.motionFallback, sourceDefaults: defaults)
            layerMotionPlan = plan
            layerMotionProgress = blend.motionEasing.value(at: blend.progress)
            var moving = plan.scene(at: blend.progress, sourceDefaults: defaults)
            moving.background = .solid(colorHex: "#00000000")
            let layers = sceneComposite(moving, overlayContext: .empty, canvas: canvas,
                frames: frames, sourcePayloads: sourcePayloads, scenes: scenes,
                layerOpacity: [:], exitingLayers: [])
            let fromBackground = backgroundImage(overlayContext.background(for: from), canvas: canvas)
            let toBackground = backgroundImage(overlayContext.background(for: to), canvas: canvas)
            let background = blend.motionFallback == .cut ? toBackground
                : blended(from: fromBackground, to: toBackground,
                    blend: SceneBlend(style: .dissolve, progress: blend.motionEasing.value(at: blend.progress),
                                      direction: .right, dipColorHex: "#000000"), canvas: canvas)
            output = layers.composited(over: background)
        } else {
            let fromImage = sceneComposite(from, overlayContext: overlayContext, canvas: canvas,
                frames: frames, sourcePayloads: sourcePayloads,
                scenes: scenes, layerOpacity: [:], exitingLayers: [])
            let fromChat = chatMasks
            chatMasks.removeAll(keepingCapacity: true)
            let toImage = sceneComposite(to, overlayContext: overlayContext, canvas: canvas,
                frames: frames, sourcePayloads: sourcePayloads,
                scenes: scenes, layerOpacity: [:], exitingLayers: [])
            let toChat = chatMasks
            chatMasks = blendedChat(from: fromChat, to: toChat, incoming: toImage, blend: blend, canvas: canvas)
            output = blended(from: fromImage, to: toImage, blend: blend, canvas: canvas)
        }
        output = applyingOverlays(output, overlayContext: overlayContext, scene: to,
                                  canvas: canvas, frames: frames,
                                  sourcePayloads: sourcePayloads, scenes: scenes)
        pruneTextTimingAnchors()
        return finish(output, canvas: canvas, width: outWidth, height: outHeight,
                      presentationTime: presentationTime, frameDuration: frameDuration,
                      sequence: sequence)
    }

    // MARK: - S09 blend math

    /// The per-frame blend of the two scene composites (no overlays — those
    /// stay stable above the blend). All styles keep both scenes' pixels
    /// live for the whole window, so a shared source never flickers out.
    private func blended(from: CIImage, to: CIImage, blend: SceneBlend, canvas: CGRect) -> CIImage {
        let progress = min(1, max(0, blend.progress))
        switch blend.style {
        case .dissolve, .stinger, .layerMotion:
            // (Stingers never reach this path — the engine renders them as
            // a base swap under the video mask — but a dissolve is the
            // honest fallback if one ever did.)
            return from.applyingFilter("CIDissolveTransition", parameters: [
                "inputTargetImage": to,
                "inputTime": progress
            ])
        case .dipToColor:
            // Two-phase dissolve: out to the dip color over the first half,
            // the color in to the new scene over the second.
            let dip = CIImage(color: ciColor(blend.dipColorHex)).cropped(to: canvas)
            if progress < 0.5 {
                return dip.applyingFilter("CIDissolveTransition", parameters: [
                    "inputImage": from,
                    "inputTargetImage": dip,
                    "inputTime": progress * 2
                ])
            }
            return to.applyingFilter("CIDissolveTransition", parameters: [
                "inputImage": dip,
                "inputTargetImage": to,
                "inputTime": (progress - 0.5) * 2
            ])
        case .wipe:
            // Hard-edge wipe: the incoming scene is revealed by a rect
            // growing in the travel direction (CI is bottom-left-origin).
            let rect: CGRect
            switch blend.direction {
            case .right: rect = CGRect(x: 0, y: 0, width: canvas.width * progress, height: canvas.height)
            case .left:  rect = CGRect(x: canvas.width * (1 - progress), y: 0,
                                       width: canvas.width * progress, height: canvas.height)
            case .up:    rect = CGRect(x: 0, y: 0, width: canvas.width, height: canvas.height * progress)
            case .down:  rect = CGRect(x: 0, y: canvas.height * (1 - progress),
                                       width: canvas.width, height: canvas.height * progress)
            }
            guard progress > 0 else { return from }
            return to.cropped(to: rect).composited(over: from)
        case .slide:
            // The incoming scene slides in over the outgoing one (which
            // stays put) — a push-over slide.
            let translation: CGVector
            switch blend.direction {
            case .right: translation = CGVector(dx: -canvas.width * (1 - progress), dy: 0)
            case .left:  translation = CGVector(dx: canvas.width * (1 - progress), dy: 0)
            case .up:    translation = CGVector(dx: 0, dy: -canvas.height * (1 - progress))
            case .down:  translation = CGVector(dx: 0, dy: canvas.height * (1 - progress))
            }
            guard progress < 1 else { return to }
            return to.transformed(by: CGAffineTransform(translationX: translation.dx,
                                                        y: translation.dy))
                .composited(over: from)
        case .cut:
            return to
        }
    }

    /// Alpha-multiplies a layer image for an in-flight visibility fade.
    private func applyingAlpha(_ image: CIImage, _ alpha: Double) -> CIImage {
        guard alpha < 0.999 else { return image }
        return image.applyingFilter("CIColorMatrix", parameters: [
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(max(0, alpha)))
        ])
    }

    /// Background + the scene's visible layers (back-to-front), with S09
    /// fade alpha applied per layer and exiting (fading-out) layers
    /// composited above the new stack in their old relative order.
    private func sceneComposite(_ scene: Scene,
                                overlayContext: OverlayContext,
                                canvas: CGRect,
                                frames: SourceFrameLookup,
                                sourcePayloads: [SourceDefinitionID: LayerPayload],
                                scenes: [SceneID: Scene],
                                layerOpacity: [LayerID: Double],
                                exitingLayers: [LayerNode]) -> CIImage {
        var output = backgroundImage(overlayContext.background(for: scene), canvas: canvas)
        for layer in scene.layers where layer.isVisible {
            guard let layerImage = image(for: layer, canvas: canvas,
                                         frames: frames, sourcePayloads: sourcePayloads,
                                         scenes: scenes, depth: 0, visited: [scene.id]) else {
                continue    // documented fallback: missing source → background shows through
            }
            let painted = applyingAlpha(layerImage, layerOpacity[layer.id] ?? 1)
            collectChat(layer: layer, image: painted, canvas: canvas, alpha: layerOpacity[layer.id] ?? 1)
            output = painted.composited(over: output)
        }
        for layer in exitingLayers {
            guard let layerImage = image(for: layer, canvas: canvas,
                                         frames: frames, sourcePayloads: sourcePayloads,
                                         scenes: scenes, depth: 0, visited: [scene.id]) else {
                continue    // same documented fallback
            }
            let painted = applyingAlpha(layerImage, layerOpacity[layer.id] ?? 1)
            collectChat(layer: layer, image: painted, canvas: canvas, alpha: layerOpacity[layer.id] ?? 1)
            output = painted.composited(over: output)
        }
        return output
    }

    /// The project overlays composited above a base image (S07 order), minus
    /// `scene`'s per-scene visibility overrides.
    private func applyingOverlays(_ output: CIImage,
                                  overlayContext: OverlayContext,
                                  scene: Scene,
                                  canvas: CGRect,
                                  frames: SourceFrameLookup,
                                  sourcePayloads: [SourceDefinitionID: LayerPayload],
                                  scenes: [SceneID: Scene]) -> CIImage {
        var output = output
        for overlay in overlayContext.overlays(for: scene) {
            guard let overlayImage = image(for: overlay, canvas: canvas,
                                           frames: frames, sourcePayloads: sourcePayloads,
                                           scenes: scenes, depth: 0, visited: [scene.id]) else {
                continue    // same fallback as scene layers
            }
            collectChat(layer: overlay, image: overlayImage, canvas: canvas)
            output = overlayImage.composited(over: output)
        }
        return output
    }

    /// S09: the stinger video frame composited fullscreen above everything —
    /// aspect-FILL (a mask covers the whole canvas; a mismatched aspect
    /// crops rather than letterboxes), alpha preserved for the wipe reveal.
    private func applyingStinger(_ output: CIImage, stinger: CVPixelBuffer?, canvas: CGRect) -> CIImage {
        guard let stinger else { return output }
        var image = CIImage(cvPixelBuffer: stinger)
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return output }
        let fill = max(canvas.width / extent.width, canvas.height / extent.height)
        image = image.transformed(by: CGAffineTransform(scaleX: fill, y: fill))
        image = image.transformed(by: CGAffineTransform(
            translationX: canvas.midX - image.extent.midX,
            y: canvas.midY - image.extent.midY))
        occludeChat(with: image)
        return image.composited(over: output)
    }

    /// Renders the finished composite into a pooled canvas-sized buffer and
    /// wraps it in a `CMSampleBuffer` timed on the engine's shared clock.
    private func finish(_ output: CIImage,
                        canvas: CGRect,
                        width outWidth: Int,
                        height outHeight: Int,
                        presentationTime: CMTime,
                        frameDuration: CMTime,
                        sequence: Int64) -> CompositedFrame? {
        let outBuffer: CVPixelBuffer
        if let frameAllocator {
            guard frameAllocator.descriptor.width == outWidth,
                  frameAllocator.descriptor.height == outHeight,
                  frameAllocator.allocationThreshold == 4,
                  let allocated = try? frameAllocator.allocatePixelBuffer() else { return nil }
            outBuffer = allocated
        } else {
            guard let pool = ensurePool(width: outWidth, height: outHeight) else { return nil }
            // Standalone render validation retains the original cap. Shipping
            // Engine/ISO renderers inject an admitted source bank at this cap.
            let allocationLimit = [kCVPixelBufferPoolAllocationThresholdKey as String: 4] as CFDictionary
            var out: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
                kCFAllocatorDefault, pool, allocationLimit, &out
            ) == kCVReturnSuccess, let allocated = out else { return nil }
            outBuffer = allocated
        }

        if usesSoftwareRendering {
            CVPixelBufferLockBaseAddress(outBuffer, [])
            if let bytes = CVPixelBufferGetBaseAddress(outBuffer) {
                ciContext.render(output, toBitmap: bytes,
                                 rowBytes: CVPixelBufferGetBytesPerRow(outBuffer),
                                 bounds: canvas, format: .BGRA8, colorSpace: workingColorSpace)
            }
            CVPixelBufferUnlockBaseAddress(outBuffer, [])
        } else {
            completedRenderCount += 1
            if kernelMetrics.backend != "unavailable", completedRenderCount % 30 == 1 {
                // Sample one actual render task per thirty frames. Never infer
                // GPU utilization from CPU wall time or insert an empty GPU job.
                let destination = CIRenderDestination(pixelBuffer: outBuffer)
                destination.colorSpace = workingColorSpace
                do {
                    let task = try ciContext.startTask(toRender: output, from: canvas, to: destination, at: .zero)
                    let info = try task.waitUntilCompleted()
                    kernelMetrics.record(seconds: info.kernelExecutionTime)
                } catch {
                    kernelMetrics.unavailableSamples += 1
                    kernelMetrics.unavailableReason = "Core Image render-task timing unavailable."
                    ciContext.render(output, to: outBuffer, bounds: canvas, colorSpace: workingColorSpace)
                }
            } else {
                ciContext.render(output, to: outBuffer, bounds: canvas, colorSpace: workingColorSpace)
            }
        }

        guard let sample = makeSampleBuffer(from: outBuffer,
                                            presentationTime: presentationTime,
                                            frameDuration: frameDuration) else { return nil }
        RecordingChatPaint.attach(paintedChat(canvas: canvas), to: sample)
        return CompositedFrame(sampleBuffer: sample,
                               presentationTime: presentationTime,
                               frameDuration: frameDuration,
                               sequence: sequence)
    }

    private func occludeChat(with image: CIImage) {
        for (paint, mask) in chatMasks {
            chatMasks[paint] = mask.applyingFilter("CISourceOutCompositing", parameters: ["inputBackgroundImage": image])
        }
    }

    private func collectChat(layer: LayerNode, image: CIImage, canvas: CGRect, alpha: Double = 1) {
        guard collectingChat else { return }
        occludeChat(with: image)
        if let nested = placedNestedChat.removeValue(forKey: layer.id) {
            for (paint, mask) in nested.prefix(32) where chatMasks[paint] != nil || chatMasks.count < 32 {
                let faded = applyingAlpha(mask, alpha)
                chatMasks[paint] = chatMasks[paint].map { faded.composited(over: $0) } ?? faded
            }
        }
        guard case .text(let text) = layer.payload, let id = text.recordingChatMessageID,
              text.timer == nil, text.ticker == nil, text.text.utf8.count <= 20_000 else { return }
        let resolved = text.recordingChatMessageID == nil ? TitleTemplate.resolve(text.text, with: tokenProvider()) : text.text
        var paint = RecordingChatPaint(slotID: layer.id.description, messageID: id,
            fingerprint: RecordingChatPaint.fingerprint(resolved))
        if let (range, index, count) = renderedCommentPages[layer.id] {
            paint.bodyUTF16Start = range.location; paint.bodyUTF16Length = range.length
            paint.pageIndex = index; paint.pageCount = count
        }
        guard paint.isValid, chatMasks[paint] != nil || chatMasks.count < 32 else { return }
        let alpha = image.cropped(to: canvas).applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0)])
        chatMasks[paint] = chatMasks[paint].map { alpha.composited(over: $0) } ?? alpha
    }

    private func paintedChat(canvas: CGRect) -> [RecordingChatPaint] {
        chatMasks.compactMap { paint, mask in
            let maximum = mask.cropped(to: canvas).applyingFilter("CIAreaMaximum", parameters: ["inputExtent": CIVector(cgRect: canvas)])
            var pixel = [UInt8](repeating: 0, count: 4)
            ciContext.render(maximum, toBitmap: &pixel, rowBytes: 4,
                bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: workingColorSpace)
            return pixel[3] > 1 ? paint : nil
        }.sorted { ($0.slotID, $0.messageID) < ($1.slotID, $1.messageID) }
    }

    private func blendedChat(from: [RecordingChatPaint: CIImage], to: [RecordingChatPaint: CIImage],
                             incoming: CIImage, blend: SceneBlend, canvas: CGRect) -> [RecordingChatPaint: CIImage] {
        let progress = min(1, max(0, blend.progress))
        let clear = CIImage(color: .clear).cropped(to: canvas)
        var result: [RecordingChatPaint: CIImage] = [:]
        for paint in Set(from.keys).union(to.keys) {
            let a = from[paint] ?? clear, b = to[paint] ?? clear
            switch blend.style {
            case .cut: result[paint] = b
            case .dissolve, .stinger, .layerMotion:
                result[paint] = blended(from: a, to: b, blend: blend, canvas: canvas)
            case .dipToColor:
                result[paint] = progress < 0.5 ? applyingAlpha(a, 1 - progress * 2) : applyingAlpha(b, (progress - 0.5) * 2)
            case .wipe, .slide:
                // Apply the same reveal/translation to both the incoming
                // pixels and its mask. Incoming pixels suppress outgoing IDs.
                let covered = blended(from: clear, to: incoming, blend: blend, canvas: canvas)
                let outgoing = a.applyingFilter("CISourceOutCompositing", parameters: ["inputBackgroundImage": covered])
                let entering = blended(from: clear, to: b, blend: blend, canvas: canvas)
                result[paint] = entering.composited(over: outgoing)
            }
        }
        return result
    }

    // MARK: - Layer rendering

    /// The placed, styled image for one layer, or nil when its source has no
    /// pixels (or no renderer yet) — the caller treats nil as "paint nothing".
    /// `depth`/`visited` are the S06 nested-scene recursion guards: how many
    /// reference hops deep this layer sits, and the scene IDs on its path.
    private func image(for layer: LayerNode,
                       canvas: CGRect,
                       frames: SourceFrameLookup,
                       sourcePayloads: [SourceDefinitionID: LayerPayload],
                       scenes: [SceneID: Scene],
                       depth: Int,
                       visited: Set<SceneID>) -> CIImage? {
        switch layer.payload {
        case .guest(let inline):
            let payload: GuestSourcePayload
            if let id = layer.sourceID {
                guard case .guest(let registered)? = sourcePayloads[id] else { return nil }
                payload = registered
            } else { payload = inline }
            guard let pixels = frames.guest?(payload, currentGuestPresentationTime) else {
                guard let id = payload.slotID, let slot = guestSlotProvider()[id] else { return nil }
                let placeholder = payload.role == .camera ? slot.cameraPlaceholder : slot.screenPlaceholder
                guard placeholder.visible else { return nil }
                var background = layer
                background.payload = .shape(.init(fillColorHex: placeholder.colorHex))
                let base = image(for: background, canvas: canvas, frames: frames,
                    sourcePayloads: sourcePayloads, scenes: scenes, depth: depth, visited: visited)
                let text = TextSourcePayload(text: placeholder.message, fontSize: 38, alignment: .center, padding: 16)
                let caption = placeText(text, layer: layer, canvas: canvas)
                if let caption, let base { return caption.composited(over: base) }
                return caption ?? base
            }
            return place(source: CIImage(cvPixelBuffer: pixels), layer: layer, canvas: canvas, isCamera: false)
        case .screen:
            guard let key = captureKey(for: layer, sourcePayloads: sourcePayloads),
                  let screen = frames.screen(key) else { return nil }
            return place(source: CIImage(cvPixelBuffer: screen),
                         layer: layer, canvas: canvas, isCamera: false)
        case .syphon:
            // C09 (issue #163): syphon frames ride the keyed screen-frame
            // map the pool publishes (the C01 read path needs no syphon
            //-specific branch); premultiplied alpha composites through
            // `place` like any source.
            guard let key = captureKey(for: layer, sourcePayloads: sourcePayloads),
                  let syphon = frames.screen(key) else { return nil }
            return place(source: CIImage(cvPixelBuffer: syphon),
                         layer: layer, canvas: canvas, isCamera: false)
        case .camera:
            guard let key = captureKey(for: layer, sourcePayloads: sourcePayloads),
                  let camera = frames.camera(key) else { return nil }
            // Mirror like the legacy path: every macOS camera is `.front`.
            let orientation: CGImagePropertyOrientation =
                camera.position == .front ? .upMirrored : .up
            var source = CIImage(cvPixelBuffer: camera.buffer).oriented(orientation)
            // E03 (issue #164): the person-segmentation background effect
            // reframes nothing — it recomposites the raw source BEFORE E01
            // framing/placement, so the mask stays aligned with the pixels.
            if let effects = layer.effectiveSourceEffects(defaults: sourceEffectsProvider()),
               !effects.isBypassed, effects.hasBackgroundEffect {
                source = applyingBackgroundEffect(effects.background, to: source,
                                                  buffer: camera.buffer, key: key,
                                                  orientation: orientation)
            }
            return place(source: source, layer: layer, canvas: canvas, isCamera: true)
        case .media:
            // A02 (issue #97): media frames are PULLED per tick from the
            // pool's playback engine (the render tick is the cadence — no
            // second clock). A loading/errored/stopped source yields nil —
            // the documented paint-nothing fallback — while pause and the
            // HOLD end action keep serving the last pulled frame.
            guard let key = captureKey(for: layer, sourcePayloads: sourcePayloads),
                  let buffer = frames.media?(key) else { return nil }
            return place(source: CIImage(cvPixelBuffer: buffer),
                         layer: layer, canvas: canvas, isCamera: false)
        case .shape:
            return placeGenerated(payload: layer.payload, layer: layer, canvas: canvas)
        case .text(let text):
            // G02 (issue #110): the full title path — style surface, token
            // resolution, auto/fixed box, timed visibility.
            return placeText(text, layer: layer, canvas: canvas)
        case .scene(let reference):
            return placeNested(reference: reference, layer: layer, canvas: canvas,
                               frames: frames, sourcePayloads: sourcePayloads,
                               scenes: scenes, depth: depth, visited: visited)
        case .image(let image):
            // G01 (issue #81): the decoded image comes from the image store
            // (library-published or self-contained bookmark decode); a
            // missing/unresolved asset is the documented paint-nothing
            // fallback.
            return placeImage(image, layer: layer, canvas: canvas)
        case .web(let web):
            // G08 (issue #115) production path: pull the widget's latest
            // snapshot frame (published by the capture pool's browser hosts,
            // latest-wins like the pool's screen-frame holders). Local-HTML
            // widgets key by asset identifier. No fresh frame paints the
            // documented nothing fallback.
            guard let key = web.browserOverlayStoreKey,
                  let buffer = BrowserOverlayFrameStore.shared.latest(for: key) else { return nil }
            return place(source: CIImage(cvPixelBuffer: buffer),
                         layer: layer, canvas: canvas, isCamera: false)
        case .pdf:
            // G06 (issue #113): PDF pages are pulled per tick from the pool's
            // PDF engines, keyed by registry source ID — the `.media` pull
            // contract verbatim. `.fit` pages letterbox through the standard
            // placement; `.fill` pages arrive pre-cropped to canvas aspect.
            guard let key = captureKey(for: layer, sourcePayloads: sourcePayloads),
                  let buffer = frames.pdf?(key, canvas.size) ?? frames.media?(key) else { return nil }
            return place(source: CIImage(cvPixelBuffer: buffer),
                         layer: layer, canvas: canvas, isCamera: false)
        default:
            // Unsupported payloads paint nothing.
            return nil
        }
    }

    /// C01 (issue #76): the layer's capture identity — the registry source's
    /// payload when bound (the registry is the identity authority), else the
    /// inline payload. This is the SAME resolution the capture pool's demand
    /// uses, so the key always names the capture the pool actually runs.
    private func captureKey(for layer: LayerNode,
                            sourcePayloads: [SourceDefinitionID: LayerPayload]) -> CaptureSourceKey? {
        let payload = layer.sourceID.flatMap { sourcePayloads[$0] } ?? layer.payload
        switch payload {
        case .camera(let camera): return .camera(camera)
        case .screen(let screen): return .screen(screen)
        case .syphon(let syphon): return .syphon(syphon)
        case .media:
            // A02: media keys are the registry source ID (playout/audio are
            // keyed by source, not payload — the payload can be edited
            // without restarting playback). Unbound media layers have no
            // key and paint the documented fallback.
            return layer.sourceID.map { .media($0) }
        case .pdf:
            // G06: PDF keys are the registry source ID, exactly like media.
            return layer.sourceID.map { .pdf($0) }
        default: return nil
        }
    }

    // MARK: - Backgrounds (S07)

    /// The canvas-sized background image. Nil background = the documented
    /// implicit black canvas. G01 (issue #81): an image background paints its
    /// decoded image aspect-FILL covering the canvas; an unresolved/missing
    /// asset falls back to the same black (never a stale or partial paint).
    private func backgroundImage(_ background: SceneBackground?, canvas: CGRect) -> CIImage {
        switch background {
        case .solid(let colorHex):
            return CIImage(color: ciColor(colorHex)).cropped(to: canvas)
        case .gradient(let topColorHex, let bottomColorHex):
            // CI coordinates are bottom-left-origin: the "top" color anchors
            // at the canvas's maximum Y.
            guard let filter = linearGradientGenerator else {
                return CIImage(color: ciColor(topColorHex)).cropped(to: canvas)
            }
            filter.setValue(CIVector(x: canvas.midX, y: canvas.maxY), forKey: "inputPoint0")
            filter.setValue(ciColor(topColorHex), forKey: "inputColor0")
            filter.setValue(CIVector(x: canvas.midX, y: canvas.minY), forKey: "inputPoint1")
            filter.setValue(ciColor(bottomColorHex), forKey: "inputColor1")
            return (filter.outputImage ?? CIImage(color: ciColor(topColorHex))).cropped(to: canvas)
        case .image(let payload):
            guard let source = imageProvider(payload) else {
                return CIImage(color: .black).cropped(to: canvas)
            }
            let extent = source.extent
            guard extent.width > 0, extent.height > 0, !extent.isInfinite else {
                return CIImage(color: .black).cropped(to: canvas)
            }
            let fill = max(canvas.width / extent.width, canvas.height / extent.height)
            var image = source.transformed(by: CGAffineTransform(scaleX: fill, y: fill))
            image = image.transformed(by: CGAffineTransform(
                translationX: canvas.midX - image.extent.midX,
                y: canvas.midY - image.extent.midY))
            return image.cropped(to: canvas)
        case nil:
            return CIImage(color: .black).cropped(to: canvas)
        }
    }

    // MARK: - Generated content (S07: shapes)

    /// The placed, styled image for a generated-content shape layer:
    /// rasterized at the transform rect's pixel size (cached), translated
    /// into canvas position, then rotated and effect-styled like any layer.
    /// (Text layers take the G02 `placeText` path.)
    private func placeGenerated(payload: LayerPayload, layer: LayerNode, canvas: CGRect) -> CIImage? {
        let pixelWidth = Int((layer.transform.size.width * canvas.width).rounded())
        let pixelHeight = Int((layer.transform.size.height * canvas.height).rounded())
        guard pixelWidth > 0, pixelHeight > 0 else { return nil }

        let content: CIImage?
        switch payload {
        case .shape(let shape):
            let descriptor = "shape|\(shape.shape.rawValue)|\(shape.fillColorHex)"
            content = generated(key: GeneratedKey(descriptor: descriptor,
                                                  width: pixelWidth, height: pixelHeight)) { context, rect in
                context.setFillColor(cgColor(shape.fillColorHex))
                switch shape.shape {
                case .rectangle:
                    context.fill(rect)
                case .roundedRectangle:
                    let radius = min(rect.width, rect.height) * 0.15
                    context.addPath(CGPath(roundedRect: rect, cornerWidth: radius,
                                           cornerHeight: radius, transform: nil))
                    context.fillPath()
                case .ellipse:
                    context.fillEllipse(in: rect)
                }
            }
        default:
            return nil
        }
        guard let image = content else { return nil }
        return stylePlaced(content: image, layer: layer, canvas: canvas,
                           pixelWidth: pixelWidth, pixelHeight: pixelHeight)
    }

    // MARK: - G01 image layers (issue #81)

    /// The placed, styled image for an image/logo layer: the decoded source
    /// (full native resolution — CI's Metal-backed scaling keeps high-res
    /// quality at any layer size) scaled per the payload's content mode into
    /// the anchor-resolved rect, then the same corner-radius/shape-style/
    /// rotation/effects tail sourced layers get. Aspect is always preserved
    /// (never stretched); alpha composites through untouched, so a
    /// transparent-background logo floats over the scene. Nil — paint
    /// nothing — when the payload has no resolvable image.
    private func placeImage(_ payload: ImageSourcePayload, layer: LayerNode, canvas: CGRect) -> CIImage? {
        guard let source = imageProvider(payload) else { return nil }
        let extent = source.extent
        guard extent.width > 0, extent.height > 0, !extent.isInfinite else { return nil }
        let rect = rectInCanvas(for: layer.transform, canvas: canvas,
                                width: layer.transform.size.width * canvas.width,
                                height: layer.transform.size.height * canvas.height)
        guard rect.width > 0, rect.height > 0 else { return nil }

        let scale: CGFloat
        switch payload.contentMode {
        case .fit:
            scale = min(rect.width / extent.width, rect.height / extent.height)
        case .fill:
            scale = max(rect.width / extent.width, rect.height / extent.height)
        }
        var image = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        image = image.transformed(by: CGAffineTransform(
            translationX: rect.midX - image.extent.midX,
            y: rect.midY - image.extent.midY))
        if payload.contentMode == .fill {
            // The crop clips through the layer's alpha — never flattens it.
            image = image.cropped(to: rect)
        }
        let cornerRadius = layer.cornerRadiusEffect.map { CGFloat($0) }
        if let cornerRadius, cornerRadius > 0 {
            image = applyRoundedCorners(image, radius: cornerRadius, rect: rect)
        }
        image = applyingShapeStyle(layer.style, to: image, rect: rect, canvas: canvas)
        image = rotated(image, degrees: layer.transform.rotationDegrees, around: rect)
        return applyEffects(image, layer: layer, canvas: canvas)
    }

    // MARK: - G02 text layers (issue #110)

    /// The placed, styled image for a text layer: resolves `{token}` names,
    /// sizes the raster (auto-sized to the measured text, or the transform's
    /// fixed box with the overflow policy applied), draws through CoreText
    /// with the pinned font fallback, styles like any generated layer, then
    /// applies the renderer-side timed/fly-in visibility pass. Nil — paint
    /// nothing — for an empty string or an expired timed title.
    private func placeText(_ text: TextSourcePayload, layer: LayerNode, canvas: CGRect) -> CIImage? {
        refreshTitleFontResources()
        let resolvedText: String
        if let timer = text.timer {
            guard let value = DynamicOverlayStore.shared.timer(timer, at: currentPresentationSeconds).text
            else { return nil }
            resolvedText = value
        } else {
            if text.recordingChatMessageID == nil, let binding = text.guestBinding,
               let slot = guestSlotProvider()[binding.slotID] {
                resolvedText = binding.field == .name ? slot.resolvedName : slot.title
            } else {
                resolvedText = text.recordingChatMessageID == nil ? TitleTemplate.resolve(text.text, with: tokenProvider()) : text.text
            }
        }
        guard !resolvedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        if let ticker = text.ticker {
            return placeTicker(resolvedText, text: text, config: ticker, layer: layer, canvas: canvas)
        }
        // Reference-canvas scale: fontSize/padding are 1080p reference units
        // (the standing text/style precedent).
        let scale = styleScale(canvas)
        let scaledFontSize = max(1, CGFloat(text.fontSize) * scale)
        let scaledPadding = max(0, CGFloat(text.padding) * scale)
        var paintedText = resolvedText
        let avatar = CommentAvatarStore.shared.image(text.commentAvatarKey)
        let hasPortrait = avatar != nil || text.commentChip?.initials != nil || text.commentChip?.platform != nil
        let avatarInset = hasPortrait ? 64 * scale + scaledPadding : 0
        let transformWidth = max(1, layer.transform.size.width * canvas.width)
        let transformHeight = max(1, layer.transform.size.height * canvas.height)

        var selectedFont = titleFonts.resolve(requested: text.fontName, size: scaledFontSize)
        var font = selectedFont.font
        var effectiveFontSize = scaledFontSize
        let contentWidth: CGFloat
        let contentHeight: CGFloat
        switch text.commentHeaderUTF16Length != nil && text.recordingChatMessageID != nil ? TextBoxSizing.fixed : text.boxSizing {
        case .auto:
            // Hug the measured text: width up to the transform's width when
            // wrapping (unbounded single line when not), height to the lines.
            let maxTextWidth = text.wraps
                ? max(1, transformWidth - scaledPadding * 2)
                : CGFloat.greatestFiniteMagnitude
            let measured = TextMeasurement.measuredSize(text: resolvedText, font: font,
                                                        maxWidth: maxTextWidth,
                                                        alignment: text.alignment,
                                                        wraps: text.wraps)
            contentWidth = max(1, measured.width)
            contentHeight = max(1, measured.height)
        case .fixed:
            // Comments prove complete CoreText fit or use staged pages.
            // Ordinary titles retain their established overflow behavior.
            let boxWidth = max(1, transformWidth - scaledPadding * 2 - avatarInset)
            let boxHeight = max(1, transformHeight - scaledPadding * 2)
            if let headerLength = text.commentHeaderUTF16Length, text.recordingChatMessageID != nil {
                let key = CommentLayoutKey(text: resolvedText, fontName: text.fontName, fontSize: Double(scaledFontSize),
                    headerLength: headerLength, width: Double(boxWidth), height: Double(boxHeight), alignment: text.alignment,
                    fontGeneration: selectedFont.generation)
                let layout: CommentTextLayout
                if let cached = commentLayouts[key] { layout = cached }
                else {
                    layout = CommentTextLayout.make(text: resolvedText, headerLength: headerLength,
                        requestedFontSize: scaledFontSize, minimumFontSize: 24 * scale, fontName: text.fontName,
                        box: CGSize(width: boxWidth, height: boxHeight), alignment: text.alignment)
                    if commentLayouts.count >= 32 { commentLayouts.removeAll() }
                    commentLayouts[key] = layout
                }
                guard !layout.needsLargerBox, !layout.pages.isEmpty else { return nil }
                let pageIndex = max(0, min(text.commentPageIndex, layout.pages.count - 1))
                let page = layout.pages[pageIndex]
                paintedText = page.displayedText; effectiveFontSize = layout.fontSize
                selectedFont = titleFonts.resolve(requested: text.fontName, size: effectiveFontSize)
                font = selectedFont.font
                renderedCommentPages[layer.id] = (page.bodyRange, pageIndex, layout.pages.count)
            } else if text.overflow == .scaleDown {
                let measured = TextMeasurement.measuredSize(text: resolvedText, font: font,
                                                            maxWidth: boxWidth,
                                                            alignment: text.alignment,
                                                            wraps: text.wraps)
                let factor = CGFloat(TextMeasurement.scaleDownFactor(
                    measured: measured, box: CGSize(width: boxWidth, height: boxHeight)))
                if factor < 1 {
                    effectiveFontSize = max(1, scaledFontSize * factor)
                    selectedFont = titleFonts.resolve(requested: text.fontName, size: effectiveFontSize)
                    font = selectedFont.font
                }
            }
            contentWidth = boxWidth + avatarInset
            contentHeight = boxHeight
        }

        // Cap the raster: a pathological unwrapped line must not allocate an
        // unbounded bitmap (the generated cache would churn it away anyway).
        let pixelWidth = Int((contentWidth + scaledPadding * 2).rounded(.up))
        let pixelHeight = Int((contentHeight + scaledPadding * 2).rounded(.up))
        guard pixelWidth > 0, pixelHeight > 0,
              pixelWidth <= 16384, pixelHeight <= 16384 else { return nil }

        // The cache descriptor covers everything the raster depends on —
        // resolved text (tokens included), the RESOLVED font, colors,
        // geometry — but never the timing, which animates the placed image.
        let fontPostScriptName = CTFontCopyPostScriptName(font) as String
        let descriptor = [
            "text2", String(selectedFont.generation), paintedText, fontPostScriptName, String(Double(effectiveFontSize)),
            text.colorHex, text.backgroundColorHex ?? "-", String(Double(scaledPadding)),
            text.alignment.rawValue, text.verticalAlignment.rawValue,
            text.boxSizing.rawValue, String(text.wraps), text.overflow.rawValue, avatar == nil ? "-" : text.commentAvatarKey ?? "-"
        ].joined(separator: "|")
        let chipDescriptor = text.commentChip.map { "|chip|\($0.initials ?? "")|\($0.platform ?? "")|\(text.commentHeaderUTF16Length ?? 0)" } ?? ""
        let content = generated(key: GeneratedKey(descriptor: descriptor + chipDescriptor,
                                                  width: pixelWidth,
                                                  height: pixelHeight)) { context, rect in
            if let chip = text.commentChip, let headerLength = text.commentHeaderUTF16Length {
                drawCommentChip(paintedText, headerLength: headerLength, chip: chip, payload: text,
                                font: font, avatar: avatar, avatarInset: avatarInset, padding: scaledPadding,
                                in: rect, context: context)
                return
            }
            drawText(paintedText, font: font,
                     colorHex: text.colorHex,
                     backgroundColorHex: text.backgroundColorHex,
                     alignment: text.alignment,
                     verticalAlignment: text.verticalAlignment,
                     padding: scaledPadding,
                     wraps: text.wraps,
                     overflow: text.overflow,
                     avatar: avatar, avatarInset: avatarInset,
                     staticEmote: text.commentAvatarKey?.hasPrefix("public-static-emote-") == true,
                     in: rect, context: context)
        }
        guard let content else { return nil }
        var image = stylePlaced(content: content, layer: layer, canvas: canvas,
                                pixelWidth: pixelWidth, pixelHeight: pixelHeight)

        // Timed/fly-in visibility: anchored to the first tick this layer
        // painted after being absent, sampled against the engine clock.
        if let timing = text.timing, timing.isActive {
            textTimingSeen.insert(layer.id)
            let start: Double
            if let anchored = textTimingStart[layer.id] {
                start = anchored
            } else {
                start = currentPresentationSeconds
                textTimingStart[layer.id] = start
            }
            let state = timing.state(atElapsed: currentPresentationSeconds - start)
            if state.isExpired { return nil }
            if state.travel > 0.001 {
                let offset = flyInOffset(direction: timing.flyInDirection,
                                         travel: state.travel,
                                         width: CGFloat(pixelWidth),
                                         height: CGFloat(pixelHeight))
                image = image.transformed(by: CGAffineTransform(translationX: offset.dx,
                                                                y: offset.dy))
            }
            if state.opacity < 0.999 {
                image = applyingAlpha(image, state.opacity)
            }
        }
        return image
    }

    /// The fly-in displacement for a travel fraction (1 = fully offset,
    /// 0 = at rest), in CI's bottom-left-origin space: "from bottom" starts
    /// the title BELOW its resting position (negative y).
    private func flyInOffset(direction: TitleFlyInDirection,
                             travel: Double,
                             width: CGFloat,
                             height: CGFloat) -> CGVector {
        let t = CGFloat(travel)
        switch direction {
        case .none: return CGVector(dx: 0, dy: 0)
        case .left: return CGVector(dx: -width * t, dy: 0)
        case .right: return CGVector(dx: width * t, dy: 0)
        case .top: return CGVector(dx: 0, dy: height * t)
        case .bottom: return CGVector(dx: 0, dy: -height * t)
        }
    }

    /// Drops the timing anchors of layers that didn't paint this render call
    /// (hidden, removed, or off the transitioned-away scene), so their next
    /// appearance re-anchors and replays the fly-in.
    private func pruneTextTimingAnchors() {
        guard !textTimingStart.isEmpty else { return }
        textTimingStart = textTimingStart.filter { textTimingSeen.contains($0.key) }
    }

    private func refreshTitleFontResources() {
        let generation = titleFonts.registryGeneration()
        guard titleFontGeneration != generation else { return }
        titleFontGeneration = generation
        // Re-registration can replace glyphs under the same PostScript name.
        // Font-dependent rasters, layouts and baked nested scenes must refresh
        // even when every document/style value stays identical.
        generatedCache.removeAll(keepingCapacity: true)
        generatedCacheBytes = 0
        nestedCache.removeAll(keepingCapacity: true)
        commentLayouts.removeAll(keepingCapacity: true)
        tickerLines.removeAll(keepingCapacity: true)
    }

    /// The shared placement/styling tail for rasterized-content layers
    /// (generated shape/text and nested scenes): translate the raster into
    /// the transform's anchor-resolved canvas rect, round corners at
    /// placement time, rotate around the rect, then apply opacity-style
    /// effects — the same treatment sourced layers get.
    private func stylePlaced(content: CIImage, layer: LayerNode, canvas: CGRect,
                             pixelWidth: Int, pixelHeight: Int) -> CIImage {
        var image = content
        let rect = rectInCanvas(for: layer.transform, canvas: canvas,
                                width: CGFloat(pixelWidth), height: CGFloat(pixelHeight))
        image = image.transformed(by: CGAffineTransform(
            translationX: rect.minX - image.extent.minX,
            y: rect.minY - image.extent.minY))
        let cornerRadius = layer.cornerRadiusEffect.map { CGFloat($0) }
        if let cornerRadius, cornerRadius > 0 {
            image = applyRoundedCorners(image, radius: cornerRadius, rect: rect)
        }
        image = applyingShapeStyle(layer.style, to: image, rect: rect, canvas: canvas)
        image = rotated(image, degrees: layer.transform.rotationDegrees, around: rect)
        return applyEffects(image, layer: layer, canvas: canvas)
    }

    /// Returns the cached raster for `key`, or draws it into a fresh
    /// RGBA bitmap context and caches the result. The cache clears itself
    /// past the cap so a resize drag (a new size per frame) can't grow it
    /// without bound.
    private func generated(key: GeneratedKey,
                           draw: (CGContext, CGRect) -> Void) -> CIImage? {
        if let cached = generatedCache[key] {
            if generatedCacheOrder.last != key {
                generatedCacheOrder.removeAll { $0 == key }
                generatedCacheOrder.append(key)
            }
            return cached
        }
        let rasterBytes = key.width * key.height * 4
        // Evict oldest entries incrementally (LRU) instead of wiping every cached
        // static overlay at once during resize drags or ticking timers.
        while !generatedCacheOrder.isEmpty
            && (generatedCache.count >= generatedCacheLimit
                || generatedCacheBytes + rasterBytes > Self.generatedCacheByteLimit) {
            let evicted = generatedCacheOrder.removeFirst()
            if generatedCache.removeValue(forKey: evicted) != nil {
                generatedCacheBytes = max(0, generatedCacheBytes - evicted.width * evicted.height * 4)
            }
        }
        let rect = CGRect(x: 0, y: 0, width: key.width, height: key.height)
        guard let context = CGContext(data: nil,
                                      width: key.width,
                                      height: key.height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        draw(context, rect)
        guard let cgImage = context.makeImage() else { return nil }
        let image = CIImage(cgImage: cgImage)
        if rasterBytes <= Self.generatedCacheByteLimit {
            generatedCache[key] = image
            generatedCacheOrder.append(key)
            generatedCacheBytes += rasterBytes
        }
        return image
    }

    /// Rasterizes a G02 text layer into the (already canvas-upright) bitmap
    /// context using Core Text — thread-safe off-main, unlike AppKit string
    /// drawing. Order: the background bar fills the whole raster (padding
    /// included), then the text frame-sets into the padded inset with the
    /// horizontal/vertical alignment and the wrap/overflow line-break mode.
    /// The font arrives already resolved through the pinned fallback chain,
    /// so Unicode/emoji cascade deterministically.
    private func drawCommentChip(_ string: String, headerLength: Int, chip: CommentChip,
                                 payload: TextSourcePayload, font: CTFont, avatar: CGImage?,
                                 avatarInset: CGFloat, padding: CGFloat, in rect: CGRect, context: CGContext) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: cgColor(payload.colorHex),
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String):
                TextMeasurement.paragraphStyle(alignment: .leading, wraps: true, overflow: .clip)
        ]
        let caption = NSMutableAttributedString(string: string, attributes: attributes)
        if headerLength > 0, let bold = CTFontCreateCopyWithSymbolicTraits(font, CTFontGetSize(font) * 0.90,
                                                                            nil, .boldTrait, .boldTrait) {
            caption.addAttribute(.font, value: bold, range: NSRange(location: 0, length: min(headerLength, caption.length)))
        }
        let setter = CTFramesetterCreateWithAttributedString(caption)
        let maxWidth = max(1, rect.width - 2 * padding - avatarInset)
        let measured = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(), nil,
                            CGSize(width: maxWidth, height: .greatestFiniteMagnitude), nil)
        let textWidth = min(maxWidth, ceil(measured.width) + 2)
        let textHeight = min(rect.height - 2 * padding, ceil(measured.height) + 2)
        guard textHeight > 0 else { return }
        let side = max(0, min(rect.height - 2 * padding, avatarInset - padding))
        let height = max(side, textHeight) + 2 * padding
        let bubbleWidth = textWidth + avatarInset + 2 * padding
        // The chip hugs its text; the layer's horizontal alignment picks the
        // edge of the box it sits against (a pinned comment hugs the right).
        let originX: CGFloat
        switch payload.alignment {
        case .leading: originX = 0
        case .center: originX = max(0, (rect.width - bubbleWidth) / 2)
        case .trailing: originX = max(0, rect.width - bubbleWidth)
        }
        let bubble = CGRect(x: originX, y: 0, width: bubbleWidth, height: height)
        let radius = min(height / 2, padding + max(side, CTFontGetSize(font)) / 2)
        context.setFillColor(cgColor(payload.backgroundColorHex ?? "#101010CC"))
        context.addPath(CGPath(roundedRect: bubble, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.fillPath()
        if side > 0 {
            let portrait = CGRect(x: originX + padding, y: (height - side) / 2, width: side, height: side)
            let isStaticEmote = payload.commentAvatarKey?.hasPrefix("public-static-emote-") == true
            if let avatar, isStaticEmote {
                let ratio = min(side / CGFloat(avatar.width), side / CGFloat(avatar.height))
                let w = CGFloat(avatar.width) * ratio, h = CGFloat(avatar.height) * ratio
                context.draw(avatar, in: CGRect(x: portrait.midX - w / 2, y: portrait.midY - h / 2, width: w, height: h))
            } else {
                context.saveGState()
                context.addEllipse(in: portrait)
                context.clip()
                context.setFillColor(cgColor("#292929"))
                context.fill(portrait)
                if let avatar {
                    let ratio = max(side / CGFloat(avatar.width), side / CGFloat(avatar.height))
                    let w = CGFloat(avatar.width) * ratio, h = CGFloat(avatar.height) * ratio
                    context.draw(avatar, in: CGRect(x: portrait.midX - w / 2, y: portrait.midY - h / 2, width: w, height: h))
                } else if let initials = chip.initials {
                    drawChipInitials(initials, in: portrait, context: context)
                }
                context.restoreGState()
                if let platform = chip.platform, !platform.isEmpty {
                    let diameter = side * 0.40
                    let badge = CGRect(x: portrait.maxX - diameter, y: portrait.minY, width: diameter, height: diameter)
                    context.saveGState()
                    context.addEllipse(in: badge)
                    context.clip()
                    context.setFillColor(cgColor("#151515"))
                    context.fill(badge)
                    let brands = ["youtube": "YouTube", "kick": "Kick", "twitch": "Twitch", "x": "X",
                                  "twitter": "X", "restream": "Restream"]
                    if let brand = brands[platform.lowercased()],
                       let logo = Self.cachedBrandIcon(named: "Destination" + brand) {
                        context.draw(logo, in: badge.insetBy(dx: diameter * 0.12, dy: diameter * 0.12))
                    } else {
                        drawChipInitials(String(platform.prefix(1)), in: badge, context: context)
                    }
                    context.restoreGState()
                }
            }
        }
        let textRect = CGRect(x: originX + padding + avatarInset, y: (height - textHeight) / 2,
                              width: textWidth, height: textHeight)
        context.textMatrix = .identity
        CTFrameDraw(CTFramesetterCreateFrame(setter, CFRange(), CGPath(rect: textRect, transform: nil), nil), context)
    }

    private func drawChipInitials(_ initials: String, in rect: CGRect, context: CGContext) {
        let font = CTFontCreateWithName("HelveticaNeue" as CFString, rect.height * 0.39, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: initials,
            attributes: [.font: font, .foregroundColor: CGColor(gray: 1, alpha: 1)]))
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: rect.midX - width / 2,
                                       y: rect.midY - (CTFontGetAscent(font) - CTFontGetDescent(font)) / 2)
        CTLineDraw(line, context)
    }

    private func drawText(_ string: String,
                          font: CTFont,
                          colorHex: String,
                          backgroundColorHex: String?,
                          alignment: TextHorizontalAlignment,
                          verticalAlignment: TextVerticalAlignment,
                          padding: CGFloat,
                          wraps: Bool,
                          overflow: TextOverflow,
                          avatar: CGImage? = nil, avatarInset: CGFloat = 0, staticEmote: Bool = false,
                          in rect: CGRect,
                          context: CGContext) {
        if let backgroundColorHex {
            context.setFillColor(cgColor(backgroundColorHex))
            context.fill(rect)
        }
        var inset = rect.insetBy(dx: padding, dy: padding)
        if let avatar, avatarInset > 0 {
            let side = min(inset.height, max(1, avatarInset - padding))
            let avatarRect = CGRect(x: inset.minX, y: inset.maxY - side, width: side, height: side)
            context.saveGState()
            if staticEmote {
                // Preserve the provider's complete alpha/shape and aspect;
                // static emote tiles are not circular author portraits.
                let factor = min(side / CGFloat(avatar.width), side / CGFloat(avatar.height))
                let size = CGSize(width: CGFloat(avatar.width) * factor, height: CGFloat(avatar.height) * factor)
                context.draw(avatar, in: CGRect(x: avatarRect.midX - size.width / 2,
                    y: avatarRect.midY - size.height / 2, width: size.width, height: size.height))
            } else {
                context.addEllipse(in: avatarRect); context.clip(); context.draw(avatar, in: avatarRect)
            }
            context.restoreGState()
            inset.origin.x += avatarInset; inset.size.width -= avatarInset
        }
        guard inset.width > 0, inset.height > 0 else { return }
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: cgColor(colorHex),
            kCTParagraphStyleAttributeName: TextMeasurement.paragraphStyle(
                alignment: alignment, wraps: wraps, overflow: overflow)
        ]
        guard let attributed = CFAttributedStringCreate(nil, string as CFString,
                                                        attributes as CFDictionary)
        else { return }
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        // Vertically place the measured text block inside the padded box.
        let measured = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter, CFRange(location: 0, length: 0), nil,
            CGSize(width: inset.width, height: .greatestFiniteMagnitude), nil)
        let blockHeight = min(measured.height, inset.height)
        let blockMinY: CGFloat
        switch verticalAlignment {
        case .top: blockMinY = inset.maxY - blockHeight
        case .center: blockMinY = inset.minY + (inset.height - blockHeight) / 2
        case .bottom: blockMinY = inset.minY
        }
        let textRect = CGRect(x: inset.minX, y: blockMinY,
                              width: inset.width, height: blockHeight)
        context.saveGState()
        context.textMatrix = .identity
        // Bitmap contexts already use Core Text's bottom-left coordinates.
        // Flipping here mirrors glyphs vertically and clips their descenders.
        let path = CGPath(rect: textRect, transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        CTFrameDraw(frame, context)
        context.restoreGState()
    }

    /// Rasterize only visible tiles of one shaped Unicode line. Tiles never
    /// depend on the scrolling offset, so motion only changes CI transforms.
    /// Long lines don't require a full-line bitmap or per-frame text layout.
    private func placeTicker(_ string: String, text: TextSourcePayload,
                             config: TickerOverlayConfiguration,
                             layer: LayerNode, canvas: CGRect) -> CIImage? {
        guard TickerOverlayConfiguration.textValidationError(string) == nil else { return nil }
        let scale = styleScale(canvas)
        let width = Int(max(1, layer.transform.size.width * canvas.width).rounded(.up))
        let height = Int(max(1, layer.transform.size.height * canvas.height).rounded(.up))
        guard width <= 16_384, height <= 2_048 else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        let padding = CGFloat(text.padding) * scale
        let viewport = rect.insetBy(dx: padding, dy: padding)
        guard viewport.width > 0, viewport.height > 0 else { return nil }
        let selectedFont = titleFonts.resolve(requested: text.fontName,
                                             size: max(1, CGFloat(text.fontSize) * scale))
        let font = selectedFont.font
        let descriptor = ["ticker", String(selectedFont.generation), string, CTFontCopyPostScriptName(font) as String,
                          String(Double(CTFontGetSize(font))), text.colorHex].joined(separator: "|")
        let line: CTLine
        if let cached = tickerLines[descriptor] { line = cached }
        else {
            let attributes: [CFString: Any] = [kCTFontAttributeName: font,
                                               kCTForegroundColorAttributeName: cgColor(text.colorHex)]
            guard let value = CFAttributedStringCreate(nil, string as CFString,
                                                       attributes as CFDictionary) else { return nil }
            line = CTLineCreateWithAttributedString(value)
            if tickerLines.count >= 16 { tickerLines.removeAll(keepingCapacity: true) }
            tickerLines[descriptor] = line
        }
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let lineWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let textWidth = max(1, lineWidth.rounded(.up) + 2)
        let cycle = max(1, textWidth + CGFloat(config.clamped().gap) * scale)
        let elapsed = DynamicOverlayStore.shared.state(for: config.runtimeID, autoplay: true,
                                                       at: currentPresentationSeconds)
            .elapsed(at: currentPresentationSeconds)
        let origin = viewport.minX + CGFloat(config.offset(elapsed: elapsed,
            textWidth: Double(textWidth), viewportWidth: Double(viewport.width), scale: Double(scale)))
        let baseline: CGFloat
        switch text.verticalAlignment {
        case .top: baseline = viewport.maxY - ascent
        case .center: baseline = viewport.midY - (ascent - descent) / 2
        case .bottom: baseline = viewport.minY + descent
        }
        var output = CIImage(color: text.backgroundColorHex.map(ciColor) ?? .clear).cropped(to: rect)
        let first = Int(ceil((viewport.minX - origin - textWidth) / cycle))
        let last = Int(floor((viewport.maxX - origin) / cycle))
        guard last >= first, last - first < 16_384 else { return nil }
        let tileSize: CGFloat = 1_024
        for copy in first...last {
            let x = origin + CGFloat(copy) * cycle
            let visibleMin = max(0, viewport.minX - x)
            let visibleMax = min(textWidth, viewport.maxX - x)
            guard visibleMax > visibleMin else { continue }
            let firstTile = Int(floor(visibleMin / tileSize))
            let lastTile = Int(floor((visibleMax - 0.001) / tileSize))
            for tile in firstTile...max(firstTile, lastTile) {
                let tileX = CGFloat(tile) * tileSize
                let tileWidth = Int(min(tileSize, textWidth - tileX).rounded(.up))
                let key = GeneratedKey(descriptor: descriptor + "|\(tile)|\(baseline)",
                                       width: tileWidth, height: height)
                guard let image = generated(key: key, draw: { context, _ in
                    context.textMatrix = .identity
                    context.textPosition = CGPoint(x: 1 - tileX, y: baseline)
                    CTLineDraw(line, context)
                }) else { continue }
                let placed = image.transformed(by: CGAffineTransform(translationX: x + tileX, y: 0))
                    .cropped(to: viewport)
                output = placed.composited(over: output)
            }
        }
        return stylePlaced(content: output.cropped(to: rect), layer: layer, canvas: canvas,
                           pixelWidth: width, pixelHeight: height)
    }

    // MARK: - Nested scenes (S06, issue #96)

    /// The placed, styled image for a nested-scene layer: the referenced
    /// scene's layer stack composited at the layer rect's pixel size (cached
    /// when transitively static), then styled exactly like generated content.
    /// Nil — paint nothing — for a missing/dangling reference, a reference
    /// loop (the path-local `visited` guard), or recursion past
    /// `SceneGraph.maxNestingDepth` (defense beyond the edit-time check).
    private func placeNested(reference: SceneReferencePayload,
                             layer: LayerNode,
                             canvas: CGRect,
                             frames: SourceFrameLookup,
                             sourcePayloads: [SourceDefinitionID: LayerPayload],
                             scenes: [SceneID: Scene],
                             depth: Int,
                             visited: Set<SceneID>) -> CIImage? {
        guard depth < SceneGraph.maxNestingDepth,
              !visited.contains(reference.sceneID),
              let nested = scenes[reference.sceneID] else { return nil }
        let pixelWidth = Int((layer.transform.size.width * canvas.width).rounded())
        let pixelHeight = Int((layer.transform.size.height * canvas.height).rounded())
        guard pixelWidth > 0, pixelHeight > 0 else { return nil }

        let path = visited.union([reference.sceneID])
        let content: CIImage?
        let capturesChat = collectingChat && containsChat(nested, scenes: scenes, visited: path)
        let outerChat = chatMasks
        let outerCollecting = collectingChat
        if !capturesChat { collectingChat = false }
        defer { collectingChat = outerCollecting }
        if capturesChat { chatMasks.removeAll(keepingCapacity: true) }
        if !capturesChat, isStaticContent(nested, scenes: scenes, visited: path) {
            // Static nested scene: one baked raster per content+size, then a
            // texture draw per frame — a static nested scene costs ~nothing.
            let fingerprint = nestedFingerprint(nested, scenes: scenes, visited: path)
            let key = GeneratedKey(descriptor: "nested|\(nested.id)|\(fingerprint)",
                                   width: pixelWidth, height: pixelHeight)
            content = cachedNested(key: key) {
                nestedContent(nested, pixelWidth: pixelWidth, pixelHeight: pixelHeight,
                              frames: frames, sourcePayloads: sourcePayloads,
                              scenes: scenes, depth: depth + 1, visited: path)
            }
        } else {
            content = nestedContent(nested, pixelWidth: pixelWidth, pixelHeight: pixelHeight,
                                    frames: frames, sourcePayloads: sourcePayloads,
                                    scenes: scenes, depth: depth + 1, visited: path)
        }
        if capturesChat {
            let nestedChat = chatMasks; chatMasks = outerChat
            var maskLayer = layer; maskLayer.style.border = .init(); maskLayer.style.shadow = .init()
            placedNestedChat[layer.id] = nestedChat.mapValues { mask in
                stylePlaced(content: mask, layer: maskLayer, canvas: canvas, pixelWidth: pixelWidth, pixelHeight: pixelHeight)
            }
        }
        guard let image = content else { return nil }
        return stylePlaced(content: image, layer: layer, canvas: canvas,
                           pixelWidth: pixelWidth, pixelHeight: pixelHeight)
    }

    private func containsChat(_ scene: Scene, scenes: [SceneID: Scene], visited: Set<SceneID>) -> Bool {
        guard visited.count <= SceneGraph.maxNestingDepth else { return false }
        return scene.layers.contains { layer in
            guard layer.isVisible else { return false }
            if case .text(let text) = layer.payload { return text.recordingChatMessageID != nil }
            if case .scene(let reference) = layer.payload, !visited.contains(reference.sceneID), let child = scenes[reference.sceneID] {
                return containsChat(child, scenes: scenes, visited: visited.union([reference.sceneID]))
            }
            return false
        }
    }

    /// The nested scene's layer stack composited over its OWN canvas rect
    /// (origin 0,0 at the layer rect's pixel size): its explicit background
    /// (else transparent — see the header's background policy), then its
    /// visible layers back-to-front. Project overlays stay outside: they are
    /// output-scope branding above the top-level composition only.
    private func nestedContent(_ scene: Scene,
                               pixelWidth: Int,
                               pixelHeight: Int,
                               frames: SourceFrameLookup,
                               sourcePayloads: [SourceDefinitionID: LayerPayload],
                               scenes: [SceneID: Scene],
                               depth: Int,
                               visited: Set<SceneID>) -> CIImage? {
        let canvas = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
        var output = scene.background.map { backgroundImage($0, canvas: canvas) }
        for layer in scene.layers where layer.isVisible {
            guard let layerImage = image(for: layer, canvas: canvas,
                                         frames: frames, sourcePayloads: sourcePayloads,
                                         scenes: scenes, depth: depth, visited: visited) else {
                continue    // same documented fallback as top-level layers
            }
            if collectingChat { collectChat(layer: layer, image: layerImage, canvas: canvas) }
            output = output.map { layerImage.composited(over: $0) } ?? layerImage
        }
        return output
    }

    /// True when every visible layer of the scene (transitively, through
    /// nested references) paints without a live source — text/shape and
    /// unpainted model-only kinds only. Camera/screen/syphon/media/image/pdf/
    /// web layers make the scene dynamic: its content changes per frame and
    /// must not be cached.
    private func isStaticContent(_ scene: Scene,
                                 scenes: [SceneID: Scene],
                                 visited: Set<SceneID>) -> Bool {
        for layer in scene.layers where layer.isVisible {
            switch layer.payload {
            case .camera, .screen, .syphon, .media, .pdf, .web, .guest:
                return false
            case .image:
                // G01 (issue #81): the layer's VALUE (the payload) is static,
                // but its pixels live in the shared image store — a library
                // replace/relink republishes under the same cache key, which
                // the fingerprint can't see. Re-composite every frame (the
                // image itself is a cached texture, so this costs one draw).
                return false
            case .text(let text):
                // G02 (issue #110): a timed/fly-in title animates per tick —
                // it must never bake into the static nested-scene cache.
                if text.timing?.isActive == true || text.timer != nil || text.ticker != nil
                    || text.guestBinding != nil || TitleTemplate.containsToken(text.text) { return false }
            case .scene(let reference):
                guard !visited.contains(reference.sceneID),
                      let child = scenes[reference.sceneID] else { continue }
                if !isStaticContent(child, scenes: scenes,
                                    visited: visited.union([reference.sceneID])) {
                    return false
                }
            default:
                continue
            }
        }
        return true
    }

    /// The cache fingerprint for a static nested scene: its full value hash
    /// PLUS the transitive fingerprints of every scene it references — a
    /// reference stores only the target's ID, so without the recursion an
    /// edit to a grandchild scene would leave the parent's raster stale.
    private func nestedFingerprint(_ scene: Scene,
                                   scenes: [SceneID: Scene],
                                   visited: Set<SceneID>) -> Int {
        var hasher = Hasher()
        hasher.combine(scene)
        for layer in scene.layers {
            guard case .scene(let reference) = layer.payload,
                  !visited.contains(reference.sceneID),
                  let child = scenes[reference.sceneID] else { continue }
            hasher.combine(nestedFingerprint(child, scenes: scenes,
                                             visited: visited.union([reference.sceneID])))
        }
        return hasher.finalize()
    }

    /// Returns the cached baked raster for a static nested scene, or renders,
    /// bakes (through the CIContext, so the cached value is a texture rather
    /// than a lazy filter graph that would re-evaluate per frame), and
    /// caches it. Shares the generated cache's clear-on-cap bound.
    private func cachedNested(key: GeneratedKey, render: () -> CIImage?) -> CIImage? {
        let fontGeneration = titleFonts.registryGeneration()
        if let cached = nestedCache[key] { return cached }
        if nestedCache.count >= generatedCacheLimit {
            nestedCache.removeAll()
        }
        guard let rendered = render() else { return nil }
        let extent = rendered.extent
        guard !extent.isEmpty, !extent.isInfinite,
              let cgImage = ciContext.createCGImage(rendered, from: extent) else { return nil }
        let baked = CIImage(cgImage: cgImage)
        // A later child can observe a registry change and clear the renderer
        // while this enclosing build still contains an earlier child's font.
        // Such an in-flight frame may finish, but must never become a static
        // nested cache hit after that child advanced the renderer generation.
        if titleFonts.registryGeneration() == fontGeneration { nestedCache[key] = baked }
        return baked
    }

    // MARK: - Colors

    private func ciColor(_ hex: String) -> CIColor {
        let components = HexColor.components(hex)
        return CIColor(red: components.red, green: components.green,
                       blue: components.blue, alpha: components.alpha)
    }

    private func cgColor(_ hex: String) -> CGColor {
        let components = HexColor.components(hex)
        return CGColor(red: components.red, green: components.green,
                       blue: components.blue, alpha: components.alpha)
    }

    /// Places a source image according to the layer's normalized transform.
    /// Camera layers narrower than the canvas take the classic PIP treatment
    /// (fill-crop, rounded corners, edge inset); everything else aspect-fits
    /// centered into its anchor-resolved rect. E01 (issue #101): the layer's
    /// effective source effects (its override, else the bound source's
    /// defaults) reframe the source BEFORE placement (zoom/pan crop, mirror,
    /// rotation) and adjust its picture AFTER (brightness/contrast/saturation/
    /// temperature/tint/gamma) — a bypassed or identity set is a render no-op.
    private func place(source: CIImage,
                       layer: LayerNode,
                       canvas: CGRect,
                       isCamera: Bool) -> CIImage? {
        let sourceEffects = layer.effectiveSourceEffects(defaults: sourceEffectsProvider())
        let keyed = sourceEffects.flatMap { $0.isBypassed ? nil : $0.chromaKey }.map { ColorTransformRenderer.key($0, image: source) } ?? source
        let framed = sourceEffects.map { applyingFraming($0, to: keyed) } ?? keyed
        let extent = framed.extent
        guard extent.width > 0, extent.height > 0 else { return nil }

        let cornerRadius = layer.cornerRadiusEffect.map { CGFloat($0) }

        let placed: CIImage
        if let pair = layerMotionPlan?.pair(for: layer.id) {
            let defaults = sourceEffectsProvider()
            let a = pair.from.effectiveSourceEffects(defaults: defaults).map { applyingFraming($0, to: source) } ?? source
            let b = pair.to.effectiveSourceEffects(defaults: defaults).map { applyingFraming($0, to: source) } ?? source
            let from = placementRect(for: pair.from, extent: a.extent, canvas: canvas, isCamera: isCamera)
            let to = placementRect(for: pair.to, extent: b.extent, canvas: canvas, isCamera: isCamera)
            let t = CGFloat(layerMotionProgress)
            let rect = CGRect(x: from.minX + (to.minX - from.minX) * t,
                              y: from.minY + (to.minY - from.minY) * t,
                              width: from.width + (to.width - from.width) * t,
                              height: from.height + (to.height - from.height) * t)
            var image: CIImage
            if pair.from.transform.frameFormat != nil || pair.to.transform.frameFormat != nil {
                image = centerFilled(framed, in: rect)
            } else {
                image = framed.transformed(by: CGAffineTransform(scaleX: rect.width / extent.width,
                                                                y: rect.height / extent.height))
                image = image.transformed(by: CGAffineTransform(translationX: rect.minX - image.extent.minX,
                                                                y: rect.minY - image.extent.minY))
            }
            let aRadius = legacyRadius(pair.from, isCamera: isCamera)
            let bRadius = legacyRadius(pair.to, isCamera: isCamera)
            image = applyRoundedCorners(image, radius: aRadius + (bRadius - aRadius) * t, rect: rect)
            image = applyingShapeStyle(layer.style, to: image, rect: rect, canvas: canvas)
            placed = rotated(image, degrees: layer.transform.rotationDegrees, around: rect)
        } else if isCamera, layer.transform.frameFormat == nil, layer.transform.size.width < 1 {
            placed = placePIP(source: framed, layer: layer, canvas: canvas,
                              cornerRadius: cornerRadius ?? 16)
        } else {
            placed = placeFit(source: framed, layer: layer, canvas: canvas,
                              cornerRadius: isCamera ? legacyRadius(layer, isCamera: true) : cornerRadius)
        }

        var adjusted = sourceEffects.map { applyingPictureAdjustments($0, to: placed) } ?? placed
        if let effects = sourceEffects, !effects.isBypassed { adjusted = ColorTransformRenderer.lut(effects.lut, image: adjusted) }
        return applyEffects(adjusted, layer: layer, canvas: canvas)
    }

    // MARK: - E01 source effects (issue #101)

    private func legacyRadius(_ layer: LayerNode, isCamera: Bool) -> CGFloat {
        let radius = layer.cornerRadiusEffect.map { CGFloat($0) }
        return radius ?? (isCamera && layer.transform.frameFormat?.fixesDimensions != true && layer.transform.size.width < 1 ? 16 : 0)
    }

    private func placementRect(for layer: LayerNode, extent: CGRect, canvas: CGRect,
                               isCamera: Bool) -> CGRect {
        if isCamera, layer.transform.frameFormat == nil, layer.transform.size.width < 1 {
            let width = canvas.width * max(0.10, min(0.40, layer.transform.size.width))
            var rect = rectInCanvas(for: layer.transform, canvas: canvas,
                                    width: width, height: width * extent.height / extent.width)
            let anchor = anchorFraction(layer.transform.anchor)
            if anchor.x == 0 { rect.origin.x += 24 }
            if anchor.x == 1 { rect.origin.x -= 24 }
            // CI space is bottom-left-origin: a top anchor insets DOWN.
            if anchor.y == 0 { rect.origin.y -= 24 }
            if anchor.y == 1 { rect.origin.y += 24 }
            return rect
        }
        let dimensions = layer.transform.pixelSize(in: canvas.size)
        let box = rectInCanvas(for: layer.transform, canvas: canvas, width: dimensions.width, height: dimensions.height)
        if layer.transform.frameFormat != nil { return box }
        let fit = min(box.width / extent.width, box.height / extent.height)
        let size = CGSize(width: extent.width * fit, height: extent.height * fit)
        return CGRect(x: box.midX - size.width / 2, y: box.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    /// The framing half of a source effect stack, applied to the raw source
    /// image BEFORE placement: mirror (horizontal flip about the extent),
    /// rotation (about the extent center — the rotated extent is what
    /// placement fits into the layer rect, so a 90° turn re-points a sideways
    /// camera instead of cropping it), then the zoom/pan crop (the extent
    /// shrunk by `zoom`, panned within the available slack, so the crop never
    /// leaves the source). All geometry-only — no color work here.
    private func applyingFraming(_ effects: SourceEffects, to source: CIImage) -> CIImage {
        guard !effects.isBypassed, effects.hasFraming else { return source }
        var image = source
        if effects.isMirrored {
            image = image.oriented(.upMirrored)
        }
        if effects.rotationDegrees != 0 {
            let extent = image.extent
            let center = CGPoint(x: extent.midX, y: extent.midY)
            let radians = -CGFloat(effects.rotationDegrees) * .pi / 180
            image = image.transformed(by: CGAffineTransform(translationX: center.x, y: center.y)
                .rotated(by: radians)
                .translatedBy(x: -center.x, y: -center.y))
        }
        let zoom = max(1, effects.zoom)
        if zoom > 1 {
            let extent = image.extent
            let cropWidth = extent.width / zoom
            let cropHeight = extent.height / zoom
            // Pan is a -1...1 fraction of the available slack, so every value
            // keeps the crop inside the source (±1 pins it to that edge).
            let maxDX = (extent.width - cropWidth) / 2
            let maxDY = (extent.height - cropHeight) / 2
            let centerX = extent.midX + CGFloat(effects.panX) * maxDX
            let centerY = extent.midY + CGFloat(effects.panY) * maxDY
            image = image.cropped(to: CGRect(x: centerX - cropWidth / 2,
                                             y: centerY - cropHeight / 2,
                                             width: cropWidth,
                                             height: cropHeight))
        }
        return image
    }

    /// The picture-adjustment half of a source effect stack, applied to the
    /// PLACED layer image (color-only, extent-preserving) through the shared
    /// Core Image pipeline: brightness/contrast/saturation via
    /// CIColorControls, white balance via CITemperatureAndTint (neutral
    /// 6500 K / tint 0 → target), gamma via CIGammaAdjust.
    private func applyingPictureAdjustments(_ effects: SourceEffects, to image: CIImage) -> CIImage {        guard !effects.isBypassed, effects.hasPictureAdjustments else { return image }
        var output = image
        if effects.brightness != 0 || effects.contrast != 1 || effects.saturation != 1 {
            output = output.applyingFilter("CIColorControls", parameters: [
                "inputBrightness": effects.brightness,
                "inputContrast": effects.contrast,
                "inputSaturation": effects.saturation
            ])
        }
        if effects.temperature != SourceEffects.neutralTemperature || effects.tint != 0 {
            output = output.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: CGFloat(SourceEffects.neutralTemperature), y: 0),
                "inputTargetNeutral": CIVector(x: CGFloat(effects.temperature),
                                               y: CGFloat(effects.tint))
            ])
        }
        if effects.gamma != 1 {
            output = output.applyingFilter("CIGammaAdjust", parameters: [
                "inputPower": effects.gamma
            ])
        }
        return output
    }

    // MARK: - E03 background effects (issue #164)

    /// The blur radius (source-resolution pixels) `strength` = 1 maps to.
    private static let maxBackgroundBlurRadius: CGFloat = 48
    /// The mask edge-feather ceiling (pixels) for replacement mode.
    private static let maxMaskFeatherRadius: CGFloat = 8

    /// Recomposites a camera source for its configured background effect:
    /// the segmented person over a blurred copy (blur) or a solid-color
    /// backdrop (replacement). The Vision mask is produced OFF the render
    /// tick by `PersonSegmentationCoordinator` — this method submits the
    /// current buffer (non-blocking, deduplicated per capture frame) and
    /// blends the latest FRESH mask. No fresh mask — unsupported device,
    /// governor suspension, Vision failure, or simply the first frames —
    /// composites the source UNMODIFIED: the clean fallback, and the reason
    /// the output cadence never depends on segmentation.
    private func applyingBackgroundEffect(_ settings: BackgroundEffectSettings,
                                          to source: CIImage,
                                          buffer: CVPixelBuffer,
                                          key: CaptureSourceKey,
                                          orientation: CGImagePropertyOrientation) -> CIImage {
        segmentation.submit(buffer, for: key, settings: settings,
                            frameIntervalMs: currentFrameIntervalMs)
        guard let maskBuffer = segmentation.latestMask(for: key) else {
            return source
        }
        let extent = source.extent
        guard extent.width > 0, extent.height > 0 else { return source }
        // The mask arrives at the segmentation quality's resolution in the
        // buffer's orientation: orient it like the source, then scale and
        // align it to the source extent so the blend matches pixel-for-pixel.
        var mask = CIImage(cvPixelBuffer: maskBuffer).oriented(orientation)
        let maskExtent = mask.extent
        guard maskExtent.width > 0, maskExtent.height > 0 else { return source }
        mask = mask.transformed(by: CGAffineTransform(
            scaleX: extent.width / maskExtent.width, y: extent.height / maskExtent.height))
        mask = mask.transformed(by: CGAffineTransform(
            translationX: extent.minX - mask.extent.minX, y: extent.minY - mask.extent.minY))

        let background: CIImage
        switch settings.mode {
        case .off:
            return source
        case .blur:
            // Clamp before blurring so the blur pulls edge pixels, not
            // transparent black, from outside the frame; crop back after.
            let radius = CGFloat(settings.strength) * Self.maxBackgroundBlurRadius
            background = source.clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: ["inputRadius": radius])
                .cropped(to: extent)
        case .replacement:
            background = CIImage(color: ciColor(settings.replacementColorHex)).cropped(to: extent)
            let feather = CGFloat(settings.strength) * Self.maxMaskFeatherRadius
            if feather > 0 {
                mask = mask.clampedToExtent()
                    .applyingFilter("CIGaussianBlur", parameters: ["inputRadius": feather])
                    .cropped(to: extent)
            }
        }
        return source.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: background,
            kCIInputMaskImageKey: mask
        ])
    }

    /// Aspect-FIT centered in the transform's rect. The rect comes from the
    /// normalized position/size/anchor (top-left-origin graph coordinates
    /// mapped into CI's bottom-left-origin canvas space).
    private func placeFit(source: CIImage,
                          layer: LayerNode,
                          canvas: CGRect,
                          cornerRadius: CGFloat?) -> CIImage {
        let size = layer.transform.pixelSize(in: canvas.size)
        let rect = rectInCanvas(for: layer.transform, canvas: canvas, width: size.width, height: size.height)
        let extent = source.extent
        var image: CIImage
        if layer.transform.frameFormat != nil {
            image = centerFilled(source, in: rect)
        } else {
            let fit = min(rect.width / extent.width, rect.height / extent.height)
            image = source.transformed(by: CGAffineTransform(scaleX: fit, y: fit))
            image = image.transformed(by: CGAffineTransform(
                translationX: rect.midX - image.extent.midX,
                y: rect.midY - image.extent.midY))
        }
        if let cornerRadius, cornerRadius > 0 {
            let paintedRect = layer.payload.isCamera ? image.extent : rect
            image = applyRoundedCorners(image, radius: cornerRadius, rect: paintedRect)
        }
        image = applyingShapeStyle(layer.style, to: image, rect: rect, canvas: canvas)
        return rotated(image, degrees: layer.transform.rotationDegrees, around: rect)
    }

    private func centerFilled(_ source: CIImage, in rect: CGRect) -> CIImage {
        let scale = max(rect.width / source.extent.width, rect.height / source.extent.height)
        let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return scaled.transformed(by: CGAffineTransform(translationX: rect.midX - scaled.extent.midX,
                                                        y: rect.midY - scaled.extent.midY)).cropped(to: rect)
    }

    /// The classic camera PIP: box width = `size.width` (clamped 0.10…0.40) ×
    /// canvas width, height from the source aspect, positioned by the anchor's
    /// canvas corner with a 24 px inset, aspect-FILL cropped, rounded corners.
    private func placePIP(source: CIImage,
                          layer: LayerNode,
                          canvas: CGRect,
                          cornerRadius: CGFloat) -> CIImage {
        let extent = source.extent
        let clampedScale = max(0.10, min(0.40, layer.transform.size.width))
        let boxW = canvas.width * clampedScale
        let boxH = boxW * (extent.height / extent.width)
        let inset: CGFloat = 24

        var rect = rectInCanvas(for: layer.transform, canvas: canvas,
                                width: boxW, height: boxH)
        // The transform positions the box flush with its anchor corner; the
        // inset pushes it inward, away from the canvas edge(s) it is anchored
        // to. CI space is bottom-left-origin, so a top anchor insets DOWN.
        // Keep in sync with `CanvasGeometry.rect(for: LayerNode…)`.
        let anchor = anchorFraction(layer.transform.anchor)
        if anchor.x == 0 { rect.origin.x += inset }
        if anchor.x == 1 { rect.origin.x -= inset }
        if anchor.y == 0 { rect.origin.y -= inset }
        if anchor.y == 1 { rect.origin.y += inset }

        let fill = max(boxW / extent.width, boxH / extent.height)
        var image = source.transformed(by: CGAffineTransform(scaleX: fill, y: fill))
        image = image.transformed(by: CGAffineTransform(
            translationX: rect.minX - image.extent.minX,
            y: rect.minY - image.extent.minY))
        image = image.cropped(to: rect)
        image = applyRoundedCorners(image, radius: cornerRadius, rect: rect)
        image = applyingShapeStyle(layer.style, to: image, rect: rect, canvas: canvas)
        return rotated(image, degrees: layer.transform.rotationDegrees, around: rect)
    }

    /// Resolves a normalized transform into a canvas rect (CI coordinates).
    /// `position` refers to the layer's anchor point; graph coordinates are
    /// top-left-origin, CI is bottom-left-origin.
    private func rectInCanvas(for transform: LayerTransform,
                              canvas: CGRect,
                              width: CGFloat,
                              height: CGFloat) -> CGRect {
        let anchor = anchorFraction(transform.anchor)
        let topLeftX = transform.position.x * canvas.width - anchor.x * width
        let topLeftY = transform.position.y * canvas.height - anchor.y * height
        return CGRect(x: canvas.minX + topLeftX,
                      y: canvas.maxY - topLeftY - height,
                      width: width, height: height)
    }

    /// The layer point `position` refers to, as a 0…1 fraction in
    /// top-left-origin layer space.
    private func anchorFraction(_ anchor: LayerAnchor) -> (x: CGFloat, y: CGFloat) {
        switch anchor {
        case .topLeft: return (0, 0)
        case .topRight: return (1, 0)
        case .bottomLeft: return (0, 1)
        case .bottomRight: return (1, 1)
        case .center: return (0.5, 0.5)
        }
    }

    private func applyEffects(_ image: CIImage, layer: LayerNode, canvas: CGRect) -> CIImage {
        var image = image
        for effect in layer.effects {
            switch effect {
            case .opacity(let value):
                image = image.applyingFilter("CIColorMatrix", parameters: [
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(value))
                ])
            case .cornerRadius:
                break   // applied during placement, where the rect is known
            case .border, .chromaKey:
                break   // legacy border is superseded by `LayerStyle.border`
                        // (G03); chromaKey is E02's seam in the styling pass
            }
        }
        // G03: the style's resting opacity multiplies any legacy fade value.
        let opacity = layer.style.opacity
        if opacity < 0.999 {
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(max(0, opacity)))
            ])
        }
        return applyingShadow(layer.style, to: image, canvas: canvas)
    }

    // MARK: - G03 layer styling (issue #106)

    /// Reference-pixel scale: style geometry is authored against the 1080p
    /// canvas and scales with the render height (the text `fontSize`
    /// precedent), so a style renders identically at any encode resolution.
    private func styleScale(_ canvas: CGRect) -> CGFloat {
        canvas.height / 1080
    }

    /// The pre-rotation styling pass over a placed layer image: shape mask →
    /// border → perspective tilt. `rect` is the layer's anchor-resolved
    /// canvas rect (CI coordinates). Non-destructive and alpha-preserving:
    /// the mask is an alpha blend, the border an overlaid stroke raster, and
    /// perspective a corner projection of the layer box.
    private func applyingShapeStyle(_ style: LayerStyle, to image: CIImage,
                                    rect: CGRect, canvas: CGRect) -> CIImage {
        var image = image
        if style.hasMask {
            image = applyingMask(style.mask, to: image, rect: rect, canvas: canvas)
        }
        if style.hasBorder {
            image = applyingBorder(style.border, maskShape: style.mask, to: image,
                                   rect: rect, canvas: canvas)
        }
        if style.hasPerspective {
            image = applyingPerspective(style.perspective, to: image, rect: rect, canvas: canvas)
        }
        return image
    }

    /// Clips the layer image to the style mask's alpha. An unresolvable
    /// custom mask is the documented no-op (the P03 asset seam).
    private func applyingMask(_ mask: LayerMask, to image: CIImage,
                              rect: CGRect, canvas: CGRect) -> CIImage {
        guard let maskImage = maskImage(for: mask, rect: rect, canvas: canvas) else {
            return image
        }
        return image.applyingFilter("CIBlendWithAlphaMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.empty(),
            kCIInputMaskImageKey: maskImage
        ])
    }

    /// The mask image covering `rect`: the shape raster (cached by shape +
    /// pixel size through the generated-content cache), feathered, then
    /// optionally inverted. Feather blurs WITHOUT clamping so the edge fades
    /// to transparent rather than smearing edge pixels outward.
    private func maskImage(for mask: LayerMask, rect: CGRect, canvas: CGRect) -> CIImage? {
        let scale = styleScale(canvas)
        let pixelWidth = Int(rect.width.rounded())
        let pixelHeight = Int(rect.height.rounded())
        guard pixelWidth > 0, pixelHeight > 0 else { return nil }
        let radius = min(CGFloat(mask.cornerRadius) * scale,
                         min(rect.width, rect.height) / 2)
        let shapeImage: CIImage?
        switch mask.shape {
        case .none:
            return nil
        case .rectangle:
            if radius > 0 {
                shapeImage = generated(key: GeneratedKey(descriptor: "g03mask|rounded|\(radius)",
                                                         width: pixelWidth,
                                                         height: pixelHeight)) { context, bounds in
                    context.setFillColor(CGColor(gray: 1, alpha: 1))
                    context.addPath(CGPath(roundedRect: bounds, cornerWidth: radius,
                                           cornerHeight: radius, transform: nil))
                    context.fillPath()
                }
            } else {
                shapeImage = CIImage(color: .white)
                    .cropped(to: CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
            }
        case .circle:
            shapeImage = generated(key: GeneratedKey(descriptor: "g03mask|ellipse",
                                                     width: pixelWidth,
                                                     height: pixelHeight)) { context, bounds in
                context.setFillColor(CGColor(gray: 1, alpha: 1))
                context.fillEllipse(in: bounds)
            }
        case .custom:
            // P03 asset-library seam: no render path resolves asset
            // identifiers yet, so a custom mask renders the layer UNMASKED.
            return nil
        }
        guard var result = shapeImage else { return nil }
        result = result.transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY))
        let feather = CGFloat(mask.feather) * scale
        if feather > 0 {
            result = result.applyingFilter("CIGaussianBlur", parameters: ["inputRadius": feather])
        }
        if mask.isInverted {
            // Alpha invert: white wherever the mask is transparent.
            result = CIImage.empty().applyingFilter("CIBlendWithAlphaMask", parameters: [
                kCIInputBackgroundImageKey: CIImage(color: .white),
                kCIInputMaskImageKey: result
            ])
        }
        return result
    }

    /// The border stroke composited over the (masked) layer image. The
    /// stroke is rasterized INSIDE the rect (inset by half the line width)
    /// through the generated-content cache and follows the mask shape:
    /// ellipse for a circle mask, rounded rect for a rectangle mask, the
    /// plain rect otherwise.
    private func applyingBorder(_ border: LayerBorder, maskShape mask: LayerMask,
                                to image: CIImage, rect: CGRect, canvas: CGRect) -> CIImage {
        let scale = styleScale(canvas)
        let pixelWidth = Int(rect.width.rounded())
        let pixelHeight = Int(rect.height.rounded())
        let width = CGFloat(border.width) * scale
        guard pixelWidth > 0, pixelHeight > 0, width > 0 else { return image }
        let radius: CGFloat = mask.shape == .rectangle
            ? min(CGFloat(mask.cornerRadius) * scale, min(rect.width, rect.height) / 2)
            : 0
        let descriptor = "g03border|\(mask.shape.rawValue)|\(radius)|\(width)|\(border.colorHex)"
        let strokeImage = generated(key: GeneratedKey(descriptor: descriptor,
                                                      width: pixelWidth,
                                                      height: pixelHeight)) { context, bounds in
            let lineRect = bounds.insetBy(dx: width / 2, dy: width / 2)
            guard lineRect.width > 0, lineRect.height > 0 else { return }
            context.setStrokeColor(cgColor(border.colorHex))
            context.setLineWidth(width)
            if mask.shape == .circle {
                context.strokeEllipse(in: lineRect)
            } else if radius > 0 {
                context.addPath(CGPath(roundedRect: lineRect, cornerWidth: radius,
                                       cornerHeight: radius, transform: nil))
                context.strokePath()
            } else {
                context.stroke(lineRect)
            }
        }
        guard var stroke = strokeImage else { return image }
        stroke = stroke.transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY))
        return stroke.composited(over: image)
    }

    /// The perspective tilt: the layer image is cropped to its box (content
    /// outside the box is definitionally clipped under a tilt) and its
    /// corners projected through the pitch/yaw model. The projection helper
    /// works in y-down space; the renderer flips in and out of it (CI is
    /// bottom-left-origin), so the quad here is exactly the quad
    /// `CanvasGeometry` draws for the selection bounds.
    private func applyingPerspective(_ perspective: LayerPerspective, to image: CIImage,
                                     rect: CGRect, canvas: CGRect) -> CIImage {
        guard !perspective.isIdentity else { return image }
        let downRect = CGRect(x: rect.minX, y: canvas.maxY - rect.maxY,
                              width: rect.width, height: rect.height)
        let projected = perspective.projectedCorners(of: downRect)
        func ciPoint(_ point: CGPoint) -> CIVector {
            CIVector(x: point.x, y: canvas.maxY - point.y)
        }
        return image.cropped(to: rect).applyingFilter("CIPerspectiveTransform", parameters: [
            "inputTopLeft": ciPoint(projected.topLeft),
            "inputTopRight": ciPoint(projected.topRight),
            "inputBottomRight": ciPoint(projected.bottomRight),
            "inputBottomLeft": ciPoint(projected.bottomLeft)
        ])
    }

    /// The drop shadow composited UNDER the finished layer image: the
    /// styled silhouette (the shadow color masked by the layer's alpha),
    /// blurred and offset. Runs after opacity so the shadow dims with the
    /// layer. Decorative: excluded from the canvas selection bounds.
    private func applyingShadow(_ style: LayerStyle, to image: CIImage, canvas: CGRect) -> CIImage {
        let shadow = style.shadow
        guard shadow.isEnabled else { return image }
        let extent = image.extent
        guard !extent.isEmpty, !extent.isInfinite else { return image }
        let scale = styleScale(canvas)
        let components = HexColor.components(shadow.colorHex)
        var silhouette = CIImage(color: CIColor(red: components.red, green: components.green,
                                                blue: components.blue, alpha: components.alpha))
            .cropped(to: extent)
            .applyingFilter("CIBlendWithAlphaMask", parameters: [
                kCIInputBackgroundImageKey: CIImage.empty(),
                kCIInputMaskImageKey: image
            ])
        let radius = CGFloat(shadow.radius) * scale
        if radius > 0 {
            silhouette = silhouette.applyingFilter("CIGaussianBlur", parameters: ["inputRadius": radius])
        }
        // CI is bottom-left-origin: the +y-down offset becomes -y.
        silhouette = silhouette.transformed(by: CGAffineTransform(
            translationX: CGFloat(shadow.offsetX) * scale,
            y: -CGFloat(shadow.offsetY) * scale))
        return image.composited(over: silhouette)
    }

    private func rotated(_ image: CIImage, degrees: Double, around rect: CGRect) -> CIImage {
        guard degrees != 0 else { return image }
        let radians = -CGFloat(degrees) * .pi / 180   // clockwise in top-left semantics
        let center = CGPoint(x: rect.midX, y: rect.midY)
        return image.transformed(by: CGAffineTransform(translationX: center.x, y: center.y)
            .rotated(by: radians)
            .translatedBy(x: -center.x, y: -center.y))
    }

    // MARK: - Output buffer + timing

    private func makeSampleBuffer(from pixelBuffer: CVPixelBuffer,
                                  presentationTime: CMTime,
                                  frameDuration: CMTime) -> CMSampleBuffer? {
        let format: CMVideoFormatDescription
        if let formatDescription {
            format = formatDescription
        } else {
            var created: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &created) == noErr,
                  let created else { return nil }
            formatDescription = created
            format = created
        }

        var timing = CMSampleTimingInfo(duration: frameDuration,
                                        presentationTimeStamp: presentationTime,
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }

    func setFrameAllocator(_ allocator: RawVideoResourceBank) {
        guard frameAllocator?.id != allocator.id else { return }
        frameAllocator = allocator
        pool = nil
        formatDescription = nil
    }

    private func ensurePool(width: Int, height: Int) -> CVPixelBufferPool? {
        if let pool, width == poolWidth, height == poolHeight {
            return pool
        }
        var attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ]
        if !usesSoftwareRendering {
            attrs[kCVPixelBufferMetalCompatibilityKey as String] = true
            attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]()
        }
        var newPool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil,
                                      attrs as CFDictionary, &newPool) == kCVReturnSuccess else {
            return nil
        }
        pool = newPool
        poolWidth = width
        poolHeight = height
        formatDescription = nil
        return newPool
    }

    private func applyRoundedCorners(_ image: CIImage,
                                     radius: CGFloat,
                                     rect: CGRect) -> CIImage {
        let effectiveRadius = min(radius, min(rect.width, rect.height) / 2)
        guard effectiveRadius > 0, let mask = roundedCornerMask(radius: effectiveRadius, rect: rect) else { return image }
        return image.applyingFilter("CIBlendWithAlphaMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.empty(),
            kCIInputMaskImageKey: mask
        ])
    }

    private static func cachedBrandIcon(named name: String) -> CGImage? {
        if let hit = brandIcons.get(name) { return hit }
        guard let image = NSImage(named: name)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        brandIcons.set(name, image: image)
        return image
    }

    private func roundedCornerMask(radius: CGFloat, rect: CGRect) -> CIImage? {
        let key = RoundedMaskKey(
            x: Int(rect.origin.x.rounded()),
            y: Int(rect.origin.y.rounded()),
            width: Int(rect.size.width.rounded()),
            height: Int(rect.size.height.rounded()),
            radiusTenths: Int((radius * 10).rounded())
        )
        if let cached = roundedMaskCache[key] {
            return cached
        }
        guard let generator = roundedRectangleGenerator else { return nil }
        generator.setValue(CIVector(cgRect: rect), forKey: "inputExtent")
        generator.setValue(radius, forKey: "inputRadius")
        generator.setValue(CIColor.white, forKey: "inputColor")
        guard let mask = generator.outputImage else { return nil }
        if roundedMaskOrder.count >= 16 {
            roundedMaskCache.removeValue(forKey: roundedMaskOrder.removeFirst())
        }
        roundedMaskCache[key] = mask
        roundedMaskOrder.append(key)
        return mask
    }
}
