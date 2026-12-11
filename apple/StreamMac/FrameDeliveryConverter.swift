import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import IOSurface

enum FrameDeliveryTransferError: Error {
    case invalidFrame, unsupportedFormat, invalidGeometry, aliasedStorage
    case copyFailed, renderFailed, sampleFailed, cadenceSkipped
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
    private static let sharedContext = CIContext(options: [.cacheIntermediates: false])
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

    init() { context = Self.sharedContext }
    private init(copyOnly: Void) { context = nil }

    static func copy(source: CMSampleBuffer, into bank: RawVideoResourceBank) throws -> CMSampleBuffer {
        let output = try bank.allocatePixelBuffer()
        return try FrameDeliveryConverter(copyOnly: ()).prepare(source, into: output, transfer: .copyBGRA)
    }

    func prepare(_ source: CMSampleBuffer, into output: CVPixelBuffer,
                 transfer: FrameDeliveryTransfer) throws -> CMSampleBuffer {
        guard CMSampleBufferDataIsReady(source), CMSampleBufferGetNumSamples(source) == 1,
              CMSampleBufferGetPresentationTimeStamp(source).isNumeric,
              let input = CMSampleBufferGetImageBuffer(source) else { throw FrameDeliveryTransferError.invalidFrame }
        try Self.validate(input)
        try Self.validate(output)
        guard input !== output else { throw FrameDeliveryTransferError.aliasedStorage }
        if let from = CVPixelBufferGetIOSurface(input)?.takeUnretainedValue(),
           let to = CVPixelBufferGetIOSurface(output)?.takeUnretainedValue(),
           IOSurfaceGetID(from) == IOSurfaceGetID(to) { throw FrameDeliveryTransferError.aliasedStorage }

        let duration: CMTime, decodeTime: CMTime
        switch transfer {
        case .copyBGRA:
            try Self.copyPixels(input, into: output)
            try Self.copyColorMetadata(input, into: output)
            duration = CMSampleBufferGetDuration(source)
            decodeTime = CMSampleBufferGetDecodeTimeStamp(source)
        case .aspectFitBGRA:
            try render(input, into: output, referenceCanvas: nil)
            duration = CMSampleBufferGetDuration(source)
            decodeTime = CMSampleBufferGetDecodeTimeStamp(source)
        case .virtualCameraBGRA(let referenceCanvas, let cadence):
            guard cadence?.permits(CMSampleBufferGetPresentationTimeStamp(source)) != false else {
                throw FrameDeliveryTransferError.cadenceSkipped
            }
            if let referenceCanvas {
                guard referenceCanvas.width.isFinite, referenceCanvas.height.isFinite,
                      referenceCanvas.width > 0, referenceCanvas.height > 0,
                      referenceCanvas.width <= 4096, referenceCanvas.height <= 4096 else {
                    throw FrameDeliveryTransferError.invalidGeometry
                }
            }
            try render(input, into: output, referenceCanvas: referenceCanvas)
            duration = CMTime(value: 1, timescale: 30)
            decodeTime = .invalid
        }
        let description = try formatDescription(for: output)
        var timing = CMSampleTimingInfo(duration: duration,
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(source),
            decodeTimeStamp: decodeTime)
        var result: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: output,
            formatDescription: description, sampleTiming: &timing, sampleBufferOut: &result) == noErr,
              let result else { throw FrameDeliveryTransferError.sampleFailed }
        if case .copyBGRA = transfer {
            // This metadata deliberately does not propagate through Core Media.
            // Decode/validate/re-encode its bounded values instead of retaining
            // an arbitrary source attachment graph or losing recorder evidence.
            RecordingChatPaint.attach(RecordingChatPaint.read(source), to: result)
        }
        return result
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

    private static func copyPixels(_ input: CVPixelBuffer, into output: CVPixelBuffer) throws {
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
        destination.colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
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

    private static func copyColorMetadata(_ input: CVPixelBuffer, into output: CVPixelBuffer) throws {
        // Construct fresh bounded immutable value copies directly instead of
        // round-tripping every attachment through binary PropertyListSerialization
        // on every frame for every subscriber.
        let keys: [CFString] = [kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey,
            kCVImageBufferYCbCrMatrixKey, kCVImageBufferGammaLevelKey, kCVImageBufferICCProfileKey,
            kCVImageBufferPixelAspectRatioKey, kCVImageBufferCleanApertureKey]
        var remaining = 65_536
        for key in keys {
            CVBufferRemoveAttachment(output, key)
            guard let raw = CVBufferCopyAttachment(input, key, nil) else { continue }
            guard let copied = cloneBoundedPropertyValue(raw, depth: 0, remaining: &remaining) else {
                throw FrameDeliveryTransferError.unsupportedFormat
            }
            CVBufferSetAttachment(output, key, copied, .shouldPropagate)
        }
        CVBufferRemoveAttachment(output, kCVImageBufferCGColorSpaceKey)
        if let raw = CVBufferCopyAttachment(input, kCVImageBufferCGColorSpaceKey, nil) {
            guard CFGetTypeID(raw) == CGColorSpace.typeID else { throw FrameDeliveryTransferError.unsupportedFormat }
            let color = unsafeDowncast(raw, to: CGColorSpace.self)
            guard color.model == .rgb else { throw FrameDeliveryTransferError.unsupportedFormat }
            if let name = color.name, CFStringGetLength(name) <= 128, let owned = CGColorSpace(name: name) {
                CVBufferSetAttachment(output, kCVImageBufferCGColorSpaceKey, owned, .shouldPropagate)
            } else if CFEqual(color, CGColorSpaceCreateDeviceRGB()) {
                CVBufferSetAttachment(output, kCVImageBufferCGColorSpaceKey, CGColorSpaceCreateDeviceRGB(), .shouldPropagate)
            } else { throw FrameDeliveryTransferError.unsupportedFormat }
        }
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
