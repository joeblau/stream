import AVFoundation
import Combine
import Foundation
import StreamCore

private final class GeometryPixels: @unchecked Sendable {
    let buffer: CVPixelBuffer
    init(_ buffer: CVPixelBuffer) { self.buffer = buffer }
}

@MainActor
enum LayerGeometryHarness {
    private static func require(_ value: @autoclosure () -> Bool, _ message: String) throws {
        if !value() { throw NSError(domain: "LayerGeometryHarness", code: 1,
            userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    static func run(workspace: StudioWorkspace) async throws {
        let runtime = workspace.runtime, dispatcher = runtime.dispatcher
        let store = runtime.sceneStore, preview = runtime.previewProgram
        let layer = LayerNode(name: "Keyboard geometry shape", payload: .shape(.init()),
                              transform: .init(position: .init(x: 0.123456789123, y: 0.2),
                                               size: .init(width: 0.5, height: 0.4), anchor: .center))
        let other = LayerNode(name: "Other layer", payload: .shape(.init()), transform: .fullscreen)
        let scene = Scene(name: "Geometry scene", layers: [layer, other])
        let second = Scene(name: "Other scene", layers: [layer, other])
        store.scenes = [scene, second]; store.selectedID = scene.id
        store.selectedLayerIDs = [layer.id]
        preview.stage(scene); _ = preview.take()
        let program = preview.programScene
        func current() -> LayerNode { preview.stagedScene!.layers.first { $0.id == layer.id }! }
        func editor() -> LayerGeometryEditor {
            LayerGeometryEditor(workspace: workspace, runtime: runtime, sceneID: scene.id, layer: current())
        }
        let edit = editor()
        edit.draft.values[.width] = "60"
        edit.draft.values[.rotation] = "15"
        try require(current() == layer && preview.programScene == program && !dispatcher.state.canUndo,
                    "Typing geometry mutated scene, Program or undo history")
        let savedDraft = edit.draft
        // Real same-scene publications, analogous to inspector refreshes, must
        // not replace this draft or its stable StateObject-owned presentation.
        for _ in 0..<50 { preview.stage(preview.stagedScene) }
        try require(edit.draft == savedDraft && !edit.isRetired, "Unrelated scene publications lost the draft")
        var live = current(); live.style.opacity = 0.7; live.transform.anchor = .bottomRight
        live.transform.position.y = 0.3; live.name = "Renamed geometry layer"
        var liveScene = preview.stagedScene!; liveScene.layers[0] = live
        preview.applyStagedEdit(liveScene)
        try require(edit.layerName == live.name && edit.anchor == .bottomRight && edit.draft == savedDraft,
                    "Live metadata update lost draft or retained stale operation name")
        // Adjacent drag→Apply→Apply: no sleeps and no undo-history reset.
        var dragged = live.transform; dragged.position.x = 0.35
        dispatcher.execute(.setLayerTransform(layer.id, dragged, in: scene.id))
        try require(edit.apply(), "First explicit Apply failed")
        let applied = current().transform
        try require(applied.size.width == 0.6 && applied.rotationDegrees == 15 && applied.position == dragged.position
                    && applied.anchor == dragged.anchor && current().style == live.style,
                    "Apply lost nonedited transform/style fields")
        edit.draft.values[.height] = "50"
        try require(edit.apply(), "Second explicit Apply failed")
        let appliedTwice = current().transform
        dispatcher.execute(.undo)
        try require(current().transform == applied, "Second Apply merged with first Apply")
        dispatcher.execute(.undo)
        try require(current().transform == dragged, "Apply merged with preceding drag")
        dispatcher.execute(.undo)
        try require(current().transform == live.transform, "Preceding drag undo was lost")
        dispatcher.execute(.redo); dispatcher.execute(.redo); dispatcher.execute(.redo)
        try require(current().transform == appliedTwice && preview.programScene == program
                    && store.selectedLayerIDs == [layer.id] && store.selectedID == scene.id,
                    "Redo/Apply changed Program, scene selection or layer identity")
        let conflict = editor(); conflict.draft.values[.width] = "70"
        var concurrent = current().transform; concurrent.size.width = 0.65
        dispatcher.execute(.setLayerTransform(layer.id, concurrent, in: scene.id))
        try require(!conflict.apply() && current().transform == concurrent && conflict.error != nil,
                    "Draft silently overwrote a newer edit to the same geometry field")
        conflict.reload(); conflict.draft.values[.width] = "70"
        try require(conflict.apply(), "Explicit reload did not recover a conflicted draft")
        let locked = editor(); locked.draft.values[.rotation] = "30"
        dispatcher.execute(.setLayerLocked(layer.id, locked: true, in: scene.id))
        let beforeLockAttempt = current()
        try require(!locked.apply() && current() == beforeLockAttempt, "Numeric Apply bypassed current layer lock")
        dispatcher.execute(.setLayerLocked(layer.id, locked: false, in: scene.id))
        let staleSelection = editor(); staleSelection.draft.values[.rotation] = "45"
        store.selectedLayerIDs = [other.id]; store.selectedLayerIDs = [layer.id]
        try require(staleSelection.isRetired && !staleSelection.apply(), "Selection A→B→A revived old draft authority")
        let selectionPresentation = LayerGeometryPresentation(workspace: workspace, runtime: runtime,
                                                               sceneID: scene.id, layer: current())
        let retiredSelection = selectionPresentation.editor
        retiredSelection.draft.values[.rotation] = "45"
        // These closures capture the same immutable editor as the actual view's
        // bindings and buttons; none may inherit a later presentation's draft.
        let oldBinding: (String) -> Void = { retiredSelection.draft.values[.rotation] = $0 }
        let oldApply = { retiredSelection.apply() }
        let oldRecovery = { selectionPresentation.startNewDraft(replacing: retiredSelection) }
        store.selectedLayerIDs = [other.id]
        try require(!oldRecovery() && selectionPresentation.editor === retiredSelection,
                    "Recovery accepted a target that is no longer selected")
        store.selectedLayerIDs = [layer.id]
        try require(selectionPresentation.canStartNewDraft(replacing: retiredSelection) && oldRecovery(),
                    "Rapid selection A→B→A left the visible presentation without recovery")
        let currentSelection = selectionPresentation.editor
        try require(currentSelection !== retiredSelection && retiredSelection.isRetired && !currentSelection.isRetired
                    && currentSelection.draft == LayerGeometryDraft(current().transform),
                    "Recovery revived an old editor or retained its discarded draft")
        var publications = 0
        let observation = selectionPresentation.objectWillChange.sink { publications += 1 }
        currentSelection.draft.values[.rotation] = "25"
        try require(publications > 0, "Current editor changes were not forwarded to its presentation")
        let beforeStaleCallbacks = publications
        let freshDraft = currentSelection.draft
        oldBinding("75")
        try require(!oldRecovery() && !oldApply() && retiredSelection.isRetired
                    && selectionPresentation.editor === currentSelection && currentSelection.draft == freshDraft
                    && publications == beforeStaleCallbacks,
                    "Old binding, Apply or recovery changed a newer dirty presentation")
        try require(currentSelection.apply() && current().transform.rotationDegrees == 25,
                    "New presentation failed to apply after selection recovery")
        observation.cancel()
        let staleScene = editor(); staleScene.draft.values[.rotation] = "45"
        let retainedScene = preview.stagedScene!
        preview.stage(second); preview.stage(retainedScene)
        try require(staleScene.isRetired && !staleScene.apply(), "Staged scene A→B→A revived old draft authority")
        try boundaries(current().transform, canvas: dispatcher.state.activeProfile.canvasSize)
        try cameraRendering()
        let profilePresentation = LayerGeometryPresentation(workspace: workspace, runtime: runtime,
                                                            sceneID: scene.id, layer: current())
        let profileEdit = profilePresentation.editor; profileEdit.draft.values[.rotation] = "45"
        let originalProfile = dispatcher.state.activeProfile
        runtime.settings.draft.outputProfile = originalProfile.with(canvasWidth: 640, canvasHeight: 360)
        dispatcher.execute(.applySettings)
        try require(dispatcher.state.activeProfile != originalProfile && profileEdit.isRetired && !profileEdit.apply(),
                    "Actual applied output profile replacement did not retire geometry draft")
        try require(profilePresentation.startNewDraft(replacing: profileEdit),
                    "Same-runtime profile Apply left no way to replace the retired visible draft")
        let currentProfileEdit = profilePresentation.editor
        try require(currentProfileEdit !== profileEdit && profileEdit.isRetired
                    && currentProfileEdit.draft == LayerGeometryDraft(current().transform),
                    "Profile recovery did not start a distinct draft from current layer values")
        let beforeProfileApply = current().transform
        currentProfileEdit.draft.values[.height] = "1"
        try require(!currentProfileEdit.apply() && current().transform == beforeProfileApply,
                    "Recovered profile draft accepted height below four current-canvas pixels")
        currentProfileEdit.draft.values[.height] = "2"
        try require(currentProfileEdit.apply() && current().transform.size.height == 0.02,
                    "Recovered profile draft did not use the current 360-pixel canvas")
        let display = LayerNode.fullscreenScreen()
        var displayScene = preview.stagedScene!
        displayScene.layers.append(display)
        dispatcher.execute(.updateScene(displayScene))
        store.selectedLayerIDs = [display.id]
        let canvas = dispatcher.state.activeProfile.canvasSize
        for format in [LayerFrameFormat.fullHD, .mobile1080] {
            let currentDisplay = preview.stagedScene!.layers.first { $0.id == display.id }!
            let transform = currentDisplay.transform.applyingFrameFormat(format, in: canvas)
            dispatcher.execute(.setLayerTransform(display.id, transform, in: scene.id), coalescing: false)
            let updatedDisplay = preview.stagedScene!.layers.first { $0.id == display.id }!
            try require(updatedDisplay.transform.pixelSize(in: canvas) == format.dimensions(in: canvas) &&
                        updatedDisplay.payload == display.payload && store.selectedLayerIDs == [display.id],
                        "Changing a selected screen’s resolution lost its dimensions, source or selection")
        }
        dispatcher.execute(.undo)
        try require(preview.stagedScene?.layers.first { $0.id == display.id }?.transform.frameFormat == .fullHD,
                    "Undo did not restore the screen layer’s previous resolution")
        // Application layers own an inline capture target. Changing Properties
        // must change the capture key and survive a scene save and undo.
        var application = ScreenSourcePayload(target: .application, targetIdentifier: "fixture.application")
        application.opensApplication = true
        var appScene = preview.stagedScene!
        let appLayer = LayerNode(name: "Fixture application", payload: .screen(application), transform: .fullscreen)
        appScene.layers.append(appLayer)
        dispatcher.execute(.updateScene(appScene))
        store.selectedLayerIDs = [appLayer.id]
        let appEditor = LayerGeometryEditor(workspace: workspace, runtime: runtime, sceneID: scene.id, layer: appLayer)
        appEditor.setFrameFormat(.mobile1080)
        let saved = try JSONDecoder().decode(Scene.self, from: JSONEncoder().encode(preview.stagedScene!))
        let restored = saved.layers.first { $0.id == appLayer.id }!
        application.applicationFrameFormat = .mobile1080
        try require(restored.transform.frameFormat == .mobile1080 &&
                    CaptureSourceKey.demanded(layers: [restored], sources: []) == [.screen(application)],
                    "Application capture lost its launch target or diverged from the layer resolution")
        dispatcher.execute(.undo)
        try require(preview.stagedScene?.layers.first(where: { $0.id == appLayer.id }) == appLayer,
                    "Undo did not restore application capture geometry")
        store.selectedLayerIDs = [layer.id]
        let staleRuntimePresentation = LayerGeometryPresentation(workspace: workspace, runtime: runtime,
                                                                 sceneID: scene.id, layer: current())
        let staleRuntime = staleRuntimePresentation.editor; staleRuntime.draft.values[.rotation] = "60"
        let oldScene = preview.stagedScene
        await workspace.restore(.init(url: DesktopStorage.projectDirectory, document: store.document))
        let replacementScene = workspace.runtime.previewProgram.stagedScene
        try require(workspace.runtime !== runtime && staleRuntime.isRetired && !staleRuntime.apply()
                    && !staleRuntimePresentation.startNewDraft(replacing: staleRuntime)
                    && preview.stagedScene == oldScene && workspace.runtime.previewProgram.stagedScene == replacementScene,
                    "Actual project switch allowed an old geometry Apply to edit a project")
        try require(!runtime.controller.isPreviewing && !workspace.runtime.controller.isPreviewing,
                    "Geometry fixture activated physical capture")
        print("PASS: shipping geometry draft/editor/dispatcher; no mutation while typing, live refresh preservation, field merge/conflict, drag→Apply→Apply undo/redo, locks, selection/scene/profile/runtime retirement")
        print("PASS: shipping presentation replaces retired selection/profile drafts with current values; old binding/Apply/recovery cannot replace a newer dirty draft; current publications and Apply retained")
    }

    private static func boundaries(_ base: LayerTransform, canvas: CGSize) throws {
        func resolve(_ field: LayerGeometryDraft.Field, _ value: String) -> Result<LayerTransform, LayerGeometryDraft.GeometryError> {
            var draft = LayerGeometryDraft(base); draft.values[field] = value
            return draft.resolved(baseline: base, current: base, canvas: canvas)
        }
        for value in ["", "unfinished-", "nan", "inf", "-inf", "1e309", "0", "-10", "0.00000001"] {
            if case .success = resolve(.width, value) { throw NSError(domain: "GeometryBoundary", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid width accepted: \(value)"]) }
        }
        for (field, value) in [(LayerGeometryDraft.Field.x, "1e307"), (.rotation, "1e308"), (.height, "1e308")] {
            if case .success = resolve(field, value) { throw NSError(domain: "GeometryBoundary", code: 2, userInfo: [NSLocalizedDescriptionKey: "Nonfinite downstream arithmetic accepted"]) }
        }
        var hugeRaster = LayerGeometryDraft(base)
        hugeRaster.values[.width] = "1000000000"; hugeRaster.values[.height] = "1000000000"
        if case .success = hugeRaster.resolved(baseline: base, current: base, canvas: canvas) {
            try require(false, "Individually safe dimensions overflowed renderer width*height*4 accounting")
        }
        var nearCacheOverflow = base
        nearCacheOverflow.size = .init(width: 4 / canvas.width,
                                      height: Double(Int.max / 16 - 2048) / canvas.height)
        let heightPixels = Int((nearCacheOverflow.size.height * canvas.height).rounded(.up))
        let pixelProduct = 4.multipliedReportingOverflow(by: heightPixels)
        let byteProduct = pixelProduct.partialValue.multipliedReportingOverflow(by: 4)
        try require(!pixelProduct.overflow && !byteProduct.overflow
                    && byteProduct.partialValue.addingReportingOverflow(SceneRenderer.generatedCacheByteLimit).overflow,
                    "Cache-addition negative control did not isolate safe product/overflowing sum")
        var cacheDraft = LayerGeometryDraft(nearCacheOverflow); cacheDraft.values[.rotation] = "30"
        if case .success = cacheDraft.resolved(baseline: nearCacheOverflow, current: nearCacheOverflow, canvas: canvas) {
            try require(false, "Safe raster byte count overflowed existing-cache addition")
        }
        if case .success(let value) = resolve(.x, "-25") {
            try require(value.position.x == -0.25, "Off-canvas position was clamped")
        } else { try require(false, "Valid off-canvas position refused") }
        if case .success(let value) = resolve(.width, "150") {
            try require(value.size.width == 1.5, "Enlarged layer was clamped")
        } else { try require(false, "Valid enlarged width refused") }
        var precise = base; precise.position.x = 0.123456789123
        var unchanged = LayerGeometryDraft(precise); unchanged.values[.rotation] = "90"
        if case .success(let value) = unchanged.resolved(baseline: precise, current: precise, canvas: canvas) {
            try require(value.position == precise.position && value.anchor == precise.anchor, "Formatted untouched values lost precision")
            let rect = CanvasGeometry.rect(for: value, canvas: canvas)
            let corners = CanvasGeometry.corners(of: rect, degrees: value.rotationDegrees)
            try require(corners.allSatisfy { $0.x.isFinite && $0.y.isFinite }
                        && CanvasGeometry.midpoint(corners[0], corners[1]).x.isFinite,
                        "Accepted geometry produced nonfinite actual selection chrome")
        } else { try require(false, "Valid rotation refused") }
        print("PASS: actual geometry parsing rejects invalid/overflow/midpoint cases; preserves ordinary off-canvas/enlarged values and untouched precision")
    }

    private static func cameraRendering() throws {
        let base = LayerTransform(position: .init(x: 0.5, y: 0.5), size: .init(width: 0.4, height: 0.9), anchor: .center)
        let canvas = CGSize(width: 320, height: 180)
        func proposal(_ width: String, _ height: String? = nil) -> Result<LayerTransform, LayerGeometryDraft.GeometryError> {
            var draft = LayerGeometryDraft(base); draft.values[.width] = width
            if let height { draft.values[.height] = height }
            return draft.resolved(baseline: base, current: base, canvas: canvas, isCamera: true)
        }
        for width in ["5", "75"] {
            if case .success = proposal(width) { try require(false, "Camera input silently accepted renderer-clamped PIP width") }
        }
        if case .success = proposal("30", "50") { try require(false, "Camera input accepted ignored PIP height") }
        guard case .success(let pip) = proposal("30"), case .success(let box) = proposal("100", "50") else {
            try require(false, "Valid camera PIP/box transition refused"); return
        }
        let buffer = CMSampleBufferGetImageBuffer(try ProgramRecordingFixtures.video(at: 0.5))!
        let pixels = GeometryPixels(buffer)
        let frames = SourceFrameLookup(camera: { _ in .init(buffer: pixels.buffer, position: .back) }, screen: { _ in pixels.buffer })
        let renderer = SceneRenderer()
        func bounds(_ transform: LayerTransform, payload: LayerPayload = .camera(.init()), outputSize: CGSize = CGSize(width: 320, height: 180), radius: Double? = nil) throws -> CGSize {
            var layer = LayerNode(name: "Synthetic source", payload: payload, transform: transform)
            if let radius { layer.effects = [.cornerRadius(radius)] }
            let scene = Scene(name: "Owned synthetic camera geometry", layers: [layer])
            guard let frame = renderer.render(scene: scene, overlayContext: .empty, canvasSize: outputSize, frames: frames,
                sourcePayloads: [:], scenes: [scene.id: scene], presentationTime: .zero,
                frameDuration: CMTime(value: 1, timescale: 30), sequence: 1), let output = frame.pixelBuffer else {
                throw NSError(domain: "GeometryRender", code: 1)
            }
            CVPixelBufferLockBaseAddress(output, .readOnly); defer { CVPixelBufferUnlockBaseAddress(output, .readOnly) }
            let bytes = CVPixelBufferGetBaseAddress(output)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(output)
            var minX = Int(outputSize.width), maxX = -1, minY = Int(outputSize.height), maxY = -1
            for y in 0..<Int(outputSize.height) { for x in 0..<Int(outputSize.width) where bytes[y * stride + x * 4 + 2] > 128 {
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            } }
            if let radius {
                for x in [minX, maxX] { for y in [minY, maxY] {
                    try require(x >= 0 && y >= 0 && (bytes[y * stride + x * 4 + 2] > 128) == (radius == 0),
                                "Camera corner pixels did not match the selected radius")
                } }
                try require(bytes[((minY + maxY) / 2) * stride + ((minX + maxX) / 2) * 4 + 2] > 128,
                            "Rounding removed the center of the camera")
            }
            return CGSize(width: maxX - minX + 1, height: maxY - minY + 1)
        }
        let pipBounds = try bounds(pip), boxBounds = try bounds(box)
        try require(abs(pipBounds.width - 96) <= 2 && abs(pipBounds.height - 54) <= 2,
                    "Actual camera PIP did not use width/source-aspect semantics: \(pipBounds)")
        try require(abs(boxBounds.width - 160) <= 2 && abs(boxBounds.height - 90) <= 2,
                    "Actual camera box did not retain source aspect fit: \(boxBounds)")
        for transform in [pip, box, LayerTransform.fullscreen] {
            _ = try bounds(transform, radius: 0)
            _ = try bounds(transform, radius: 20)
        }
        var formatted = pip
        for format in LayerFrameFormat.allCases.filter({ !$0.fixesDimensions }) {
            formatted.frameFormat = format
            let expected = formatted.pixelSize(in: canvas)
            for payload in [LayerPayload.camera(.init()), .screen(.init())] {
                let actual = try bounds(formatted, payload: payload)
                try require(abs(actual.width - expected.width) <= 2 && abs(actual.height - expected.height) <= 2,
                            "Formatted source did not fill its frame: \(format), \(actual)")
            }
        }
        var insetCamera = LayerNode.cameraPIP(corner: .bottomRight, scale: 0.4)
        let original = CanvasGeometry.rect(for: insetCamera, canvas: canvas)
        for format in [LayerFrameFormat.classic, .square, .landscape, .portrait, .tall] {
            insetCamera.transform = CanvasGeometry.applyingFrameFormat(format, to: insetCamera, canvas: canvas)
            let rect = CanvasGeometry.rect(for: insetCamera, canvas: canvas)
            let ratio = format.dimensions(in: canvas)
            try require(abs(rect.maxX - original.maxX) < 0.001 && abs(rect.maxY - original.maxY) < 0.001 &&
                        rect.minY >= -0.001 && abs(rect.width / rect.height - ratio.width / ratio.height) < 0.001,
                        "Changing camera PIP aspect moved its anchor, clipped the frame or lost its ratio")
        }
        let fill = pip.applyingFrameFormat(.programFrame, in: canvas)
        for size in [canvas, CGSize(width: 180, height: 320)] {
            let painted = try bounds(fill, payload: .screen(.init()), outputSize: size)
            try require(painted == size, "Screen did not paint the full Program frame: \(painted) of \(size)")
        }
        formatted.frameFormat = .dci2K
        let decoded = try JSONDecoder().decode(LayerTransform.self, from: JSONEncoder().encode(formatted))
        try require(decoded == formatted && decoded.pixelSize(in: canvas) == CGSize(width: 2048, height: 1080),
                    "Fixed layer dimensions changed during persistence")
        print("PASS: actual synthetic SceneRenderer camera PIP \(pipBounds) and ordinary box \(boxBounds), matching disclosed source framing; no device capture")
    }
}
