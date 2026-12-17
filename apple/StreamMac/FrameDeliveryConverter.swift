import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import Metal
import os.lock

enum FrameDeliveryTransferError: Error {
    case invalidFrame, unsupportedFormat, invalidGeometry, aliasedStorage
    case copyFailed, renderFailed, sampleFailed, cadenceSkipped
}

/// Shared GPU blit engine for packed BGRA IOSurface-to-IOSurface copies.
/// Owns ONE Metal device, ONE dedicated command queue, and ONE CVMetalTextureCache
/// guarded by `os_unfair_lock`. All copies commit and `waitUntilCompleted()`
/// synchronously before returning, releasing every `CVMetalTexture` inside the
/// call so zero `CVPixelBuffer` borrows outlive the transfer.
private final class MetalPixelBlitter: @unchecked Sendable {
    private struct SendableCFDictionary: @unchecked Sendable {
        let value: CFDictionary
    }

    static let shared = MetalPixelBlitter()
    static let minBlitBytes = 131_072 // 128 KiB: keep tiny test frames on CPU

    private static let shaderReadTextureAttrs = SendableCFDictionary(
        value: NSDictionary(
            object: NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
            forKey: kCVMetalTextureUsage as NSString
        ) as CFDictionary
    )
    private static let renderTargetTextureAttrs = SendableCFDictionary(
        value: NSDictionary(
            object: NSNumber(value: MTLTextureUsage.renderTarget.rawValue | MTLTextureUsage.shaderRead.rawValue),
            forKey: kCVMetalTextureUsage as NSString
        ) as CFDictionary
    )

    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let lock: UnsafeMutablePointer<os_unfair_lock_s>
    private var textureCache: CVMetalTextureCache?
    private var blitCount: UInt64 = 0

    private init() {
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock_s())
        if let device = MTLCreateSystemDefaultDevice(),
           let queue = device.makeCommandQueue() {
            self.device = device
            self.commandQueue = queue
            self.textureCache = Self.makeTextureCache(device: device)
        } else {
            self.device = nil
            self.commandQueue = nil
            self.textureCache = nil
        }
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    private static func makeTextureCache(device: MTLDevice) -> CVMetalTextureCache? {
        var cache: CVMetalTextureCache?
        let attrs: [String: Double] = [kCVMetalTextureCacheMaximumTextureAgeKey as String: 0.5]
        guard CVMetalTextureCacheCreate(nil, attrs as CFDictionary, device, nil, &cache) == kCVReturnSuccess else {
            return nil
        }
        return cache
    }

    /// Immediately evict all cached textures so retired banks never remain pinned.
    func flush() {
        guard let device else { return }
        let oldCache: CVMetalTextureCache?
        os_unfair_lock_lock(lock)
        if let current = textureCache {
            CVMetalTextureCacheFlush(current, 0)
            oldCache = current
            textureCache = Self.makeTextureCache(device: device)
            blitCount = 0
        } else {
            oldCache = nil
        }
        os_unfair_lock_unlock(lock)
        withExtendedLifetime(oldCache) {}
    }

    /// Returns `true` when `queue` belongs to the same Metal device as this blitter,
    /// enabling GPU-to-GPU FIFO chaining onto the renderer's command queue without a CPU wait.
    func canUseCommandQueue(_ queue: MTLCommandQueue) -> Bool {
        guard let device else { return false }
        return queue.device.registryID == device.registryID
    }

    private func resolveCommandQueue(_ preferredCommandQueue: MTLCommandQueue?) -> MTLCommandQueue? {
        guard let device else { return nil }
        if let preferredCommandQueue, preferredCommandQueue.device.registryID == device.registryID {
            return preferredCommandQueue
        }
        return commandQueue
    }

    /// Single-target GPU blit (zero array allocations).
    /// `duringWait` runs synchronously on the calling thread after `cb.commit()`
    /// and before `cb.waitUntilCompleted()` so CPU metadata work overlaps GPU DMA.
    func blitCopy(from input: CVPixelBuffer, into output: CVPixelBuffer,
                  preferredCommandQueue: MTLCommandQueue? = nil,
                  duringWait: () -> Void = {}) -> Bool {
        guard let device, let queue = resolveCommandQueue(preferredCommandQueue),
              input !== output,
              let srcSurf = CVPixelBufferGetIOSurface(input)?.takeUnretainedValue(),
              let dstSurf = CVPixelBufferGetIOSurface(output)?.takeUnretainedValue() else {
            return false
        }
        let width = CVPixelBufferGetWidth(input), height = CVPixelBufferGetHeight(input)
        let activeRowBytes = width * 4
        guard activeRowBytes * height >= Self.minBlitBytes,
              width == CVPixelBufferGetWidth(output),
              height == CVPixelBufferGetHeight(output),
              CVPixelBufferGetBytesPerRow(input) == activeRowBytes,
              CVPixelBufferGetBytesPerRow(output) == activeRowBytes,
              IOSurfaceGetBytesPerRow(srcSurf) == activeRowBytes,
              IOSurfaceGetBytesPerRow(dstSurf) == activeRowBytes,
              IOSurfaceGetID(srcSurf) != IOSurfaceGetID(dstSurf) else {
            return false
        }

        var srcCVTexOpt: CVMetalTexture?
        var dstCVTexOpt: CVMetalTexture?
        os_unfair_lock_lock(lock)
        if textureCache == nil { textureCache = Self.makeTextureCache(device: device) }
        if let cache = textureCache {
            let sRes = CVMetalTextureCacheCreateTextureFromImage(
                nil, cache, input, Self.shaderReadTextureAttrs.value, .bgra8Unorm, width, height, 0, &srcCVTexOpt
            )
            if sRes == kCVReturnSuccess {
                _ = CVMetalTextureCacheCreateTextureFromImage(
                    nil, cache, output, Self.renderTargetTextureAttrs.value, .bgra8Unorm, width, height, 0, &dstCVTexOpt
                )
            }
            blitCount &+= 1
            if (blitCount & 0xFF) == 0 {
                CVMetalTextureCacheFlush(cache, 0)
            }
        }
        os_unfair_lock_unlock(lock)

        guard let srcCVTex = srcCVTexOpt,
              let dstCVTex = dstCVTexOpt,
              let srcTex = CVMetalTextureGetTexture(srcCVTex),
              let dstTex = CVMetalTextureGetTexture(dstCVTex),
              let cb = queue.makeCommandBufferWithUnretainedReferences() ?? queue.makeCommandBuffer(),
              let blit = cb.makeBlitCommandEncoder() else {
            return false
        }

        let origin = MTLOrigin(x: 0, y: 0, z: 0)
        let size = MTLSize(width: width, height: height, depth: 1)
        blit.copy(
            from: srcTex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin, sourceSize: size,
            to: dstTex, destinationSlice: 0, destinationLevel: 0, destinationOrigin: origin
        )
        blit.endEncoding()
        withExtendedLifetime((srcCVTex, dstCVTex, srcTex, dstTex)) {
            cb.commit()
            duringWait()
            cb.waitUntilCompleted()
        }
        return cb.status == .completed
    }

    /// Two-target GPU blit fan-out in ONE `MTLCommandBuffer` (zero array allocations).
    private func blitCopy(from input: CVPixelBuffer, into output0: CVPixelBuffer, _ output1: CVPixelBuffer,
                          preferredCommandQueue: MTLCommandQueue?,
                          duringWait: () -> Void) -> Bool {
        guard let device, let queue = resolveCommandQueue(preferredCommandQueue),
              input !== output0, input !== output1, output0 !== output1,
              let srcSurf = CVPixelBufferGetIOSurface(input)?.takeUnretainedValue(),
              let dstSurf0 = CVPixelBufferGetIOSurface(output0)?.takeUnretainedValue(),
              let dstSurf1 = CVPixelBufferGetIOSurface(output1)?.takeUnretainedValue() else {
            return false
        }
        let width = CVPixelBufferGetWidth(input), height = CVPixelBufferGetHeight(input)
        let activeRowBytes = width * 4
        guard activeRowBytes * height >= Self.minBlitBytes,
              width == CVPixelBufferGetWidth(output0), height == CVPixelBufferGetHeight(output0),
              width == CVPixelBufferGetWidth(output1), height == CVPixelBufferGetHeight(output1),
              CVPixelBufferGetBytesPerRow(input) == activeRowBytes,
              CVPixelBufferGetBytesPerRow(output0) == activeRowBytes,
              CVPixelBufferGetBytesPerRow(output1) == activeRowBytes,
              IOSurfaceGetBytesPerRow(srcSurf) == activeRowBytes,
              IOSurfaceGetBytesPerRow(dstSurf0) == activeRowBytes,
              IOSurfaceGetBytesPerRow(dstSurf1) == activeRowBytes else {
            return false
        }
        let srcID = IOSurfaceGetID(srcSurf)
        let dstID0 = IOSurfaceGetID(dstSurf0)
        let dstID1 = IOSurfaceGetID(dstSurf1)
        guard dstID0 != srcID, dstID1 != srcID, dstID0 != dstID1 else { return false }

        var srcCVTexOpt: CVMetalTexture?
        var dstCVTex0Opt: CVMetalTexture?
        var dstCVTex1Opt: CVMetalTexture?
        os_unfair_lock_lock(lock)
        if textureCache == nil { textureCache = Self.makeTextureCache(device: device) }
        if let cache = textureCache {
            let srcAttrs = Self.shaderReadTextureAttrs.value
            let dstAttrs = Self.renderTargetTextureAttrs.value
            if CVMetalTextureCacheCreateTextureFromImage(
                nil, cache, input, srcAttrs, .bgra8Unorm, width, height, 0, &srcCVTexOpt
            ) == kCVReturnSuccess,
               CVMetalTextureCacheCreateTextureFromImage(
                nil, cache, output0, dstAttrs, .bgra8Unorm, width, height, 0, &dstCVTex0Opt
            ) == kCVReturnSuccess {
                _ = CVMetalTextureCacheCreateTextureFromImage(
                    nil, cache, output1, dstAttrs, .bgra8Unorm, width, height, 0, &dstCVTex1Opt
                )
            }
            blitCount &+= 1
            if (blitCount & 0xFF) == 0 {
                CVMetalTextureCacheFlush(cache, 0)
            }
        }
        os_unfair_lock_unlock(lock)

        guard let srcCVTex = srcCVTexOpt,
              let dstCVTex0 = dstCVTex0Opt,
              let dstCVTex1 = dstCVTex1Opt,
              let srcTex = CVMetalTextureGetTexture(srcCVTex),
              let dstTex0 = CVMetalTextureGetTexture(dstCVTex0),
              let dstTex1 = CVMetalTextureGetTexture(dstCVTex1),
              let cb = queue.makeCommandBufferWithUnretainedReferences() ?? queue.makeCommandBuffer(),
              let blit = cb.makeBlitCommandEncoder() else {
            return false
        }

        let origin = MTLOrigin(x: 0, y: 0, z: 0)
        let size = MTLSize(width: width, height: height, depth: 1)
        blit.copy(
            from: srcTex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin, sourceSize: size,
            to: dstTex0, destinationSlice: 0, destinationLevel: 0, destinationOrigin: origin
        )
        blit.copy(
            from: srcTex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin, sourceSize: size,
            to: dstTex1, destinationSlice: 0, destinationLevel: 0, destinationOrigin: origin
        )
        blit.endEncoding()
        withExtendedLifetime((srcCVTex, dstCVTex0, dstCVTex1, srcTex, dstTex0, dstTex1)) {
            cb.commit()
            duringWait()
            cb.waitUntilCompleted()
        }
        return cb.status == .completed
    }

    /// Multi-target GPU blit fan-out in ONE `MTLCommandBuffer` + ONE `MTLBlitCommandEncoder`.
    /// `duringWait` runs synchronously on the calling thread after `cb.commit()`
    /// and before `cb.waitUntilCompleted()` so CPU metadata work overlaps GPU DMA.
    func blitCopy(from input: CVPixelBuffer, into outputs: [CVPixelBuffer],
                  preferredCommandQueue: MTLCommandQueue? = nil,
                  duringWait: () -> Void = {}) -> Bool {
        if outputs.count == 1 {
            return blitCopy(from: input, into: outputs[0], preferredCommandQueue: preferredCommandQueue, duringWait: duringWait)
        }
        if outputs.count == 2 {
            return blitCopy(from: input, into: outputs[0], outputs[1], preferredCommandQueue: preferredCommandQueue, duringWait: duringWait)
        }
        guard !outputs.isEmpty,
              let device, let queue = resolveCommandQueue(preferredCommandQueue),
              let srcSurf = CVPixelBufferGetIOSurface(input)?.takeUnretainedValue() else {
            return false
        }
        let width = CVPixelBufferGetWidth(input), height = CVPixelBufferGetHeight(input)
        let activeRowBytes = width * 4
        guard activeRowBytes * height >= Self.minBlitBytes,
              CVPixelBufferGetBytesPerRow(input) == activeRowBytes,
              IOSurfaceGetBytesPerRow(srcSurf) == activeRowBytes else {
            return false
        }
        let srcID = IOSurfaceGetID(srcSurf)
        for i in 0..<outputs.count {
            let output = outputs[i]
            guard output !== input,
                  CVPixelBufferGetWidth(output) == width,
                  CVPixelBufferGetHeight(output) == height,
                  CVPixelBufferGetBytesPerRow(output) == activeRowBytes,
                  let dstSurf = CVPixelBufferGetIOSurface(output)?.takeUnretainedValue(),
                  IOSurfaceGetBytesPerRow(dstSurf) == activeRowBytes else {
                return false
            }
            let dstID = IOSurfaceGetID(dstSurf)
            guard dstID != srcID else { return false }
            for j in 0..<i {
                if let prevSurf = CVPixelBufferGetIOSurface(outputs[j])?.takeUnretainedValue(),
                   IOSurfaceGetID(prevSurf) == dstID {
                    return false
                }
            }
        }

        var srcCVTexOpt: CVMetalTexture?
        var dstCVTexs: [CVMetalTexture] = []
        dstCVTexs.reserveCapacity(outputs.count)
        var wrappedAll = false

        os_unfair_lock_lock(lock)
        if textureCache == nil { textureCache = Self.makeTextureCache(device: device) }
        if let cache = textureCache {
            let srcAttrs = Self.shaderReadTextureAttrs.value
            let dstAttrs = Self.renderTargetTextureAttrs.value
            if CVMetalTextureCacheCreateTextureFromImage(
                nil, cache, input, srcAttrs, .bgra8Unorm, width, height, 0, &srcCVTexOpt
            ) == kCVReturnSuccess, srcCVTexOpt != nil {
                wrappedAll = true
                for output in outputs {
                    var dstTexOpt: CVMetalTexture?
                    guard CVMetalTextureCacheCreateTextureFromImage(
                        nil, cache, output, dstAttrs, .bgra8Unorm, width, height, 0, &dstTexOpt
                    ) == kCVReturnSuccess, let dstTex = dstTexOpt else {
                        wrappedAll = false
                        break
                    }
                    dstCVTexs.append(dstTex)
                }
            }
            blitCount &+= 1
            if (blitCount & 0xFF) == 0 {
                CVMetalTextureCacheFlush(cache, 0)
            }
        }
        os_unfair_lock_unlock(lock)

        guard wrappedAll,
              let srcCVTex = srcCVTexOpt,
              let srcTex = CVMetalTextureGetTexture(srcCVTex) else {
            return false
        }
        var dstTexs: [MTLTexture] = []
        dstTexs.reserveCapacity(dstCVTexs.count)
        for cvTex in dstCVTexs {
            guard let tex = CVMetalTextureGetTexture(cvTex) else { return false }
            dstTexs.append(tex)
        }
        guard let cb = queue.makeCommandBufferWithUnretainedReferences() ?? queue.makeCommandBuffer(),
              let blit = cb.makeBlitCommandEncoder() else {
            return false
        }

        let origin = MTLOrigin(x: 0, y: 0, z: 0)
        let size = MTLSize(width: width, height: height, depth: 1)
        for dstTex in dstTexs {
            blit.copy(
                from: srcTex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin, sourceSize: size,
                to: dstTex, destinationSlice: 0, destinationLevel: 0, destinationOrigin: origin
            )
        }
        blit.endEncoding()
        withExtendedLifetime((srcCVTex, dstCVTexs, srcTex, dstTexs)) {
            cb.commit()
            duringWait()
            cb.waitUntilCompleted()
        }
        return cb.status == .completed
    }

    /// Validates and wraps up to 3 destination IOSurface-backed BGRA buffers
    /// as Metal render targets (without `.shaderWrite`) via the shared locked
    /// `CVMetalTextureCache`, which is automatically flushed on bank retirement.
    func wrapRenderTargets(_ outputs: [CVPixelBuffer],
                           width: Int,
                           height: Int,
                           sourceBuffer: CVPixelBuffer,
                           sourceSurfaceID: IOSurfaceID,
                           deviceRegistryID: UInt64) -> (cvTextures: [CVMetalTexture], textures: [MTLTexture])? {
        guard !outputs.isEmpty, outputs.count <= 3,
              let device, device.registryID == deviceRegistryID else {
            return nil
        }
        let activeRowBytes = width * 4
        var surfaceID0: IOSurfaceID = 0
        var surfaceID1: IOSurfaceID = 0
        for i in 0..<outputs.count {
            let output = outputs[i]
            guard output !== sourceBuffer,
                  CVPixelBufferGetPixelFormatType(output) == kCVPixelFormatType_32BGRA,
                  !CVPixelBufferIsPlanar(output),
                  CVPixelBufferGetWidth(output) == width,
                  CVPixelBufferGetHeight(output) == height,
                  CVPixelBufferGetBytesPerRow(output) == activeRowBytes,
                  let dstSurf = CVPixelBufferGetIOSurface(output)?.takeUnretainedValue(),
                  IOSurfaceGetBytesPerRow(dstSurf) == activeRowBytes else {
                return nil
            }
            let dstID = IOSurfaceGetID(dstSurf)
            guard dstID != sourceSurfaceID else { return nil }
            if i == 0 {
                surfaceID0 = dstID
            } else if i == 1 {
                guard dstID != surfaceID0 else { return nil }
                surfaceID1 = dstID
            } else {
                guard dstID != surfaceID0, dstID != surfaceID1 else { return nil }
            }
        }

        var dstCVTexs: [CVMetalTexture] = []
        dstCVTexs.reserveCapacity(outputs.count)
        var wrappedAll = false

        os_unfair_lock_lock(lock)
        if textureCache == nil { textureCache = Self.makeTextureCache(device: device) }
        if let cache = textureCache {
            wrappedAll = true
            let attrs = Self.renderTargetTextureAttrs.value
            for output in outputs {
                var dstTexOpt: CVMetalTexture?
                guard CVMetalTextureCacheCreateTextureFromImage(
                    nil, cache, output, attrs, .bgra8Unorm, width, height, 0, &dstTexOpt
                ) == kCVReturnSuccess, let dstTex = dstTexOpt else {
                    wrappedAll = false
                    break
                }
                dstCVTexs.append(dstTex)
            }
            blitCount &+= 1
            if (blitCount & 0xFF) == 0 {
                CVMetalTextureCacheFlush(cache, 0)
            }
        }
        os_unfair_lock_unlock(lock)

        guard wrappedAll else { return nil }
        var dstTexs: [MTLTexture] = []
        dstTexs.reserveCapacity(dstCVTexs.count)
        for cvTex in dstCVTexs {
            guard let tex = CVMetalTextureGetTexture(cvTex) else { return nil }
            dstTexs.append(tex)
        }
        return (dstCVTexs, dstTexs)
    }
}

/// Only successful camera enqueues advance this clock, matching the original
/// producer's pre-conversion 30 fps check. This short lock is never held across
/// CI, CMIO, a consumer callback or any asynchronous operation.
final class FrameDeliveryCameraCadence: @unchecked Sendable {
    private let lock = NSLock()
    private var lastPTS = CMTime.invalid
    func permits(_ pts: CMTime) -> Bool {
        guard pts.isNumeric else { return false }
        lock.lock(); defer { lock.unlock() }
        return !lastPTS.isNumeric || CMTimeCompare(pts - lastPTS, CMTime(value: 1, timescale: 30)) >= 0
    }
    func didEnqueue(_ pts: CMTime) {
        lock.lock(); defer { lock.unlock() }
        if !lastPTS.isNumeric || CMTimeCompare(pts, lastPTS) > 0 { lastPTS = pts }
    }
}

/// The broker is the only caller that may hand this helper a compositor borrow.
/// It owns no pool and invokes no consumer, codec or CMIO operation. Allocation
/// belongs to the admitted bank; a successful return contains only that bank's
/// completed private pixels and bounded value metadata.
final class FrameDeliveryConverter: @unchecked Sendable {
    static let gpuBlitMinBytes = MetalPixelBlitter.minBlitBytes

    private static let sharedContext = CIContext(options: [.cacheIntermediates: false])
    private static let sharedCopyOnly = FrameDeliveryConverter(copyOnly: ())
    private static let deviceRGB = CGColorSpaceCreateDeviceRGB()
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB)

    private let context: CIContext?
    private let formatLock = NSLock()
    private var cachedFormatKey: FormatCacheKey?
    private var cachedFormatDescription: CMVideoFormatDescription?

    private struct FormatCacheKey: Equatable {
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let pixelFormat: OSType
        let primaries: String?
        let transfer: String?
        let matrix: String?
        let hasColorSpace: Bool
        let colorSpaceName: String?
    }

    private struct ColorMetadataSnapshot {
        let primaries: CFTypeRef?
        let transfer: CFTypeRef?
        let matrix: CFTypeRef?
        let gamma: CFTypeRef?
        let iccProfile: CFTypeRef?
        let pixelAspectRatio: CFTypeRef?
        let cleanAperture: CFTypeRef?
        let colorSpace: CGColorSpace?
        let hasComplexAttachment: Bool
        let primariesName: String?
        let transferName: String?
        let matrixName: String?
        let colorSpaceName: String?
    }

    init() { context = Self.sharedContext }
    private init(copyOnly: Void) { context = nil }

    func flushTextureCache() {
        MetalPixelBlitter.shared.flush()
    }

    /// Wraps up to 3 eligible destination BGRA IOSurface buffers as Metal
    /// render-target textures using the broker converter's shared locked
    /// `CVMetalTextureCache` (flushed automatically when banks retire).
    static func wrapDeferredRenderTargets(
        _ outputs: [CVPixelBuffer],
        width: Int,
        height: Int,
        sourceBuffer: CVPixelBuffer,
        sourceSurfaceID: IOSurfaceID,
        deviceRegistryID: UInt64
    ) -> (cvTextures: [CVMetalTexture], textures: [MTLTexture])? {
        MetalPixelBlitter.shared.wrapRenderTargets(
            outputs,
            width: width,
            height: height,
            sourceBuffer: sourceBuffer,
            sourceSurfaceID: sourceSurfaceID,
            deviceRegistryID: deviceRegistryID
        )
    }

    static func copy(source: CMSampleBuffer, into bank: RawVideoResourceBank) throws -> CMSampleBuffer {
        let output = try bank.allocatePixelBuffer()
        return try sharedCopyOnly.prepare(source, into: output, transfer: .copyBGRA)
    }

    private static func resolveChainedQueue(for sourceGPUFence: FrameGPUFence?) -> MTLCommandQueue? {
        guard let sourceGPUFence else { return nil }
        if sourceGPUFence.isDeferred {
            // A deferred fence has not submitted its render CB yet unless
            // already completed; complete it before reading from `input`.
            sourceGPUFence.wait()
            return nil
        }
        if let renderQueue = sourceGPUFence.gpuCommandQueue as? MTLCommandQueue,
           MetalPixelBlitter.shared.canUseCommandQueue(renderQueue) {
            return renderQueue
        }
        sourceGPUFence.wait()
        return nil
    }

    func prepare(_ source: CMSampleBuffer, into output: CVPixelBuffer,
                 transfer: FrameDeliveryTransfer,
                 sourceGPUFence: FrameGPUFence? = nil) throws -> CMSampleBuffer {
        guard CMSampleBufferDataIsReady(source), CMSampleBufferGetNumSamples(source) == 1,
              CMSampleBufferGetPresentationTimeStamp(source).isNumeric,
              let input = CMSampleBufferGetImageBuffer(source) else { throw FrameDeliveryTransferError.invalidFrame }
        try Self.validate(input)
        try Self.validate(output)
        guard input !== output else { throw FrameDeliveryTransferError.aliasedStorage }
        if let from = CVPixelBufferGetIOSurface(input)?.takeUnretainedValue(),
           let to = CVPixelBufferGetIOSurface(output)?.takeUnretainedValue(),
           IOSurfaceGetID(from) == IOSurfaceGetID(to) { throw FrameDeliveryTransferError.aliasedStorage }

        let pts = CMSampleBufferGetPresentationTimeStamp(source)
        let duration: CMTime, decodeTime: CMTime
        let description: CMVideoFormatDescription
        var chatPaint: [RecordingChatPaint] = []

        switch transfer {
        case .copyBGRA:
            guard CVPixelBufferGetWidth(input) == CVPixelBufferGetWidth(output),
                  CVPixelBufferGetHeight(input) == CVPixelBufferGetHeight(output) else {
                throw FrameDeliveryTransferError.invalidGeometry
            }
            var metadataSnapshot: ColorMetadataSnapshot?
            var metadataError: Error?
            let runDuringWait = {
                do {
                    let snap = try Self.extractColorMetadata(from: input)
                    Self.applyColorMetadata(snap, to: output)
                    metadataSnapshot = snap
                } catch {
                    metadataError = error
                }
                chatPaint = RecordingChatPaint.read(source)
            }
            let deferredDone = sourceGPUFence?.tryExecuteCopy(into: output, duringWait: runDuringWait) ?? false
            if !deferredDone {
                let chainedQueue = Self.resolveChainedQueue(for: sourceGPUFence)
                let gpuBlitted = MetalPixelBlitter.shared.blitCopy(
                    from: input,
                    into: output,
                    preferredCommandQueue: chainedQueue,
                    duringWait: runDuringWait
                )
                if gpuBlitted {
                    sourceGPUFence?.markCompleted()
                } else {
                    sourceGPUFence?.wait()
                    try Self.copyPixelsCPU(input, into: output)
                    if metadataSnapshot == nil && metadataError == nil {
                        runDuringWait()
                    }
                }
            }
            if let metadataError { throw metadataError }
            guard let snap = metadataSnapshot else { throw FrameDeliveryTransferError.copyFailed }
            description = try formatDescription(for: output, metadata: snap)
            duration = CMSampleBufferGetDuration(source)
            decodeTime = CMSampleBufferGetDecodeTimeStamp(source)
        case .aspectFitBGRA:
            sourceGPUFence?.wait()
            try render(input, into: output, referenceCanvas: nil)
            description = try formatDescription(for: output)
            duration = CMSampleBufferGetDuration(source)
            decodeTime = CMSampleBufferGetDecodeTimeStamp(source)
        case .virtualCameraBGRA(let referenceCanvas, let cadence):
            guard cadence?.permits(pts) != false else {
                throw FrameDeliveryTransferError.cadenceSkipped
            }
            if let referenceCanvas {
                guard referenceCanvas.width.isFinite, referenceCanvas.height.isFinite,
                      referenceCanvas.width > 0, referenceCanvas.height > 0,
                      referenceCanvas.width <= 4096, referenceCanvas.height <= 4096 else {
                    throw FrameDeliveryTransferError.invalidGeometry
                }
            }
            sourceGPUFence?.wait()
            try render(input, into: output, referenceCanvas: referenceCanvas)
            description = try formatDescription(for: output)
            duration = CMTime(value: 1, timescale: 30)
            decodeTime = .invalid
        }

        var timing = CMSampleTimingInfo(duration: duration,
            presentationTimeStamp: pts,
            decodeTimeStamp: decodeTime)
        var result: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: output,
            formatDescription: description, sampleTiming: &timing, sampleBufferOut: &result) == noErr,
              let result else { throw FrameDeliveryTransferError.sampleFailed }
        if !chatPaint.isEmpty {
            // This metadata deliberately does not propagate through Core Media.
            // Decode/validate/re-encode its bounded values instead of retaining
            // an arbitrary source attachment graph or losing recorder evidence.
            RecordingChatPaint.attach(chatPaint, to: result)
        }
        return result
    }

    /// Batched `.copyBGRA` fan-out from one borrowed source frame into `K`
    /// independently allocated destination pixel buffers in ONE GPU blit command
    /// buffer. Per-output validation/copy failures never discard healthy siblings.
    func prepareCopyBatch(source: CMSampleBuffer, outputs: [CVPixelBuffer],
                          sourceGPUFence: FrameGPUFence? = nil) -> [Result<CMSampleBuffer, Error>] {
        guard !outputs.isEmpty else { return [] }
        guard CMSampleBufferDataIsReady(source), CMSampleBufferGetNumSamples(source) == 1,
              CMSampleBufferGetPresentationTimeStamp(source).isNumeric,
              let input = CMSampleBufferGetImageBuffer(source) else {
            return Array(repeating: .failure(FrameDeliveryTransferError.invalidFrame), count: outputs.count)
        }
        do {
            try Self.validate(input)
        } catch {
            return Array(repeating: .failure(error), count: outputs.count)
        }

        let inputWidth = CVPixelBufferGetWidth(input)
        let inputHeight = CVPixelBufferGetHeight(input)
        let inputSurfaceID: IOSurfaceID? = CVPixelBufferGetIOSurface(input).map {
            IOSurfaceGetID($0.takeUnretainedValue())
        }

        var results = [Result<CMSampleBuffer, Error>?](repeating: nil, count: outputs.count)
        var validIndices: [Int] = []
        var validOutputs: [CVPixelBuffer] = []
        validIndices.reserveCapacity(outputs.count)
        validOutputs.reserveCapacity(outputs.count)

        for idx in 0..<outputs.count {
            let output = outputs[idx]
            do {
                try Self.validate(output)
            } catch {
                results[idx] = .failure(error)
                continue
            }
            guard input !== output else {
                results[idx] = .failure(FrameDeliveryTransferError.aliasedStorage)
                continue
            }
            if let inputSurfaceID,
               let outSurface = CVPixelBufferGetIOSurface(output)?.takeUnretainedValue(),
               IOSurfaceGetID(outSurface) == inputSurfaceID {
                results[idx] = .failure(FrameDeliveryTransferError.aliasedStorage)
                continue
            }
            guard CVPixelBufferGetWidth(output) == inputWidth,
                  CVPixelBufferGetHeight(output) == inputHeight else {
                results[idx] = .failure(FrameDeliveryTransferError.invalidGeometry)
                continue
            }
            validIndices.append(idx)
            validOutputs.append(output)
        }

        guard !validOutputs.isEmpty else {
            return results.map { $0 ?? .failure(FrameDeliveryTransferError.copyFailed) }
        }

        var metadataSnapshot: ColorMetadataSnapshot?
        var metadataError: Error?
        var chatPaint: [RecordingChatPaint] = []

        let runDuringWait = {
            do {
                let snap = try Self.extractColorMetadata(from: input)
                for output in validOutputs {
                    Self.applyColorMetadata(snap, to: output)
                }
                metadataSnapshot = snap
            } catch {
                metadataError = error
            }
            chatPaint = RecordingChatPaint.read(source)
        }

        let deferredDone = sourceGPUFence?.tryExecuteCopy(into: validOutputs, duringWait: runDuringWait) ?? false
        if !deferredDone {
            let chainedQueue = Self.resolveChainedQueue(for: sourceGPUFence)
            let gpuBlitted = MetalPixelBlitter.shared.blitCopy(
                from: input,
                into: validOutputs,
                preferredCommandQueue: chainedQueue,
                duringWait: runDuringWait
            )

            if gpuBlitted {
                sourceGPUFence?.markCompleted()
            } else {
                sourceGPUFence?.wait()
                for i in 0..<validOutputs.count {
                    do {
                        try Self.copyPixelsCPU(input, into: validOutputs[i])
                    } catch {
                        results[validIndices[i]] = .failure(error)
                    }
                }
                if metadataSnapshot == nil && metadataError == nil {
                    do {
                        let snap = try Self.extractColorMetadata(from: input)
                        for i in 0..<validOutputs.count where results[validIndices[i]] == nil {
                            Self.applyColorMetadata(snap, to: validOutputs[i])
                        }
                        metadataSnapshot = snap
                    } catch {
                        metadataError = error
                    }
                    chatPaint = RecordingChatPaint.read(source)
                }
            }
        }

        if let metadataError {
            for outIdx in validIndices where results[outIdx] == nil {
                results[outIdx] = .failure(metadataError)
            }
            return results.map { $0 ?? .failure(metadataError) }
        }

        guard let snap = metadataSnapshot else {
            return results.map { $0 ?? .failure(FrameDeliveryTransferError.copyFailed) }
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(source)
        let duration = CMSampleBufferGetDuration(source)
        let decodeTime = CMSampleBufferGetDecodeTimeStamp(source)
        var firstStride: Int?
        var firstDescription: CMVideoFormatDescription?

        for i in 0..<validIndices.count {
            let outIdx = validIndices[i]
            if results[outIdx] != nil { continue }
            let output = validOutputs[i]
            do {
                let stride = CVPixelBufferGetBytesPerRow(output)
                let description: CMVideoFormatDescription
                if let cached = firstDescription, firstStride == stride {
                    description = cached
                } else {
                    let created = try formatDescription(for: output, metadata: snap)
                    if firstDescription == nil {
                        firstStride = stride
                        firstDescription = created
                    }
                    description = created
                }
                var timing = CMSampleTimingInfo(duration: duration,
                    presentationTimeStamp: pts,
                    decodeTimeStamp: decodeTime)
                var sample: CMSampleBuffer?
                guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: output,
                    formatDescription: description, sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
                      let sample else {
                    throw FrameDeliveryTransferError.sampleFailed
                }
                if !chatPaint.isEmpty {
                    RecordingChatPaint.attach(chatPaint, to: sample)
                }
                results[outIdx] = .success(sample)
            } catch {
                results[outIdx] = .failure(error)
            }
        }

        return results.map { $0 ?? .failure(FrameDeliveryTransferError.sampleFailed) }
    }

    private func formatDescription(for output: CVPixelBuffer, metadata: ColorMetadataSnapshot) throws -> CMVideoFormatDescription {
        let key: FormatCacheKey?
        if !metadata.hasComplexAttachment {
            let candidate = FormatCacheKey(
                width: CVPixelBufferGetWidth(output),
                height: CVPixelBufferGetHeight(output),
                bytesPerRow: CVPixelBufferGetBytesPerRow(output),
                pixelFormat: CVPixelBufferGetPixelFormatType(output),
                primaries: metadata.primariesName,
                transfer: metadata.transferName,
                matrix: metadata.matrixName,
                hasColorSpace: metadata.colorSpace != nil,
                colorSpaceName: metadata.colorSpaceName
            )
            if let hit = formatLock.withLock({ cachedFormatKey == candidate ? cachedFormatDescription : nil }) {
                return hit
            }
            key = candidate
        } else {
            key = nil
        }
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: output,
            formatDescriptionOut: &description) == noErr, let description else { throw FrameDeliveryTransferError.sampleFailed }
        if let key {
            formatLock.withLock {
                cachedFormatKey = key
                cachedFormatDescription = description
            }
        }
        return description
    }

    private func formatDescription(for output: CVPixelBuffer) throws -> CMVideoFormatDescription {
        let hasComplexAttachment =
            CVBufferCopyAttachment(output, kCVImageBufferICCProfileKey, nil) != nil
            || CVBufferCopyAttachment(output, kCVImageBufferGammaLevelKey, nil) != nil
            || CVBufferCopyAttachment(output, kCVImageBufferPixelAspectRatioKey, nil) != nil
            || CVBufferCopyAttachment(output, kCVImageBufferCleanApertureKey, nil) != nil
        let key: FormatCacheKey?
        if !hasComplexAttachment {
            let primaries = CVBufferCopyAttachment(output, kCVImageBufferColorPrimariesKey, nil) as? String
            let transfer = CVBufferCopyAttachment(output, kCVImageBufferTransferFunctionKey, nil) as? String
            let matrix = CVBufferCopyAttachment(output, kCVImageBufferYCbCrMatrixKey, nil) as? String
            let rawColorSpace = CVBufferCopyAttachment(output, kCVImageBufferCGColorSpaceKey, nil)
            let colorSpaceName: String?
            if let rawColorSpace, CFGetTypeID(rawColorSpace) == CGColorSpace.typeID {
                colorSpaceName = unsafeDowncast(rawColorSpace, to: CGColorSpace.self).name as String?
            } else {
                colorSpaceName = nil
            }
            let candidate = FormatCacheKey(
                width: CVPixelBufferGetWidth(output),
                height: CVPixelBufferGetHeight(output),
                bytesPerRow: CVPixelBufferGetBytesPerRow(output),
                pixelFormat: CVPixelBufferGetPixelFormatType(output),
                primaries: primaries,
                transfer: transfer,
                matrix: matrix,
                hasColorSpace: rawColorSpace != nil,
                colorSpaceName: colorSpaceName
            )
            if let hit = formatLock.withLock({ cachedFormatKey == candidate ? cachedFormatDescription : nil }) {
                return hit
            }
            key = candidate
        } else {
            key = nil
        }
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: output,
            formatDescriptionOut: &description) == noErr, let description else { throw FrameDeliveryTransferError.sampleFailed }
        if let key {
            formatLock.withLock {
                cachedFormatKey = key
                cachedFormatDescription = description
            }
        }
        return description
    }

    private static func validate(_ image: CVPixelBuffer) throws {
        guard CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA,
              !CVPixelBufferIsPlanar(image) else { throw FrameDeliveryTransferError.unsupportedFormat }
        let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image)
        guard (1...4096).contains(width), (1...4096).contains(height) else { throw FrameDeliveryTransferError.invalidGeometry }
        let (rowBytes, overflow) = width.multipliedReportingOverflow(by: 4)
        let stride = CVPixelBufferGetBytesPerRow(image)
        let (storage, storageOverflow) = stride.multipliedReportingOverflow(by: height)
        guard !overflow, !storageOverflow, stride >= rowBytes,
              storage > 0, storage <= 64 * 1024 * 1024,
              CVPixelBufferGetDataSize(image) >= storage else { throw FrameDeliveryTransferError.invalidGeometry }
    }

    private static func copyPixelsCPU(_ input: CVPixelBuffer, into output: CVPixelBuffer) throws {
        let width = CVPixelBufferGetWidth(input), height = CVPixelBufferGetHeight(input)
        guard width == CVPixelBufferGetWidth(output), height == CVPixelBufferGetHeight(output) else {
            throw FrameDeliveryTransferError.invalidGeometry
        }
        guard CVPixelBufferLockBaseAddress(input, .readOnly) == kCVReturnSuccess else { throw FrameDeliveryTransferError.copyFailed }
        defer { CVPixelBufferUnlockBaseAddress(input, .readOnly) }
        guard CVPixelBufferLockBaseAddress(output, []) == kCVReturnSuccess else { throw FrameDeliveryTransferError.copyFailed }
        defer { CVPixelBufferUnlockBaseAddress(output, []) }
        guard let from = CVPixelBufferGetBaseAddress(input), let to = CVPixelBufferGetBaseAddress(output), from != to else {
            throw FrameDeliveryTransferError.aliasedStorage
        }
        let sourceStride = CVPixelBufferGetBytesPerRow(input), targetStride = CVPixelBufferGetBytesPerRow(output)
        let activeRowBytes = width * 4
        if sourceStride == activeRowBytes, targetStride == activeRowBytes {
            memcpy(to, from, activeRowBytes * height)
        } else {
            // Every active byte is overwritten by the copy. Only destination
            // padding needs clearing; never copy a source's padding bytes.
            let padding = targetStride - activeRowBytes
            for row in 0..<height {
                let destination = to.advanced(by: row * targetStride)
                memcpy(destination, from.advanced(by: row * sourceStride), activeRowBytes)
                if padding > 0 { memset(destination.advanced(by: activeRowBytes), 0, padding) }
            }
        }
    }

    private func render(_ input: CVPixelBuffer, into output: CVPixelBuffer, referenceCanvas: CGSize?) throws {
        guard let context else { throw FrameDeliveryTransferError.renderFailed }
        let raw = CIImage(cvPixelBuffer: input)
        let target = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(output), height: CVPixelBufferGetHeight(output))
        let image: CIImage
        if let referenceCanvas {
            // Preserve the camera's existing two-stage fit: first into the
            // selected canvas, then fit that canvas into the negotiated format.
            let reference = CGRect(origin: .zero, size: referenceCanvas)
            let placed = Self.fit(raw, into: reference).composited(over: CIImage(color: .black).cropped(to: reference))
            image = Self.fit(placed, into: target)
        } else {
            image = Self.fit(raw, into: target)
        }
        let finished = image.composited(over: CIImage(color: .black).cropped(to: target))
        let destination = CIRenderDestination(pixelBuffer: output)
        destination.colorSpace = Self.sRGBColorSpace
        do {
            // Submission alone does not end the source borrow. Wait for actual
            // Core Image completion before returning to the opaque consumer.
            let task = try context.startTask(toRender: finished, from: target, to: destination, at: .zero)
            _ = try task.waitUntilCompleted()
        } catch { throw FrameDeliveryTransferError.renderFailed }
    }

    private static func fit(_ image: CIImage, into target: CGRect) -> CIImage {
        let scale = min(target.width / image.extent.width, target.height / image.extent.height)
        return image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(translationX: target.midX - image.extent.midX * scale,
                                             y: target.midY - image.extent.midY * scale))
    }

    private static func extractColorMetadata(from input: CVPixelBuffer) throws -> ColorMetadataSnapshot {
        // Construct fresh bounded immutable value copies directly instead of
        // round-tripping every attachment through binary PropertyListSerialization
        // on every frame for every subscriber.
        var remaining = 65_536
        func cloneAttachment(_ key: CFString) throws -> CFTypeRef? {
            guard CVBufferHasAttachment(input, key),
                  let raw = CVBufferCopyAttachment(input, key, nil) else { return nil }
            guard let copied = cloneBoundedPropertyValue(raw, depth: 0, remaining: &remaining) else {
                throw FrameDeliveryTransferError.unsupportedFormat
            }
            return copied
        }

        let primaries = try cloneAttachment(kCVImageBufferColorPrimariesKey)
        let transfer = try cloneAttachment(kCVImageBufferTransferFunctionKey)
        let matrix = try cloneAttachment(kCVImageBufferYCbCrMatrixKey)
        let gamma = try cloneAttachment(kCVImageBufferGammaLevelKey)
        let iccProfile = try cloneAttachment(kCVImageBufferICCProfileKey)
        let pixelAspectRatio = try cloneAttachment(kCVImageBufferPixelAspectRatioKey)
        let cleanAperture = try cloneAttachment(kCVImageBufferCleanApertureKey)

        let colorSpace: CGColorSpace?
        let colorSpaceName: String?
        if CVBufferHasAttachment(input, kCVImageBufferCGColorSpaceKey),
           let raw = CVBufferCopyAttachment(input, kCVImageBufferCGColorSpaceKey, nil) {
            guard CFGetTypeID(raw) == CGColorSpace.typeID else { throw FrameDeliveryTransferError.unsupportedFormat }
            let color = unsafeDowncast(raw, to: CGColorSpace.self)
            guard color.model == .rgb else { throw FrameDeliveryTransferError.unsupportedFormat }
            if let name = color.name, CFStringGetLength(name) <= 128, let owned = CGColorSpace(name: name) {
                colorSpace = owned
                colorSpaceName = name as String
            } else if CFEqual(color, Self.deviceRGB) {
                colorSpace = Self.deviceRGB
                colorSpaceName = Self.deviceRGB.name as String?
            } else {
                throw FrameDeliveryTransferError.unsupportedFormat
            }
        } else {
            colorSpace = nil
            colorSpaceName = nil
        }

        let hasComplexAttachment = iccProfile != nil || gamma != nil || pixelAspectRatio != nil || cleanAperture != nil
        return ColorMetadataSnapshot(
            primaries: primaries,
            transfer: transfer,
            matrix: matrix,
            gamma: gamma,
            iccProfile: iccProfile,
            pixelAspectRatio: pixelAspectRatio,
            cleanAperture: cleanAperture,
            colorSpace: colorSpace,
            hasComplexAttachment: hasComplexAttachment,
            primariesName: primaries as? String,
            transferName: transfer as? String,
            matrixName: matrix as? String,
            colorSpaceName: colorSpaceName
        )
    }

    private static func applyColorMetadata(_ snapshot: ColorMetadataSnapshot, to output: CVPixelBuffer) {
        @inline(__always)
        func apply(_ value: CFTypeRef?, for key: CFString) {
            if let value {
                var mode = CVAttachmentMode.shouldNotPropagate
                if let existing = CVBufferCopyAttachment(output, key, &mode),
                   mode == .shouldPropagate,
                   CFEqual(existing, value) {
                    return
                }
                CVBufferRemoveAttachment(output, key)
                CVBufferSetAttachment(output, key, value, .shouldPropagate)
            } else if CVBufferHasAttachment(output, key) {
                CVBufferRemoveAttachment(output, key)
            }
        }
        apply(snapshot.primaries, for: kCVImageBufferColorPrimariesKey)
        apply(snapshot.transfer, for: kCVImageBufferTransferFunctionKey)
        apply(snapshot.matrix, for: kCVImageBufferYCbCrMatrixKey)
        apply(snapshot.gamma, for: kCVImageBufferGammaLevelKey)
        apply(snapshot.iccProfile, for: kCVImageBufferICCProfileKey)
        apply(snapshot.pixelAspectRatio, for: kCVImageBufferPixelAspectRatioKey)
        apply(snapshot.cleanAperture, for: kCVImageBufferCleanApertureKey)
        apply(snapshot.colorSpace, for: kCVImageBufferCGColorSpaceKey)
    }

    private static func cloneBoundedPropertyValue(_ value: CFTypeRef, depth: Int, remaining: inout Int) -> CFTypeRef? {
        guard depth <= 4, remaining > 0 else { return nil }
        switch CFGetTypeID(value) {
        case CFDataGetTypeID():
            let cfData = unsafeDowncast(value, to: CFData.self)
            let size = CFDataGetLength(cfData)
            guard size <= 16_384, size <= remaining else { return nil }
            remaining -= size
            if size == 0 { return Data() as CFData }
            guard let ptr = CFDataGetBytePtr(cfData) else { return nil }
            return Data(bytes: ptr, count: size) as CFData
        case CFStringGetTypeID():
            let cfString = unsafeDowncast(value, to: CFString.self)
            let length = CFStringGetLength(cfString)
            guard length <= 128, length * 4 <= remaining else { return nil }
            remaining -= length * 4
            let copy = String(cfString as String)
            return copy as CFString
        case CFNumberGetTypeID():
            let cfNumber = unsafeDowncast(value, to: CFNumber.self)
            var number = 0.0
            guard CFNumberGetValue(cfNumber, .doubleType, &number),
                  number.isFinite, remaining >= 16 else { return nil }
            remaining -= 16
            if !CFNumberIsFloatType(cfNumber) {
                var intValue: Int64 = 0
                if CFNumberGetValue(cfNumber, .sInt64Type, &intValue) {
                    return NSNumber(value: intValue)
                }
            }
            return NSNumber(value: number)
        case CFBooleanGetTypeID():
            guard remaining >= 16 else { return nil }
            remaining -= 16
            return CFBooleanGetValue(unsafeDowncast(value, to: CFBoolean.self)) ? kCFBooleanTrue : kCFBooleanFalse
        case CFDictionaryGetTypeID():
            let dictionary = unsafeDowncast(value, to: CFDictionary.self)
            let count = CFDictionaryGetCount(dictionary)
            guard count <= 16 else { return nil }
            var keys = [UnsafeRawPointer?](repeating: nil, count: count)
            var values = [UnsafeRawPointer?](repeating: nil, count: count)
            keys.withUnsafeMutableBufferPointer { keyBuffer in
                values.withUnsafeMutableBufferPointer { valueBuffer in
                    CFDictionaryGetKeysAndValues(dictionary, keyBuffer.baseAddress, valueBuffer.baseAddress)
                }
            }
            var result: [String: Any] = Dictionary(minimumCapacity: count)
            for index in 0..<count {
                guard let keyPointer = keys[index], let valuePointer = values[index] else { return nil }
                let keyRef = Unmanaged<CFTypeRef>.fromOpaque(keyPointer).takeUnretainedValue()
                let valueRef = Unmanaged<CFTypeRef>.fromOpaque(valuePointer).takeUnretainedValue()
                guard CFGetTypeID(keyRef) == CFStringGetTypeID(),
                      let keyCopy = cloneBoundedPropertyValue(keyRef, depth: depth + 1, remaining: &remaining) as? String,
                      let valCopy = cloneBoundedPropertyValue(valueRef, depth: depth + 1, remaining: &remaining) else { return nil }
                result[keyCopy] = valCopy
            }
            return result as CFDictionary
        default:
            return nil
        }
    }
}
