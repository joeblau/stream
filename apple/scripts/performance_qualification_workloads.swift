import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import StreamCore

// MARK: - Periodic Flash/Tone Waveform A/V Sync

struct PeriodicAVSyncCue: Codable, Sendable {
    var cueIndex: Int
    var expectedSeconds: Double
    var flashSeconds: Double?
    var toneSeconds: Double?
    var offsetMilliseconds: Double?
    var passed: Bool
}

struct PeriodicAVSyncResult: Codable, Sendable {
    var expectedCount: Int
    var matchedCount: Int
    var maxAbsOffsetMilliseconds: Double?
    var meanAbsOffsetMilliseconds: Double?
    var limitMilliseconds: Double
    var cues: [PeriodicAVSyncCue]
    var passed: Bool
    var summary: String
}

final class PeriodicCueClock: @unchecked Sendable {
    private let lock = NSLock()
    private let cues: [Double]
    private let duration: Double
    private var originHostSeconds: Double?
    init(cues: [Double], duration: Double = 0.12) {
        self.cues = cues
        self.duration = duration
    }
    func start(atHostSeconds hostSeconds: Double) {
        lock.withLock { originHostSeconds = hostSeconds }
    }
    func isCueActive(atHostSeconds hostSeconds: Double) -> Bool {
        let origin = lock.withLock { originHostSeconds }
        guard let origin else { return false }
        let relative = hostSeconds - origin
        for cue in cues {
            if relative >= cue && relative < cue + duration { return true }
        }
        return false
    }
}

// MARK: - Real Camera Capture (Optional FaceTime HD Camera)

private final class QualificationCameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "com.joeblau.Stream.PerfQualCamera", qos: .userInitiated)
    private let lock = NSLock()
    private var latestBuffer: CVPixelBuffer?
    private var deliveredCount = 0
    private(set) var deviceName: String?
    private(set) var isUsingRealCamera = false

    func startIfAuthorized() -> Bool {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
              let device = AVCaptureDevice.default(for: .video) else { return false }
        do {
            let input = try AVCaptureDeviceInput(device: device)
            session.beginConfiguration()
            if session.canSetSessionPreset(.hd1920x1080) { session.sessionPreset = .hd1920x1080 }
            else if session.canSetSessionPreset(.high) { session.sessionPreset = .high }
            guard session.canAddInput(input) else { session.commitConfiguration(); return false }
            session.addInput(input)
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            output.setSampleBufferDelegate(self, queue: queue)
            guard session.canAddOutput(output) else { session.commitConfiguration(); return false }
            session.addOutput(output)
            session.commitConfiguration()
            deviceName = device.localizedName
            isUsingRealCamera = true
            session.startRunning()
            return true
        } catch {
            return false
        }
    }

    func stop() {
        if session.isRunning { session.stopRunning() }
    }

    func latest(fallback: CVPixelBuffer) -> CVPixelBuffer {
        lock.withLock { latestBuffer ?? fallback }
    }

    var framesDelivered: Int {
        lock.withLock { deliveredCount }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lock.withLock {
            latestBuffer = image
            deliveredCount += 1
        }
    }
}

// MARK: - Animated / High-Entropy Pixel Frame Producers

private final class DynamicDesktopBufferPool: @unchecked Sendable {
    private let buffers: [CVPixelBuffer]
    private let lock = NSLock()
    private var cursor = 0

    init(width: Int, height: Int, count: Int = 8, highEntropy: Bool = false) throws {
        var created: [CVPixelBuffer] = []
        created.reserveCapacity(count)
        for index in 0..<count {
            var pixel: CVPixelBuffer?
            let attrs: [String: Any] = [
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
            guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pixel) == kCVReturnSuccess,
                  let pixel else { throw CocoaError(.fileWriteUnknown) }
            CVPixelBufferLockBaseAddress(pixel, [])
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixel)
            let base = CVPixelBufferGetBaseAddress(pixel)!.assumingMemoryBound(to: UInt8.self)
            if highEntropy {
                // Realistic high-detail 1080p30 panning scene (full-frame scrolling
                // crisp 8x8 mosaic + diagonal weave + smooth gradients with coherent
                // inter-frame motion and ZERO uncorrelated random noise) so H.264
                // naturally saturates 16–20 Mbps at 30 fps and never triggers QP=51
                // frame-dropping even if ABR temporarily trims bitrate.
                let dx = index * 10
                let dy = index * 4
                for y in 0..<height {
                    let row = base.advanced(by: y * bytesPerRow)
                    let yy = (y + dy) % height
                    let cellY = yy / 8
                    let band = (y % 48) < 36
                    for x in 0..<width {
                        let o = x * 4
                        let xx = (x + dx) % width
                        if band {
                            let cellX = xx / 8
                            let hash = UInt64(cellX &* 73856093 ^ cellY &* 19349663) &* 2654435761
                            let fine = ((xx * 5 + yy * 3) & 0x7F)
                            row[o] = UInt8((Int(hash & 0x7F) + fine) & 0xFF)
                            row[o + 1] = UInt8((Int((hash >> 8) & 0x7F) + ((xx ^ yy) & 0x7F)) & 0xFF)
                            row[o + 2] = UInt8((Int((hash >> 16) & 0xFF)))
                            row[o + 3] = 255
                        } else {
                            let cellX = xx / 16
                            row[o] = UInt8(((xx * 255 / max(1, width)) ^ (cellX * 19)) & 0xFF)
                            row[o + 1] = UInt8(((yy * 255 / max(1, height)) ^ (cellY * 23)) & 0xFF)
                            row[o + 2] = UInt8((((xx + yy) / 3) & 0xFF))
                            row[o + 3] = 255
                        }
                    }
                }
            } else {
                // Smooth moving desktop grid + color bands for representative screen capture.
                let phase = index * 32
                for y in 0..<height {
                    let row = base.advanced(by: y * bytesPerRow)
                    let band = UInt8(((y + phase) / 16) & 0x7F)
                    let isGridY = ((y + phase) % 120) < 2
                    for x in 0..<width {
                        let o = x * 4
                        let isGridX = ((x + phase) % 160) < 2
                        if isGridX || isGridY {
                            row[o] = 110; row[o + 1] = 140; row[o + 2] = 180; row[o + 3] = 255
                        } else {
                            row[o] = 40 &+ band / 2
                            row[o + 1] = 32 &+ UInt8(((x + phase) * 64 / max(1, width)) & 0x3F)
                            row[o + 2] = 24 &+ band / 3
                            row[o + 3] = 255
                        }
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pixel, [])
            created.append(pixel)
        }
        buffers = created
    }

    func firstFrame() -> CVPixelBuffer { buffers[0] }

    func nextFrame() -> CVPixelBuffer {
        lock.withLock {
            let buffer = buffers[cursor % buffers.count]
            cursor &+= 1
            return buffer
        }
    }
}

private final class LoopingOwnedReplay: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var frames = 0
    func frame(fallback: CVPixelBuffer) -> CVPixelBuffer { lock.withLock { latest ?? fallback } }
    var decodedFrames: Int { lock.withLock { frames } }

    func run(url: URL) async throws {
        while !Task.isCancelled {
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track,
                outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            output.alwaysCopiesSampleData = false
            reader.add(output)
            guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
            defer { reader.cancelReading() }
            let clock = ContinuousClock(), start = ContinuousClock.now
            var first: Double?
            while !Task.isCancelled, let sample = output.copyNextSampleBuffer() {
                let pts = sample.presentationTimeStamp.seconds
                if first == nil { first = pts }
                try await clock.sleep(until: start + .seconds(max(0, pts - first!)))
                if let buffer = sample.imageBuffer {
                    lock.withLock { latest = buffer; frames += 1 }
                }
            }
        }
    }
}

// MARK: - Qualification Report Structures

struct ResourceWindowSummary: Codable, Sendable {
    var samples: Int
    var meanCPUFraction: Double
    var peakCPUFraction: Double
    var meanFootprintBytes: UInt64
    var peakFootprintBytes: UInt64
    var peakResidentBytes: UInt64
    var peakMetalAllocatedBytes: Int
    var maxThermalState: Int
    var meanMainActorDelayMilliseconds: Double
    var p95MainActorDelayMilliseconds: Double
    var maxMainActorDelayMilliseconds: Double

    static func summarize(resources: [DesktopResourceSnapshot], mainActorDelays: [Double]) -> ResourceWindowSummary {
        let sortedDelays = mainActorDelays.sorted()
        let p95Index = sortedDelays.isEmpty ? 0 : min(sortedDelays.count - 1, Int(Double(sortedDelays.count - 1) * 0.95))
        let meanDelay = sortedDelays.isEmpty ? 0 : sortedDelays.reduce(0, +) / Double(sortedDelays.count)
        let cpuValues = resources.map(\.cpuFraction)
        let footprints = resources.compactMap(\.physicalFootprintBytes)
        let residents = resources.compactMap(\.residentBytes)
        let metals = resources.compactMap(\.metalAllocatedBytes)
        return ResourceWindowSummary(
            samples: resources.count,
            meanCPUFraction: cpuValues.isEmpty ? 0 : cpuValues.reduce(0, +) / Double(cpuValues.count),
            peakCPUFraction: cpuValues.max() ?? 0,
            meanFootprintBytes: footprints.isEmpty ? 0 : footprints.reduce(0, +) / UInt64(footprints.count),
            peakFootprintBytes: footprints.max() ?? 0,
            peakResidentBytes: residents.max() ?? 0,
            peakMetalAllocatedBytes: metals.max() ?? 0,
            maxThermalState: resources.map(\.thermalState).max() ?? 0,
            meanMainActorDelayMilliseconds: meanDelay,
            p95MainActorDelayMilliseconds: sortedDelays.isEmpty ? 0 : sortedDelays[p95Index],
            maxMainActorDelayMilliseconds: sortedDelays.last ?? 0
        )
    }
}

struct PreviewDegradationTransition: Codable, Sendable {
    var stage: String
    var budgetLevel: String
    var previewWidth: Int
    var previewHeight: Int
    var previewTargetFPS: Int
    var programRenderedDelta: Int
    var programFailedDelta: Int
    var programDropsDelta: Int
}

struct RepresentativeMixResult: Codable, Sendable {
    var width: Int
    var height: Int
    var fps: Int
    var seconds: Double
    var layerCount: Int
    var overlayCount: Int
    var usedRealCamera: Bool
    var cameraDeviceName: String?
    var cameraFramesDelivered: Int
    var decodedMediaFrames: Int
    var audioMixerChannels: Int
    var compositor: CompositionMetrics
    var kernels: CompositionKernelMetrics
    var previewCompositor: CompositionMetrics
    var recording: ProgramRecordingSession.Progress
    var recordingComplete: Bool
    var previewDegradation: [PreviewDegradationTransition]
    var avSync: PeriodicAVSyncResult?
    var resourceSummary: ResourceWindowSummary
    var checks: [PerformanceWorkloadCheck]
}

struct MultiEncoderStepResult: Codable, Sendable {
    var label: String
    var activeEncoders: Int
    var activeOutputs: Int
    var sharedPublishingEncoder: Bool
    var seconds: Double
    var compositor: CompositionMetrics
    var kernels: CompositionKernelMetrics
    var recordingDrops: Int
    var publisherDrops: Int
    var resourceSummary: ResourceWindowSummary
    var avSync: PeriodicAVSyncResult?
    var outputFilesValidated: Int
    var checks: [PerformanceWorkloadCheck]
}

struct EncoderReservationLimitProof: Codable, Sendable {
    var maximumEncoders: Int
    var activeDuringRefusal: Int
    var fifthRecordingRefusedMessage: String?
    var fifthPublishingRefusedMessage: String?
    var passed: Bool
}

struct MultiEncoderScalingResult: Codable, Sendable {
    var steps: [MultiEncoderStepResult]
    var reservationLimitProof: EncoderReservationLimitProof
    var checks: [PerformanceWorkloadCheck]
}

struct StorageCeilingResult: Codable, Sendable {
    var volumePath: String
    var totalBytesWritten: Int64
    var singleStreamFsyncMBPerSecond: Double
    var singleStreamFullFsyncMBPerSecond: Double
    var concurrent4StreamFsyncMBPerSecond: Double
    var headroomMultiple1080p30_8Mbps: Double
    var headroomMultiple4K30_25Mbps: Double
    var headroomMultiple4x1080p30_32Mbps: Double
    var checks: [PerformanceWorkloadCheck]
}

struct LoopbackUplinkResult: Codable, Sendable {
    var seconds: Double
    var targetRTMPMbps: Double
    var targetSRTMbps: Double
    var measuredRTMPMbps: Double
    var measuredSRTMbps: Double
    var measuredAggregateMbps: Double
    var rtmpDecodedFrames: Int
    var srtDecodedFrames: Int
    var rtmpDrops: Int
    var srtDrops: Int
    var resourceSummary: ResourceWindowSummary
    var checks: [PerformanceWorkloadCheck]
}

struct PerformanceQualificationReport: Codable, Sendable {
    var representativeMix: RepresentativeMixResult
    var multiEncoderScaling: MultiEncoderScalingResult
    var storageCeiling: StorageCeilingResult
    var loopbackUplink: LoopbackUplinkResult
    var checks: [PerformanceWorkloadCheck]
}

// MARK: - Core Qualification Runner

enum PerformanceQualification {
    static var buildConfiguration: String {
        #if DEBUG
        return "Debug"
        #else
        return "Release"
        #endif
    }

    static func cueSchedule(workloadSeconds: Double) -> [Double] {
        if workloadSeconds >= 120 {
            var result: [Double] = []
            var t = 30.0
            while t <= workloadSeconds - 15.0 {
                result.append(t)
                t += 60.0
            }
            return result
        }
        if workloadSeconds >= 30 {
            var result: [Double] = []
            var t = 10.0
            while t <= workloadSeconds - 5.0 {
                result.append(t)
                t += 15.0
            }
            return result
        }
        if workloadSeconds >= 8 {
            return [3.0, workloadSeconds - 3.0]
        }
        return [max(1.0, workloadSeconds / 2.0)]
    }

    static func cueAudio(at relativeSeconds: Double, pts: CMTime, cues: [Double],
                         cueDuration: Double = 0.12, amplitude: Float = 0.8,
                         backgroundAmplitude: Float = 0.0) throws -> CMSampleBuffer {
        let frameCount = 480
        var floats = [Float](repeating: 0, count: frameCount * 2)
        // Quick check whether this 10ms chunk overlaps any cue window.
        let chunkEnd = relativeSeconds + Double(frameCount) / 48_000.0
        var activeCue: Double?
        for cue in cues {
            if chunkEnd >= cue && relativeSeconds <= cue + cueDuration {
                activeCue = cue
                break
            }
        }
        if let cue = activeCue {
            for frame in 0..<frameCount {
                let t = relativeSeconds + Double(frame) / 48_000.0
                let sample: Float
                if t >= cue && t < cue + cueDuration {
                    sample = Float(sin(t * 2.0 * .pi * 1000.0)) * amplitude
                } else if backgroundAmplitude > 0 {
                    sample = Float(sin(t * 2.0 * .pi * 220.0)) * backgroundAmplitude
                } else {
                    sample = 0
                }
                floats[frame * 2] = sample
                floats[frame * 2 + 1] = sample
            }
        } else if backgroundAmplitude > 0 {
            for frame in 0..<frameCount {
                let t = relativeSeconds + Double(frame) / 48_000.0
                let sample = Float(sin(t * 2.0 * .pi * 220.0)) * backgroundAmplitude
                floats[frame * 2] = sample
                floats[frame * 2 + 1] = sample
            }
        }
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
        )
        var format: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format) == noErr,
            let format else { throw CocoaError(.fileWriteUnknown) }
        var block: CMBlockBuffer?
        let byteCount = floats.count * MemoryLayout<Float>.size
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: byteCount,
            blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: byteCount,
            flags: 0, blockBufferOut: &block) == noErr, let block else { throw CocoaError(.fileWriteUnknown) }
        let copyStatus = floats.withUnsafeBytes { ptr in
            CMBlockBufferReplaceDataBytes(with: ptr.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteCount)
        }
        guard copyStatus == noErr else { throw CocoaError(.fileWriteUnknown) }
        var sample: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block,
            formatDescription: format, sampleCount: frameCount,
            presentationTimeStamp: pts, packetDescriptions: nil, sampleBufferOut: &sample) == noErr,
            let sample else { throw CocoaError(.fileWriteUnknown) }
        return sample
    }

    /// Fast windowed waveform A/V sync verification: decodes only a bounded
    /// 1.4-second window around each periodic flash/tone cue via AVAssetReader.timeRange
    /// so even a 600-second 1080p30 movie verifies all 10 cues in ~1–2 seconds.
    static func verifyPeriodicAVSync(
        url: URL,
        width: Int,
        height: Int,
        sampleXFraction: Double,
        sampleYFraction: Double,
        expectedCues: [Double],
        maxOffsetMilliseconds: Double = 80.0
    ) async throws -> PeriodicAVSyncResult {
        let asset = AVURLAsset(url: url)
        let videos = try await asset.loadTracks(withMediaType: .video)
        let audios = try await asset.loadTracks(withMediaType: .audio)
        guard let videoTrack = videos.first, let audioTrack = audios.first else {
            return PeriodicAVSyncResult(expectedCount: expectedCues.count, matchedCount: 0,
                maxAbsOffsetMilliseconds: nil, meanAbsOffsetMilliseconds: nil,
                limitMilliseconds: maxOffsetMilliseconds, cues: [], passed: false,
                summary: "Missing video or audio track in \(url.lastPathComponent).")
        }
        let duration = try await asset.load(.duration).seconds
        let naturalSize = try await videoTrack.load(.naturalSize)
        let sampleW = max(1, Int(naturalSize.width.rounded()))
        let sampleH = max(1, Int(naturalSize.height.rounded()))
        let sampleX = max(0, min(sampleW - 1, Int(Double(sampleW) * sampleXFraction)))
        let sampleY = max(0, min(sampleH - 1, Int(Double(sampleH) * sampleYFraction)))

        var results: [PeriodicAVSyncCue] = []
        for (index, cue) in expectedCues.enumerated() {
            let winStart = max(0.0, cue - 0.5)
            let winDur = min(1.4, max(0.2, duration - winStart))
            guard winDur > 0.2 else {
                results.append(PeriodicAVSyncCue(cueIndex: index, expectedSeconds: cue,
                    flashSeconds: nil, toneSeconds: nil, offsetMilliseconds: nil, passed: false))
                continue
            }
            let reader = try AVAssetReader(asset: asset)
            reader.timeRange = CMTimeRange(
                start: CMTime(seconds: winStart, preferredTimescale: 48_000),
                duration: CMTime(seconds: winDur, preferredTimescale: 48_000)
            )
            let videoOut = AVAssetReaderTrackOutput(track: videoTrack,
                outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            let audioOut = AVAssetReaderTrackOutput(track: audioTrack,
                outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM,
                                 AVLinearPCMIsFloatKey: true,
                                 AVLinearPCMBitDepthKey: 32,
                                 AVLinearPCMIsNonInterleaved: false])
            reader.add(videoOut)
            reader.add(audioOut)
            guard reader.startReading() else {
                results.append(PeriodicAVSyncCue(cueIndex: index, expectedSeconds: cue,
                    flashSeconds: nil, toneSeconds: nil, offsetMilliseconds: nil, passed: false))
                continue
            }
            var flashTime: Double?
            var sawDark = false
            while let sample = videoOut.copyNextSampleBuffer() {
                guard let image = CMSampleBufferGetImageBuffer(sample) else { continue }
                CVPixelBufferLockBaseAddress(image, .readOnly)
                let bytesPerRow = CVPixelBufferGetBytesPerRow(image)
                let px = min(CVPixelBufferGetWidth(image) - 1, sampleX)
                let py = min(CVPixelBufferGetHeight(image) - 1, sampleY)
                let base = CVPixelBufferGetBaseAddress(image)!.assumingMemoryBound(to: UInt8.self)
                let offset = py * bytesPerRow + px * 4
                let b = base[offset], g = base[offset + 1], r = base[offset + 2]
                CVPixelBufferUnlockBaseAddress(image, .readOnly)
                let isBright = r > 200 && g > 200 && b > 200
                if !isBright { sawDark = true }
                if isBright && sawDark && flashTime == nil {
                    flashTime = sample.presentationTimeStamp.seconds
                }
            }
            var toneTime: Double?
            while let sample = audioOut.copyNextSampleBuffer() {
                guard toneTime == nil, let block = CMSampleBufferGetDataBuffer(sample) else { continue }
                let length = CMBlockBufferGetDataLength(block)
                var values = [Float](repeating: 0, count: length / 4)
                values.withUnsafeMutableBytes { ptr in
                    _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: ptr.baseAddress!)
                }
                if let onset = values.firstIndex(where: { abs($0) > 0.15 }) {
                    toneTime = sample.presentationTimeStamp.seconds + Double(onset / 2) / 48_000.0
                }
            }
            reader.cancelReading()
            if let f = flashTime, let t = toneTime {
                let offsetMs = (f - t) * 1000.0
                let ok = abs(offsetMs) < maxOffsetMilliseconds
                results.append(PeriodicAVSyncCue(cueIndex: index, expectedSeconds: cue,
                    flashSeconds: f, toneSeconds: t, offsetMilliseconds: offsetMs, passed: ok))
            } else {
                results.append(PeriodicAVSyncCue(cueIndex: index, expectedSeconds: cue,
                    flashSeconds: flashTime, toneSeconds: toneTime, offsetMilliseconds: nil, passed: false))
            }
        }
        let offsets = results.compactMap(\.offsetMilliseconds).map(abs)
        let matched = offsets.count
        let maxAbs = offsets.max()
        let meanAbs = offsets.isEmpty ? nil : offsets.reduce(0, +) / Double(offsets.count)
        let passed = !expectedCues.isEmpty && matched == expectedCues.count && results.allSatisfy(\.passed)
        let maxText = maxAbs.map { String(format: "%.2f", $0) } ?? "unavailable"
        let meanText = meanAbs.map { String(format: "%.2f", $0) } ?? "unavailable"
        let summary = "Matched \(matched)/\(expectedCues.count) periodic flash/tone cues; mean |offset| \(meanText) ms, max |offset| \(maxText) ms (limit < \(Int(maxOffsetMilliseconds)) ms)."
        return PeriodicAVSyncResult(expectedCount: expectedCues.count, matchedCount: matched,
            maxAbsOffsetMilliseconds: maxAbs, meanAbsOffsetMilliseconds: meanAbs,
            limitMilliseconds: maxOffsetMilliseconds, cues: results, passed: passed, summary: summary)
    }

    // MARK: - Receiver Discovery Helpers

    static func receiverExecutable() -> URL? {
        let override = ProcessInfo.processInfo.environment["STREAM_FFMPEG_BIN"]
        let candidates = override.map { [$0] } ?? [
            "/opt/homebrew/opt/ffmpeg-full/bin/ffmpeg",
            "/usr/local/opt/ffmpeg-full/bin/ffmpeg",
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg"
        ]
        guard let path = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else { return nil }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["-hide_banner", "-protocols"]
        process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let protocols = Set(String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).map {
                $0.trimmingCharacters(in: .whitespaces)
            })
            guard process.terminationStatus == 0, protocols.contains("rtmp"), protocols.contains("srt") else { return nil }
            return URL(fileURLWithPath: path)
        } catch { return nil }
    }

    static func receiverReady(_ process: Process, transport: StreamCore.StreamProtocol, port: Int) -> Bool {
        guard process.isRunning else { return false }
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        probe.arguments = ["-a", "-p", String(process.processIdentifier), "-nP",
                           "-i\(transport == .srt ? "UDP" : "TCP"):\(port)"]
            + (transport == .srt ? [] : ["-sTCP:LISTEN"])
        probe.standardOutput = FileHandle.nullDevice
        probe.standardError = FileHandle.nullDevice
        do { try probe.run(); probe.waitUntilExit(); return probe.terminationStatus == 0 } catch { return false }
    }

    private static func spawnReceiver(ffmpeg: URL, transport: StreamCore.StreamProtocol, port: Int,
                                      outputFile: URL, logFile: URL) throws -> (Process, FileHandle) {
        FileManager.default.createFile(atPath: logFile.path, contents: nil)
        let handle = try FileHandle(forWritingTo: logFile)
        let process = Process()
        process.executableURL = ffmpeg
        let input = transport == .srt
            ? ["-i", "srt://127.0.0.1:\(port)?mode=listener&latency=50000"]
            : ["-listen", "1", "-i", "rtmp://127.0.0.1:\(port)/live/qual"]
        process.arguments = ["-nostdin", "-y", "-hide_banner", "-loglevel", "error"]
            + input + ["-map", "0:v:0", "-map", "0:a:0", "-c", "copy", outputFile.path]
        process.standardOutput = handle
        process.standardError = handle
        try process.run()
        return (process, handle)
    }

    private static func inspectDecodedMediaTrackCount(_ url: URL) async throws -> (videoFrames: Int, durationSeconds: Double, width: Int, height: Int) {
        let asset = AVURLAsset(url: url)
        let videos = try await asset.loadTracks(withMediaType: .video)
        let audios = try await asset.loadTracks(withMediaType: .audio)
        guard let vTrack = videos.first, !audios.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        let duration = try await asset.load(.duration).seconds
        let size = try await vTrack.load(.naturalSize)
        let reader = try AVAssetReader(asset: asset)
        // Compressed packet count + monotonicity check without slow full pixel decode.
        let vOut = AVAssetReaderTrackOutput(track: vTrack, outputSettings: nil)
        let aOut = AVAssetReaderTrackOutput(track: audios[0], outputSettings: nil)
        reader.add(vOut); reader.add(aOut)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
        var videoFrames = 0, audioPackets = 0
        var lastPTS: Double?
        while let sample = vOut.copyNextSampleBuffer() {
            guard sample.numSamples > 0 else { continue }
            let pts = sample.presentationTimeStamp.seconds
            if let lastPTS, pts < lastPTS - 0.001 { throw CocoaError(.fileReadCorruptFile) }
            lastPTS = pts
            videoFrames += sample.numSamples
        }
        while let sample = aOut.copyNextSampleBuffer() {
            if sample.numSamples > 0 { audioPackets += sample.numSamples }
        }
        guard reader.status == .completed, videoFrames > 0, audioPackets > 0 else {
            throw reader.error ?? CocoaError(.fileReadCorruptFile)
        }
        return (videoFrames, duration, Int(size.width.rounded()), Int(size.height.rounded()))
    }

    // MARK: - Full Qualification Suite Entry Point

    @MainActor
    static func runFullSuite(
        directory: URL,
        replaySourceURL: URL?,
        sampler: DesktopResourceSampler,
        quick: Bool = false
    ) async throws -> PerformanceQualificationReport {
        let qualDir = directory.appendingPathComponent("qualification", isDirectory: true)
        try FileManager.default.createDirectory(at: qualDir, withIntermediateDirectories: true)

        // Ensure we have a real 1080p H.264 file for media playback even in --qualification-extras-only mode.
        let mediaSourceURL: URL
        if let replaySourceURL, FileManager.default.fileExists(atPath: replaySourceURL.path) {
            mediaSourceURL = replaySourceURL
        } else {
            mediaSourceURL = try await generateShort1080pMediaFixture(in: qualDir)
        }

        print("=== QUALIFICATION 1/4: Representative Multi-Source Mix (1080p30) ===")
        let repMix = try await runRepresentativeMix(
            directory: qualDir.appendingPathComponent("representative-mix", isDirectory: true),
            mediaSourceURL: mediaSourceURL,
            sampler: sampler,
            seconds: quick ? 20 : 90
        )
        print("REP-MIX: achieved \(String(format: "%.2f", repMix.compositor.achievedFPS)) fps, realCamera=\(repMix.usedRealCamera) (\(repMix.cameraDeviceName ?? "none"), \(repMix.cameraFramesDelivered) frames), sync=\(repMix.avSync?.summary ?? "n/a")")

        print("=== QUALIFICATION 2/4: Multi-Encoder Scaling (1→4 + 5th Refused + Shared Encoder) ===")
        let scaling = try await runMultiEncoderScaling(
            directory: qualDir.appendingPathComponent("multi-encoder", isDirectory: true),
            sampler: sampler,
            secondsPerStep: quick ? 10 : 15
        )
        for step in scaling.steps {
            print("ENCODER-STEP [\(step.label)]: encoders=\(step.activeEncoders), outputs=\(step.activeOutputs), fps=\(String(format: "%.2f", step.compositor.achievedFPS)), cpu=\(String(format: "%.1f", step.resourceSummary.meanCPUFraction * 100))%, footprint=\(step.resourceSummary.peakFootprintBytes / 1_048_576) MB, drops=\(step.recordingDrops + step.publisherDrops)")
        }

        print("=== QUALIFICATION 3/4: Local Storage Sequential Write Ceiling ===")
        let storage = try runStorageCeiling(directory: qualDir.appendingPathComponent("storage-bench", isDirectory: true))
        print("STORAGE: single-fsync \(String(format: "%.1f", storage.singleStreamFsyncMBPerSecond)) MB/s, single-fullfsync \(String(format: "%.1f", storage.singleStreamFullFsyncMBPerSecond)) MB/s, 4-stream \(String(format: "%.1f", storage.concurrent4StreamFsyncMBPerSecond)) MB/s")

        print("=== QUALIFICATION 4/4: Local Loopback RTMP + SRT High-Bitrate Uplink Ceiling ===")
        let uplink = try await runLoopbackUplinkCeiling(
            directory: qualDir.appendingPathComponent("uplink-bench", isDirectory: true),
            sampler: sampler,
            seconds: quick ? 10 : 15
        )
        print("UPLINK: RTMP \(String(format: "%.2f", uplink.measuredRTMPMbps)) Mbps + SRT \(String(format: "%.2f", uplink.measuredSRTMbps)) Mbps = \(String(format: "%.2f", uplink.measuredAggregateMbps)) Mbps aggregate (drops \(uplink.rtmpDrops)/\(uplink.srtDrops))")

        let allChecks = repMix.checks + scaling.checks + storage.checks + uplink.checks
        return PerformanceQualificationReport(
            representativeMix: repMix,
            multiEncoderScaling: scaling,
            storageCeiling: storage,
            loopbackUplink: uplink,
            checks: allChecks
        )
    }

    // MARK: - Short 1080p Media Fixture Generator (when running extras standalone)

    @MainActor
    private static func generateShort1080pMediaFixture(in directory: URL) async throws -> URL {
        let url = directory.appendingPathComponent("media-fixture-1080p30.mp4")
        let pool = try DynamicDesktopBufferPool(width: 1920, height: 1080, count: 6, highEntropy: false)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 1920,
            AVVideoHeightKey: 1080,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 6_000_000,
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalKey: 30
            ]
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 1920,
                kCVPixelBufferHeightKey as String: 1080
            ]
        )
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<150 {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !input.isReadyForMoreMediaData && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(2))
            }
            guard input.isReadyForMoreMediaData else {
                throw NSError(domain: "PerformanceQual", code: 10, userInfo: [NSLocalizedDescriptionKey: "Fixture media writer not ready"])
            }
            guard adaptor.append(pool.nextFrame(), withPresentationTime: CMTime(value: Int64(frame), timescale: 30)) else {
                throw writer.error ?? NSError(domain: "PerformanceQual", code: 10, userInfo: [NSLocalizedDescriptionKey: "Fixture media append failed"])
            }
        }
        input.markAsFinished()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            writer.finishWriting { cont.resume() }
        }
        guard writer.status == .completed else {
            throw writer.error ?? NSError(domain: "PerformanceQual", code: 10, userInfo: [NSLocalizedDescriptionKey: "Fixture media generation failed"])
        }
        return url
    }

    // MARK: - Workload 3: Representative Multi-Source Mix (1080p30)

    @MainActor
    private static func runRepresentativeMix(
        directory: URL,
        mediaSourceURL: URL,
        sampler: DesktopResourceSampler,
        seconds: Double
    ) async throws -> RepresentativeMixResult {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let width = 1920, height = 1080, fps = 30
        let cues = cueSchedule(workloadSeconds: seconds)
        let cueClock = PeriodicCueClock(cues: cues, duration: 0.12)

        let desktopPool = try DynamicDesktopBufferPool(width: width, height: height, count: 8, highEntropy: false)
        let cameraCapture = QualificationCameraCapture()
        let cameraStarted = cameraCapture.startIfAuthorized()
        defer { cameraCapture.stop() }
        if cameraStarted {
            // Give the real FaceTime HD Camera up to 1.5s to warm up and deliver its first frame.
            let warmDeadline = ContinuousClock.now.advanced(by: .milliseconds(1500))
            while cameraCapture.framesDelivered == 0 && ContinuousClock.now < warmDeadline {
                try await Task.sleep(for: .milliseconds(25))
            }
        }

        let mediaReplay = LoopingOwnedReplay()
        let mediaDecodeTask = Task.detached { try await mediaReplay.run(url: mediaSourceURL) }
        defer { mediaDecodeTask.cancel() }

        let mediaSourceID = SourceDefinitionID()
        let mediaSourceKey = CaptureSourceKey.media(mediaSourceID)
        let sourcePayloads: [SourceDefinitionID: LayerPayload] = [
            mediaSourceID: .media(MediaSourcePayload(fileName: mediaSourceURL.lastPathComponent, loops: true, autoplay: true))
        ]

        // Build representative 14-layer scene: desktop screen + real camera PiP + decoded H.264 media PiP + 5 shapes + 4 animated titles + 2 project overlays.
        var baseScene = Scene.screenPlusCam(name: "Representative Multi-Source Mix")
        baseScene.layers.append(LayerNode(
            name: "Media playback layer",
            sourceID: mediaSourceID,
            payload: .media(MediaSourcePayload(fileName: mediaSourceURL.lastPathComponent, loops: true, autoplay: true)),
            transform: LayerTransform(position: GraphPoint(x: 0.68, y: 0.06), size: GraphSize(width: 0.28, height: 0.28), anchor: .topLeft)
        ))
        // Sync cue shape at exact known coordinates (0.10..0.18, 0.76..0.88) -> center (0.14, 0.82).
        baseScene.layers.append(LayerNode(
            name: "Sync cue shape 0",
            payload: .shape(ShapeSourcePayload(fillColorHex: "#245A86")),
            transform: LayerTransform(position: GraphPoint(x: 0.10, y: 0.76), size: GraphSize(width: 0.08, height: 0.12), anchor: .topLeft)
        ))
        let cueLayerIndex = baseScene.layers.count - 1
        for idx in 1..<5 {
            baseScene.layers.append(LayerNode(
                name: "Animated shape \(idx)",
                payload: .shape(ShapeSourcePayload(shape: idx % 2 == 0 ? .roundedRectangle : .ellipse, fillColorHex: "#1F6F78")),
                transform: LayerTransform(position: GraphPoint(x: 0.10 + Double(idx) * 0.12, y: 0.76), size: GraphSize(width: 0.08, height: 0.12), anchor: .topLeft)
            ))
        }
        let firstTitleIndex = baseScene.layers.count
        for idx in 0..<4 {
            baseScene.layers.append(LayerNode(
                name: "Animated title \(idx)",
                payload: .text(TextSourcePayload(text: "Live Show Segment \(idx + 1) — 00:00", fontSize: 30, backgroundColorHex: "#0D1B2A")),
                transform: LayerTransform(position: GraphPoint(x: 0.02, y: 0.04 + Double(idx) * 0.075), size: GraphSize(width: 0.62, height: 0.065), anchor: .topLeft)
            ))
        }

        let overlays = OverlayContext(overlays: [
            LayerNode(name: "LIVE badge", payload: .shape(ShapeSourcePayload(shape: .roundedRectangle, fillColorHex: "#D62828")),
                transform: LayerTransform(position: GraphPoint(x: 0.02, y: 0.90), size: GraphSize(width: 0.10, height: 0.05), anchor: .topLeft)),
            LayerNode(name: "Lower third overlay", payload: .text(TextSourcePayload(text: "STREAM STUDIO • APPLE SILICON QUALIFICATION", fontSize: 24, backgroundColorHex: "#111827")),
                transform: LayerTransform(position: GraphPoint(x: 0.14, y: 0.90), size: GraphSize(width: 0.74, height: 0.055), anchor: .topLeft))
        ])

        final class SceneStateBox: @unchecked Sendable {
            private let lock = NSLock()
            private var normal: Scene
            private var cue: Scene
            init(normal: Scene, cue: Scene) { self.normal = normal; self.cue = cue }
            func update(normal: Scene, cue: Scene) { lock.withLock { self.normal = normal; self.cue = cue } }
            func current(isCue: Bool) -> Scene { lock.withLock { isCue ? cue : normal } }
        }
        var initialCueScene = baseScene
        initialCueScene.layers[cueLayerIndex].payload = .shape(ShapeSourcePayload(fillColorHex: "#FFFFFF"))
        let sceneBox = SceneStateBox(normal: baseScene, cue: initialCueScene)

        let lookup = SourceFrameLookup(
            camera: { _ in .init(buffer: cameraCapture.latest(fallback: mediaReplay.frame(fallback: desktopPool.firstFrame())), position: .front) },
            screen: { _ in desktopPool.nextFrame() },
            media: { key in key == mediaSourceKey ? mediaReplay.frame(fallback: desktopPool.firstFrame()) : nil }
        )

        let programEngine = CompositionEngine(
            screenProvider: { desktopPool.nextFrame() },
            cameraProvider: { .init(buffer: cameraCapture.latest(fallback: mediaReplay.frame(fallback: desktopPool.firstFrame())), position: .front) },
            frameLookup: lookup,
            sourcePayloadProvider: { sourcePayloads },
            overlayContextProvider: { overlays },
            sceneRegistryProvider: { [:] },
            transitionRequestProvider: { nil },
            annotationProvider: { .empty },
            canvasSize: CGSize(width: width, height: height),
            frameRate: fps,
            frameOverrideProvider: {
                let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
                return sceneBox.current(isCue: cueClock.isCueActive(atHostSeconds: now))
            }
        )

        // Optional Preview engine running concurrently alongside Program to verify graceful DesktopResourceBudget degradation.
        let previewEngine = CompositionEngine(
            screenProvider: { desktopPool.nextFrame() },
            cameraProvider: { .init(buffer: cameraCapture.latest(fallback: desktopPool.firstFrame()), position: .front) },
            frameLookup: lookup,
            sourcePayloadProvider: { sourcePayloads },
            overlayContextProvider: { overlays },
            sceneRegistryProvider: { [:] },
            transitionRequestProvider: { nil },
            annotationProvider: { .empty },
            canvasSize: CGSize(width: width, height: height),
            frameRate: fps
        )

        let workspace = UUID(), generation = UUID()
        let recDomain = StableFrameDomainID(workspace: workspace, kind: .recording, outputID: "rep-mix-rec", plane: .program)
        let sourceReq = try programEngine.sourceFrameResourceRequest(canvasSize: CGSize(width: width, height: height))
        var recConfig = ProgramRecordingSession.Configuration()
        recConfig.frameRate = fps
        recConfig.minimumSpaceBytes = 256 * 1_024 * 1_024
        recConfig.lowSpaceWarningBytes = 128 * 1_024 * 1_024

        let batch = try RawVideoResourceCoordinator.shared.reserveBatch([
            sourceReq,
            .init(domain: recDomain, descriptor: .init(width: width, height: height, capacityPolicy:
                .recording(videoCapacity: recConfig.videoCapacity, maxQueuedBytes: UInt64(recConfig.maxVideoMemoryBytes), headroom: 5)), sessionGeneration: generation)
        ])
        defer { RawVideoResourceCoordinator.shared.rollback(batch) }
        let srcRes = try batch.selecting(domain: sourceReq.domain)
        defer { RawVideoResourceCoordinator.shared.rollback(srcRes) }
        let recRes = try batch.selecting(domain: recDomain)
        defer { RawVideoResourceCoordinator.shared.rollback(recRes) }
        let srcBank = srcRes.banks[0], recBank = recRes.banks[0]
        let recCancel = FrameDeliveryCancellation()
        defer {
            recCancel.cancel()
            RawVideoResourceCoordinator.shared.retire(bankID: recBank.id)
        }
        recConfig.videoBank = recBank

        let mp4URL = directory.appendingPathComponent("representative-mix-1080p30.mp4")
        let recording = ProgramRecordingSession(outputURL: mp4URL, configuration: recConfig, event: { _ in })

        final class VideoFrontierBox: @unchecked Sendable {
            private let lock = NSLock()
            private var accepting = true
            private var endPTS: CMTime = .invalid
            func receive(_ frame: CompositedFrame, recording: ProgramRecordingSession, bank: RawVideoResourceBank) {
                lock.withLock {
                    guard accepting else { return }
                    recording.appendPreparedVideo(.init(sample: frame.sampleBuffer, bank: bank))
                    endPTS = frame.presentationTime + frame.frameDuration
                }
            }
            func close() -> CMTime { lock.withLock { accepting = false; return endPTS } }
        }
        let frontier = VideoFrontierBox()
        let recToken = UUID()
        let recLease = try await programEngine.installFrameDelivery(
            token: recToken, domain: recDomain, generation: generation,
            bank: recBank, sourceBank: srcBank, sourceReceipt: srcRes,
            capacity: 2, cancellation: recCancel
        ) { frame in
            frontier.receive(frame, recording: recording, bank: recBank)
        }

        // Start shipping AudioMixEngine with 3 channels (mic cue + media bed + soundboard bed).
        let mixer = AudioMixEngine()
        let micChannel = AudioChannelID.microphone(deviceUID: nil)
        let mediaChannel = AudioChannelID.media(mediaSourceID)
        let bedChannel = AudioChannelID.application(bundleID: "perf.soundboard")
        await mixer.run()
        await mixer.setBusGain(.program, gain: 1.0)
        let tapToken = UUID()
        await mixer.addTap(bus: .program, token: tapToken, capacity: 16) { sample in
            recording.appendAudio(sample)
        }

        let clock = ContinuousClock()
        let started = clock.now
        sampler.reset(); _ = sampler.sample()
        let sourceStart = CMTimeConvertScale(CMClockGetTime(CMClockGetHostTimeClock()), timescale: 48_000, method: .roundTowardNegativeInfinity)
        cueClock.start(atHostSeconds: sourceStart.seconds)

        final class AudioStopFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var stopAt: CMTime?
            func set(_ t: CMTime) { lock.withLock { stopAt = t } }
            func value() -> CMTime? { lock.withLock { stopAt } }
        }
        let audioStop = AudioStopFlag()

        let audioFeedTask = Task.detached(priority: .userInitiated) {
            var frames: Int64 = 0
            while true {
                let pts = sourceStart + CMTime(value: frames, timescale: 48_000)
                if let boundary = audioStop.value(), pts >= boundary + CMTime(value: 2400, timescale: 48_000) {
                    return
                }
                let rel = Double(frames) / 48_000.0
                let micSample = try cueAudio(at: rel, pts: pts, cues: cues, cueDuration: 0.12, amplitude: 0.80, backgroundAmplitude: 0.0)
                let mediaSample = try cueAudio(at: rel, pts: pts, cues: [], cueDuration: 0.12, amplitude: 0.0, backgroundAmplitude: 0.015)
                let bedSample = try cueAudio(at: rel, pts: pts, cues: [], cueDuration: 0.12, amplitude: 0.0, backgroundAmplitude: 0.01)
                mixer.enqueue(micChannel, micSample)
                mixer.enqueue(mediaChannel, mediaSample)
                mixer.enqueue(bedChannel, bedSample)
                frames += 480
                try await clock.sleep(until: started.advanced(by: .milliseconds(frames * 1000 / 48_000)))
            }
        }

        await programEngine.run(scene: baseScene, canvasSize: CGSize(width: width, height: height), frameRate: fps)
        await previewEngine.run(scene: baseScene, canvasSize: CGSize(width: width, height: height), frameRate: fps)

        // Drive DesktopResourceBudget transitions on the optional Preview engine while Program runs untouched.
        var budget = DesktopResourceBudget()
        var budgetClock = 100.0
        var previewTransitions: [PreviewDegradationTransition] = []
        var appliedStage = 0
        var pendingObservation: (stage: String, level: DesktopResourceBudget.PreviewLevel, width: Int, height: Int, fps: Int, before: CompositionMetrics, dueElapsed: Double)?

        var deadline = started
        var mainActorDelays: [Double] = []
        var resources: [DesktopResourceSnapshot] = []
        var lastSampleTime = -Double.infinity
        var lastAnimSecond = -1

        let stage1Time = seconds * 0.25
        let stage2Time = seconds * 0.50
        let stage3Time = seconds * 0.75

        while clock.now < started.advanced(by: .seconds(seconds)) {
            deadline = deadline.advanced(by: .milliseconds(20))
            try await clock.sleep(until: deadline)
            let d = deadline.duration(to: clock.now).components
            let delayMs = max(0, Double(d.seconds) * 1000.0 + Double(d.attoseconds) / 1e15)
            mainActorDelays.append(delayMs)

            let elapsedComp = started.duration(to: clock.now).components
            let elapsedSec = Double(elapsedComp.seconds) + Double(elapsedComp.attoseconds) / 1e18

            // Animate titles & shapes once per second to exercise live text/shape rasterization.
            let secInt = Int(elapsedSec)
            if secInt > lastAnimSecond {
                lastAnimSecond = secInt
                var updated = baseScene
                for idx in 0..<4 {
                    let mm = secInt / 60, ss = secInt % 60
                    updated.layers[firstTitleIndex + idx].payload = .text(
                        TextSourcePayload(text: String(format: "Live Show Segment %d — %02d:%02d", idx + 1, mm, ss),
                                          fontSize: 30, backgroundColorHex: "#0D1B2A")
                    )
                }
                // Subtle horizontal motion on Animated shape 1
                updated.layers[cueLayerIndex + 1].transform.position.x = 0.22 + 0.03 * sin(Double(secInt) * 0.5)
                var updatedCue = updated
                updatedCue.layers[cueLayerIndex].payload = .shape(ShapeSourcePayload(fillColorHex: "#FFFFFF"))
                sceneBox.update(normal: updated, cue: updatedCue)
            }

            // Finalize any pending preview-degradation observation window without stalling the MainActor monitor.
            if let obs = pendingObservation, elapsedSec >= obs.dueElapsed {
                let after = await programEngine.metricsSnapshot()
                previewTransitions.append(PreviewDegradationTransition(
                    stage: obs.stage, budgetLevel: obs.level.rawValue,
                    previewWidth: obs.width, previewHeight: obs.height, previewTargetFPS: obs.fps,
                    programRenderedDelta: after.rendered - obs.before.rendered,
                    programFailedDelta: after.failed - obs.before.failed,
                    programDropsDelta: after.subscriberDrops - obs.before.subscriberDrops
                ))
                pendingObservation = nil
            }

            // Exercise DesktopResourceBudget graceful preview degradation without touching Program.
            if appliedStage == 0 && elapsedSec >= stage1Time {
                appliedStage = 1
                let before = await programEngine.metricsSnapshot()
                for _ in 0..<4 {
                    budgetClock += 1
                    budget.update(.init(time: budgetClock, cpuFraction: 0.86, physicalFootprintBytes: 0,
                                        programMissFraction: 0, thermalState: 0, programRenderFailureFraction: 0))
                }
                let level = budget.level
                let pSize = CGSize(width: min(width, level.maximumLongEdge), height: min(height, level.maximumLongEdge * 9 / 16))
                let pFPS = min(fps, level.maximumFrameRate)
                await previewEngine.setOutput(canvasSize: pSize, frameRate: pFPS)
                pendingObservation = ("pressure-reduced", level, Int(pSize.width), Int(pSize.height), pFPS, before, elapsedSec + 0.5)
            } else if appliedStage == 1 && elapsedSec >= stage2Time {
                appliedStage = 2
                let before = await programEngine.metricsSnapshot()
                for _ in 0..<2 {
                    budgetClock += 1
                    budget.update(.init(time: budgetClock, cpuFraction: 0.92, physicalFootprintBytes: 0,
                                        programMissFraction: 0, thermalState: 3, programRenderFailureFraction: 0))
                }
                let level = budget.level
                let pSize = CGSize(width: min(width, level.maximumLongEdge), height: min(height, level.maximumLongEdge * 9 / 16))
                let pFPS = min(fps, level.maximumFrameRate)
                await previewEngine.setOutput(canvasSize: pSize, frameRate: pFPS)
                pendingObservation = ("severe-minimum", level, Int(pSize.width), Int(pSize.height), pFPS, before, elapsedSec + 0.5)
            } else if appliedStage == 2 && elapsedSec >= stage3Time {
                appliedStage = 3
                let before = await programEngine.metricsSnapshot()
                // 62 clear seconds restore minimum -> reduced -> normal in two 30s stages.
                for _ in 0..<62 {
                    budgetClock += 1
                    budget.update(.init(time: budgetClock, cpuFraction: 0.12, physicalFootprintBytes: 0,
                                        programMissFraction: 0, thermalState: 0, programRenderFailureFraction: 0))
                }
                let level = budget.level
                let pSize = CGSize(width: width, height: height)
                let pFPS = min(fps, level.maximumFrameRate)
                await previewEngine.setOutput(canvasSize: pSize, frameRate: pFPS)
                pendingObservation = ("recovered-normal", level, Int(pSize.width), Int(pSize.height), pFPS, before, elapsedSec + 0.5)
            }

            if ProcessInfo.processInfo.systemUptime - lastSampleTime >= 1.0 {
                let snap = sampler.sample(mainActorDelayMilliseconds: delayMs)
                resources.append(snap)
                lastSampleTime = snap.uptime
            }
        }
        if let obs = pendingObservation {
            let after = await programEngine.metricsSnapshot()
            previewTransitions.append(PreviewDegradationTransition(
                stage: obs.stage, budgetLevel: obs.level.rawValue,
                previewWidth: obs.width, previewHeight: obs.height, previewTargetFPS: obs.fps,
                programRenderedDelta: after.rendered - obs.before.rendered,
                programFailedDelta: after.failed - obs.before.failed,
                programDropsDelta: after.subscriberDrops - obs.before.subscriberDrops
            ))
        }

        await previewEngine.stop()
        await programEngine.stop()
        recCancel.cancel()
        let delivery = await programEngine.removeFrameDelivery(recLease)
        recording.updateVideoDelivery(.init(delivery))
        let finalVideoEnd = frontier.close()
        recording.sealVideo()
        audioStop.set(finalVideoEnd.isNumeric ? finalVideoEnd : CMClockGetTime(CMClockGetHostTimeClock()))
        _ = try? await audioFeedTask.value
        try await Task.sleep(for: .milliseconds(80))
        await mixer.removeTap(tapToken)
        await mixer.stop()
        mediaDecodeTask.cancel()

        var progMetrics = await programEngine.metricsSnapshot()
        progMetrics.subscriberDrops = delivery.drops
        let progKernels = await programEngine.kernelMetricsSnapshot()
        let prevMetrics = await previewEngine.metricsSnapshot()
        let recResult = await withCheckedContinuation { cont in recording.finish { cont.resume(returning: $0) } }
        let summary = ResourceWindowSummary.summarize(resources: resources, mainActorDelays: mainActorDelays)

        var avSync: PeriodicAVSyncResult?
        var decodedSize = (width: 0, height: 0)
        var trackValid = false
        if recResult.completed {
            let info = try await inspectDecodedMediaTrackCount(mp4URL)
            decodedSize = (info.width, info.height)
            trackValid = info.videoFrames >= Int(Double(fps) * max(1, seconds - 2)) && info.width == width && info.height == height
            avSync = try await verifyPeriodicAVSync(
                url: mp4URL, width: width, height: height,
                sampleXFraction: 0.14, sampleYFraction: 0.82,
                expectedCues: cues, maxOffsetMilliseconds: 80.0
            )
        }

        let previewDegradationPassed = previewTransitions.count == 3
            && previewTransitions[0].budgetLevel == DesktopResourceBudget.PreviewLevel.reduced.rawValue
            && previewTransitions[1].budgetLevel == DesktopResourceBudget.PreviewLevel.minimum.rawValue
            && previewTransitions[2].budgetLevel == DesktopResourceBudget.PreviewLevel.normal.rawValue
            && previewTransitions.allSatisfy { $0.programRenderedDelta >= 8 && $0.programFailedDelta == 0 && $0.programDropsDelta == 0 }

        let minFrames = Int(Double(fps) * max(1, seconds - 2))
        let checks: [PerformanceWorkloadCheck] = [
            .check("representativeMixCadence", progMetrics.rendered >= minFrames && progMetrics.failed == 0,
                   "Rendered \(progMetrics.rendered) frames (failed \(progMetrics.failed), achieved \(String(format: "%.2f", progMetrics.achievedFPS)) fps; required >= \(minFrames))."),
            .check("representativeMixRecording", recResult.completed && trackValid && recResult.progress.droppedVideo == 0 && recResult.progress.droppedAudio == 0,
                   "Recording complete=\(recResult.completed), decoded \(decodedSize.width)x\(decodedSize.height), videoDrops=\(recResult.progress.droppedVideo), audioDrops=\(recResult.progress.droppedAudio)."),
            .check("representativeMixPeriodicAVSync", avSync?.passed == true,
                   avSync?.summary ?? "Periodic A/V sync unavailable."),
            .check("representativeMixPreviewDegradation", previewDegradationPassed,
                   "Preview budget transitions \(previewTransitions.map(\.budgetLevel)) completed without disrupting Program 1080p30 output.")
        ]

        return RepresentativeMixResult(
            width: width, height: height, fps: fps, seconds: seconds,
            layerCount: baseScene.layers.count, overlayCount: overlays.overlays.count,
            usedRealCamera: cameraStarted && cameraCapture.framesDelivered > 0,
            cameraDeviceName: cameraCapture.deviceName,
            cameraFramesDelivered: cameraCapture.framesDelivered,
            decodedMediaFrames: mediaReplay.decodedFrames,
            audioMixerChannels: 3,
            compositor: progMetrics, kernels: progKernels, previewCompositor: prevMetrics,
            recording: recResult.progress, recordingComplete: recResult.completed,
            previewDegradation: previewTransitions, avSync: avSync,
            resourceSummary: summary, checks: checks
        )
    }

    // MARK: - Workload 4: Multi-Encoder Scaling (1→4 + 5th Refused + Shared Encoder)

    @MainActor
    private static func runMultiEncoderScaling(
        directory: URL,
        sampler: DesktopResourceSampler,
        secondsPerStep: Double
    ) async throws -> MultiEncoderScalingResult {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let ffmpeg = receiverExecutable() else {
            throw NSError(domain: "PerformanceQual", code: 77, userInfo: [NSLocalizedDescriptionKey: "ffmpeg-full with RTMP/SRT is required for multi-encoder scaling"])
        }
        var steps: [MultiEncoderStepResult] = []
        for encoderTarget in 1...4 {
            let stepDir = directory.appendingPathComponent("step-\(encoderTarget)-encoders", isDirectory: true)
            let step = try await runEncoderStep(
                label: "\(encoderTarget)-encoder-independent",
                directory: stepDir,
                ffmpeg: ffmpeg,
                sampler: sampler,
                seconds: secondsPerStep,
                enableSecondaryRecording: encoderTarget >= 2,
                enableIsolatedRecording: encoderTarget >= 3,
                publishTransports: encoderTarget >= 4 ? [.rtmp] : [],
                sharedPublishing: false
            )
            steps.append(step)
        }
        // Shared-encoder step: Program recording (1 encoder) + simultaneous RTMP & SRT sharing 1 encoder = 2 encoders for 3 outputs!
        let sharedStep = try await runEncoderStep(
            label: "shared-encoder-3-outputs-2-encoders",
            directory: directory.appendingPathComponent("step-shared-3-outputs", isDirectory: true),
            ffmpeg: ffmpeg,
            sampler: sampler,
            seconds: secondsPerStep,
            enableSecondaryRecording: false,
            enableIsolatedRecording: false,
            publishTransports: [.rtmp, .srt],
            sharedPublishing: true
        )
        steps.append(sharedStep)

        // Prove StudioEncoderReservations (maximum = 4) refuses a 5th concurrent encoder cleanly.
        var reservations = StudioEncoderReservations()
        let programRecID = UUID(), secondaryRecID = UUID(), isoRecID = UUID(), extraRecID = UUID()
        let r1 = reservations.reserve(programRecID, encoders: 1, publishing: 0)
        let r2 = reservations.reserve(secondaryRecID, encoders: 1, publishing: 0)
        let r3 = reservations.reserve(isoRecID, encoders: 1, publishing: 0)
        let pub1OK = reservations.publishingError(current: 0, starting: 1) // 3 rec + 1 pub = 4 (allowed)
        let fifthRecRefused = reservations.reserve(extraRecID, encoders: 1, publishing: 1) // 3 + 1 + 1 = 5 (refused)
        let fifthPubRefused = reservations.publishingError(current: 1, starting: 1) // 3 + 1 + 1 = 5 (refused)
        let reservationPassed = r1 == nil && r2 == nil && r3 == nil && pub1OK == nil
            && fifthRecRefused != nil && fifthPubRefused != nil && reservations.recordingCount == 3
        let proof = EncoderReservationLimitProof(
            maximumEncoders: reservations.maximum,
            activeDuringRefusal: reservations.recordingCount + 1,
            fifthRecordingRefusedMessage: fifthRecRefused,
            fifthPublishingRefusedMessage: fifthPubRefused,
            passed: reservationPassed
        )

        var checks = steps.flatMap(\.checks)
        checks.append(.check("studioEncoderReservations5thRefused", proof.passed,
            "StudioEncoderReservations (max=\(proof.maximumEncoders)) admitted 4 concurrent encoders and cleanly refused the 5th recording/publisher."))
        return MultiEncoderScalingResult(steps: steps, reservationLimitProof: proof, checks: checks)
    }

    @MainActor
    private static func runEncoderStep(
        label: String,
        directory: URL,
        ffmpeg: URL,
        sampler: DesktopResourceSampler,
        seconds: Double,
        enableSecondaryRecording: Bool,
        enableIsolatedRecording: Bool,
        publishTransports: [StreamCore.StreamProtocol],
        sharedPublishing: Bool
    ) async throws -> MultiEncoderStepResult {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let width = 1920, height = 1080, fps = 30
        let secWidth = 720, secHeight = 1280
        let cues = cueSchedule(workloadSeconds: seconds)
        let cueClock = PeriodicCueClock(cues: cues, duration: 0.12)
        let framePool = try DynamicDesktopBufferPool(width: width, height: height, count: 6, highEntropy: false)

        var scene = Scene.screenPlusCam(name: "Encoder Scaling \(label)")
        scene.layers.append(LayerNode(
            name: "Sync cue shape",
            payload: .shape(ShapeSourcePayload(fillColorHex: "#245A86")),
            transform: LayerTransform(position: GraphPoint(x: 0.10, y: 0.76), size: GraphSize(width: 0.08, height: 0.12), anchor: .topLeft)
        ))
        for idx in 0..<4 {
            scene.layers.append(LayerNode(
                name: "Title \(idx)",
                payload: .text(TextSourcePayload(text: "Encoder Step \(label) #\(idx)", fontSize: 28)),
                transform: LayerTransform(position: GraphPoint(x: 0.02, y: 0.04 + Double(idx) * 0.07), size: GraphSize(width: 0.65, height: 0.06), anchor: .topLeft)
            ))
        }
        if enableSecondaryRecording {
            scene.secondaryCanvas = SecondaryCanvasLayout(size: GraphSize(width: Double(secWidth), height: Double(secHeight)))
        }
        var cueScene = scene
        cueScene.layers[2].payload = .shape(ShapeSourcePayload(fillColorHex: "#FFFFFF"))
        let frozenCueScene = cueScene

        let engine = CompositionEngine(
            screenProvider: { framePool.nextFrame() },
            cameraProvider: { .init(buffer: framePool.nextFrame(), position: .back) },
            sourcePayloadProvider: { [:] },
            overlayContextProvider: { .empty },
            sceneRegistryProvider: { [:] },
            transitionRequestProvider: { nil },
            annotationProvider: { .empty },
            canvasSize: CGSize(width: width, height: height),
            frameRate: fps,
            frameOverrideProvider: {
                let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
                return cueClock.isCueActive(atHostSeconds: now) ? frozenCueScene : nil
            }
        )
        if enableSecondaryRecording {
            await engine.setSecondaryOutput(canvasSize: CGSize(width: secWidth, height: secHeight))
        }

        // Reserve banks for Program (+ optional Secondary + optional Isolated) recordings.
        let workspace = UUID(), generation = UUID()
        let progDomain = StableFrameDomainID(workspace: workspace, kind: .recording, outputID: "\(label)-prog", plane: .program)
        let secDomain = StableFrameDomainID(workspace: workspace, kind: .recording, outputID: "\(label)-sec", plane: .secondary)
        let isoDomain = StableFrameDomainID(workspace: workspace, kind: .isolatedRecording, outputID: "\(label)-iso", plane: .isolated)

        var requests: [RawVideoResourceRequest] = [
            try engine.sourceFrameResourceRequest(canvasSize: CGSize(width: width, height: height)),
            .init(domain: progDomain, descriptor: .init(width: width, height: height, capacityPolicy:
                .recording(videoCapacity: 30, maxQueuedBytes: 128_000_000, headroom: 5)), sessionGeneration: generation)
        ]
        var secSrcDomain: StableFrameDomainID?
        if enableSecondaryRecording {
            let sr = try engine.sourceFrameResourceRequest(canvasSize: CGSize(width: secWidth, height: secHeight), canvas: .secondary)
            secSrcDomain = sr.domain
            requests.append(sr)
            requests.append(.init(domain: secDomain, descriptor: .init(width: secWidth, height: secHeight, capacityPolicy:
                .recording(videoCapacity: 30, maxQueuedBytes: 128_000_000, headroom: 5)), sessionGeneration: generation))
        }
        if enableIsolatedRecording {
            requests.append(.init(domain: isoDomain, descriptor: .init(width: width, height: height, capacityPolicy:
                .recording(videoCapacity: 30, maxQueuedBytes: 128_000_000, headroom: 5)), sessionGeneration: generation))
        }
        let batch = try RawVideoResourceCoordinator.shared.reserveBatch(requests)
        defer { RawVideoResourceCoordinator.shared.rollback(batch) }

        let progSrcRes = try batch.selecting(domain: requests[0].domain)
        defer { RawVideoResourceCoordinator.shared.rollback(progSrcRes) }
        let progRecRes = try batch.selecting(domain: progDomain)
        defer { RawVideoResourceCoordinator.shared.rollback(progRecRes) }
        let progBank = progRecRes.banks[0]
        let progCancel = FrameDeliveryCancellation()
        defer { progCancel.cancel(); RawVideoResourceCoordinator.shared.retire(bankID: progBank.id) }

        var secSrcRes: RawVideoResourceReceipt?
        var secRecRes: RawVideoResourceReceipt?
        var secBank: RawVideoResourceBank?
        let secCancel = FrameDeliveryCancellation()
        if enableSecondaryRecording, let ssd = secSrcDomain {
            secSrcRes = try batch.selecting(domain: ssd)
            secRecRes = try batch.selecting(domain: secDomain)
            secBank = secRecRes?.banks.first
        }
        defer {
            secCancel.cancel()
            if let b = secBank { RawVideoResourceCoordinator.shared.retire(bankID: b.id) }
            if let r = secRecRes { RawVideoResourceCoordinator.shared.rollback(r) }
            if let r = secSrcRes { RawVideoResourceCoordinator.shared.rollback(r) }
        }

        var isoRecRes: RawVideoResourceReceipt?
        var isoBank: RawVideoResourceBank?
        let isoCancel = FrameDeliveryCancellation()
        if enableIsolatedRecording {
            isoRecRes = try batch.selecting(domain: isoDomain)
            isoBank = isoRecRes?.banks.first
        }
        defer {
            isoCancel.cancel()
            if let b = isoBank { RawVideoResourceCoordinator.shared.retire(bankID: b.id) }
            if let r = isoRecRes { RawVideoResourceCoordinator.shared.rollback(r) }
        }

        func makeRecConfig(bank: RawVideoResourceBank) -> ProgramRecordingSession.Configuration {
            var c = ProgramRecordingSession.Configuration()
            c.frameRate = fps; c.minimumSpaceBytes = 1; c.lowSpaceWarningBytes = 1
            c.videoBank = bank
            return c
        }

        let progURL = directory.appendingPathComponent("program.mp4")
        let progSession = ProgramRecordingSession(outputURL: progURL, configuration: makeRecConfig(bank: progBank), event: { _ in })
        let secURL = directory.appendingPathComponent("secondary.mp4")
        let secondarySession: ProgramRecordingSession? = secBank.map {
            ProgramRecordingSession(outputURL: secURL, configuration: makeRecConfig(bank: $0), event: { _ in })
        }
        let isoURL = directory.appendingPathComponent("isolated.mp4")
        let isoSession: ProgramRecordingSession? = isoBank.map {
            ProgramRecordingSession(outputURL: isoURL, configuration: makeRecConfig(bank: $0), event: { _ in })
        }

        // Optional localhost network publishers (RTMP / SRT).
        var receivers: [Process] = [], logHandles: [FileHandle] = [], pubURLs: [(StreamCore.StreamProtocol, URL)] = []
        var outputs: DestinationOutputController?
        defer {
            outputs?.stopAll()
            for p in receivers where p.isRunning { p.interrupt() }
            for h in logHandles { try? h.close() }
        }
        if !publishTransports.isEmpty {
            let controller = DestinationOutputController(factory: { transport in
                if transport == .rtmp { return RTMPPublisher() }
                return SessionPublisher(protocol: .srt)
            })
            controller.sharedEncodingEnabled = sharedPublishing
            controller.sharedSourceFrameRate = fps
            outputs = controller

            var baseSettings = StreamSettings.default
            baseSettings.outputProfile = OutputProfile(canvasWidth: width, canvasHeight: height, frameRate: fps)
            baseSettings.videoQuality = min(width, height)
            baseSettings.frameRate = fps
            baseSettings.videoBitrate = 6_000_000
            baseSettings.audioBitrate = 128_000
            baseSettings.destinationKeyframeSeconds = 2

            for transport in publishTransports {
                let port = Int.random(in: 22_000...42_000)
                let outFile = directory.appendingPathComponent("pub-\(transport.rawValue).mp4")
                let logFile = directory.appendingPathComponent("pub-\(transport.rawValue).log")
                let (proc, handle) = try spawnReceiver(ffmpeg: ffmpeg, transport: transport, port: port, outputFile: outFile, logFile: logFile)
                receivers.append(proc); logHandles.append(handle); pubURLs.append((transport, outFile))
                let bindDeadline = ContinuousClock.now.advanced(by: .seconds(10))
                while !receiverReady(proc, transport: transport, port: port) && ContinuousClock.now < bindDeadline {
                    try await Task.sleep(for: .milliseconds(25))
                }
                guard receiverReady(proc, transport: transport, port: port) else {
                    throw NSError(domain: "PerformanceQual", code: 20, userInfo: [NSLocalizedDescriptionKey: "Receiver did not bind for \(transport.rawValue)"])
                }
                var local = baseSettings
                local.selectedProtocol = transport
                local.rtmpURL = transport == .srt ? "srt://127.0.0.1:\(port)?mode=caller&latency=50" : "rtmp://127.0.0.1:\(port)/live"
                local.streamKey = transport == .rtmp ? "qual" : ""
                let dest = StreamDestination(name: "Qual \(transport.rawValue)", transport: transport,
                                             outputProfile: baseSettings.outputProfile, videoBitrate: 6_000_000)
                controller.start(dest, settings: local, sourceSize: CGSize(width: width, height: height))
            }
            let liveDeadline = ContinuousClock.now.advanced(by: .seconds(10))
            while controller.liveCount < publishTransports.count && ContinuousClock.now < liveDeadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            guard controller.liveCount == publishTransports.count else {
                throw NSError(domain: "PerformanceQual", code: 21, userInfo: [NSLocalizedDescriptionKey: "Publishers did not go live: \(controller.states)"])
            }
        }

        final class StepVideoFrontier: @unchecked Sendable {
            private let lock = NSLock()
            private var accepting = true
            private var endPTS: CMTime = .invalid
            func receiveProgram(_ frame: CompositedFrame, session: ProgramRecordingSession, bank: RawVideoResourceBank, fanout: DestinationMediaFanout?) {
                lock.withLock {
                    guard accepting else { return }
                    session.appendPreparedVideo(.init(sample: frame.sampleBuffer, bank: bank))
                    fanout?.enqueueVideo(frame.sampleBuffer, canvas: .program)
                    endPTS = frame.presentationTime + frame.frameDuration
                }
            }
            func receiveOther(_ frame: CompositedFrame, session: ProgramRecordingSession, bank: RawVideoResourceBank) {
                lock.withLock {
                    guard accepting else { return }
                    session.appendPreparedVideo(.init(sample: frame.sampleBuffer, bank: bank))
                }
            }
            func close() -> CMTime { lock.withLock { accepting = false; return endPTS } }
        }
        let frontier = StepVideoFrontier()
        let fanoutRef = outputs?.fanout

        let progLease = try await engine.installFrameDelivery(
            token: UUID(), domain: progDomain, generation: generation,
            bank: progBank, sourceBank: progSrcRes.banks[0], sourceReceipt: progSrcRes,
            capacity: 2, cancellation: progCancel
        ) { frame in
            frontier.receiveProgram(frame, session: progSession, bank: progBank, fanout: fanoutRef)
        }
        var secLease: FrameDeliveryLease?
        if let sb = secBank, let ssr = secSrcRes, let ss = secondarySession {
            secLease = try await engine.installFrameDelivery(
                token: UUID(), domain: secDomain, generation: generation,
                bank: sb, sourceBank: ssr.banks[0], sourceReceipt: ssr,
                capacity: 2, cancellation: secCancel, canvas: .secondary
            ) { frame in
                frontier.receiveOther(frame, session: ss, bank: sb)
            }
        }
        var isoLease: FrameDeliveryLease?
        if let ib = isoBank, let isess = isoSession {
            isoLease = try await engine.installFrameDelivery(
                token: UUID(), domain: isoDomain, generation: generation,
                bank: ib, capacity: 2, cancellation: isoCancel, canvas: .program
            ) { frame in
                frontier.receiveOther(frame, session: isess, bank: ib)
            }
        }

        let clock = ContinuousClock()
        let started = clock.now
        sampler.reset(); _ = sampler.sample()
        let sourceStart = CMTimeConvertScale(CMClockGetTime(CMClockGetHostTimeClock()), timescale: 48_000, method: .roundTowardNegativeInfinity)
        cueClock.start(atHostSeconds: sourceStart.seconds)

        final class StopBoundary: @unchecked Sendable {
            private let lock = NSLock()
            private var value: CMTime?
            func set(_ t: CMTime) { lock.withLock { value = t } }
            func get() -> CMTime? { lock.withLock { value } }
        }
        let stopBoundary = StopBoundary()
        let audioTask = Task.detached(priority: .userInitiated) {
            var frames: Int64 = 0
            while true {
                let pts = sourceStart + CMTime(value: frames, timescale: 48_000)
                if let b = stopBoundary.get(), pts >= b { return }
                let sample = try cueAudio(at: Double(frames) / 48_000.0, pts: pts, cues: cues, cueDuration: 0.12, amplitude: 0.80)
                progSession.appendAudio(sample)
                secondarySession?.appendAudio(sample)
                isoSession?.appendAudio(sample)
                fanoutRef?.enqueueAudio(sample)
                frames += 480
                try await clock.sleep(until: started.advanced(by: .milliseconds(frames * 1000 / 48_000)))
            }
        }

        await engine.run(scene: scene, canvasSize: CGSize(width: width, height: height), frameRate: fps)
        var deadline = started
        var delays: [Double] = []
        var resources: [DesktopResourceSnapshot] = []
        var lastSampleTime = -Double.infinity
        while clock.now < started.advanced(by: .seconds(seconds)) {
            deadline = deadline.advanced(by: .milliseconds(20))
            try await clock.sleep(until: deadline)
            let d = deadline.duration(to: clock.now).components
            let delayMs = max(0, Double(d.seconds) * 1000.0 + Double(d.attoseconds) / 1e15)
            delays.append(delayMs)
            if ProcessInfo.processInfo.systemUptime - lastSampleTime >= 1.0 {
                let snap = sampler.sample(mainActorDelayMilliseconds: delayMs)
                resources.append(snap); lastSampleTime = snap.uptime
            }
        }

        let observedPubEncoders = outputs?.encoderSessionCount ?? 0
        await engine.stop()
        progCancel.cancel(); secCancel.cancel(); isoCancel.cancel()
        let progDelivery = await engine.removeFrameDelivery(progLease)
        progSession.updateVideoDelivery(.init(progDelivery))
        if let sl = secLease {
            let sd = await engine.removeFrameDelivery(sl)
            secondarySession?.updateVideoDelivery(.init(sd))
        }
        if let il = isoLease {
            let id = await engine.removeFrameDelivery(il)
            isoSession?.updateVideoDelivery(.init(id))
        }
        let metrics = await engine.metricsSnapshot()
        let kernels = await engine.kernelMetricsSnapshot()
        let endPTS = frontier.close()
        progSession.sealVideo()
        secondarySession?.sealVideo()
        isoSession?.sealVideo()
        stopBoundary.set(endPTS.isNumeric ? endPTS : CMClockGetTime(CMClockGetHostTimeClock()))
        _ = try? await audioTask.value

        var pubDrops = 0
        if let outputs {
            let diag = await outputs.diagnosticsSnapshot()
            pubDrops = diag.reduce(0) { $0 + $1.videoMailboxDrops + ($1.encoderCongestionDrops ?? 0) }
            outputs.stopAll()
            let stopDeadline = ContinuousClock.now.advanced(by: .seconds(12))
            while (outputs.activeCount > 0 || outputs.encoderSessionCount > 0) && ContinuousClock.now < stopDeadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            let rxDeadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !receivers.allSatisfy({ !$0.isRunning }) && ContinuousClock.now < rxDeadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            for p in receivers where p.isRunning { p.interrupt() }
            try await Task.sleep(for: .milliseconds(200))
        }

        let progResult = await withCheckedContinuation { cont in progSession.finish { cont.resume(returning: $0) } }
        let secResult: ProgramRecordingSession.Result?
        if let ss = secondarySession {
            secResult = await withCheckedContinuation { cont in ss.finish { cont.resume(returning: $0) } }
        } else { secResult = nil }
        let isoResult: ProgramRecordingSession.Result?
        if let isess = isoSession {
            isoResult = await withCheckedContinuation { cont in isess.finish { cont.resume(returning: $0) } }
        } else { isoResult = nil }

        let summary = ResourceWindowSummary.summarize(resources: resources, mainActorDelays: delays)

        let totalRecDrops = progResult.progress.droppedVideo + progResult.progress.droppedAudio
            + (secResult?.progress.droppedVideo ?? 0) + (secResult?.progress.droppedAudio ?? 0)
            + (isoResult?.progress.droppedVideo ?? 0) + (isoResult?.progress.droppedAudio ?? 0)

        var validatedCount = 0
        let expectedOutputFiles = 1 + (enableSecondaryRecording ? 1 : 0) + (enableIsolatedRecording ? 1 : 0) + pubURLs.count
        var syncResults: [PeriodicAVSyncResult] = []
        if progResult.completed {
            _ = try await inspectDecodedMediaTrackCount(progURL)
            validatedCount += 1
            syncResults.append(try await verifyPeriodicAVSync(url: progURL, width: width, height: height,
                sampleXFraction: 0.14, sampleYFraction: 0.82, expectedCues: cues))
        }
        if secResult?.completed == true {
            _ = try await inspectDecodedMediaTrackCount(secURL)
            validatedCount += 1
        }
        if isoResult?.completed == true {
            _ = try await inspectDecodedMediaTrackCount(isoURL)
            validatedCount += 1
        }
        for (_, pubURL) in pubURLs {
            if FileManager.default.fileExists(atPath: pubURL.path) {
                _ = try await inspectDecodedMediaTrackCount(pubURL)
                validatedCount += 1
                syncResults.append(try await verifyPeriodicAVSync(url: pubURL, width: width, height: height,
                    sampleXFraction: 0.14, sampleYFraction: 0.82, expectedCues: cues))
            }
        }

        let recordingEncoders = 1 + (enableSecondaryRecording ? 1 : 0) + (enableIsolatedRecording ? 1 : 0)
        let activeEncoders = recordingEncoders + observedPubEncoders
        let expectedEncoders = recordingEncoders + (publishTransports.isEmpty ? 0 : (sharedPublishing ? 1 : publishTransports.count))
        let minFrames = Int(Double(fps) * max(1, seconds - 2))
        let allSyncPassed = !syncResults.isEmpty && syncResults.allSatisfy(\.passed)
        let worstSync = syncResults.max(by: { ($0.maxAbsOffsetMilliseconds ?? 0) < ($1.maxAbsOffsetMilliseconds ?? 0) }) ?? syncResults.first

        let checks: [PerformanceWorkloadCheck] = [
            .check("encoderStep_\(label)_cadence", metrics.rendered >= minFrames && metrics.failed == 0,
                   "Rendered \(metrics.rendered) frames (\(String(format: "%.2f", metrics.achievedFPS)) fps, failed \(metrics.failed))."),
            .check("encoderStep_\(label)_outputs", validatedCount == expectedOutputFiles && totalRecDrops == 0 && activeEncoders == expectedEncoders,
                   "Validated \(validatedCount)/\(expectedOutputFiles) outputs, activeEncoders=\(activeEncoders) (expected \(expectedEncoders)), recDrops=\(totalRecDrops), pubDrops=\(pubDrops)."),
            .check("encoderStep_\(label)_avSync", allSyncPassed,
                   worstSync?.summary ?? "No A/V sync result.")
        ]

        return MultiEncoderStepResult(
            label: label, activeEncoders: activeEncoders, activeOutputs: expectedOutputFiles,
            sharedPublishingEncoder: sharedPublishing, seconds: seconds,
            compositor: metrics, kernels: kernels,
            recordingDrops: totalRecDrops, publisherDrops: pubDrops,
            resourceSummary: summary, avSync: worstSync,
            outputFilesValidated: validatedCount, checks: checks
        )
    }

    // MARK: - Workload 5A: Local Storage Sequential Write Ceiling

    private static func runStorageCeiling(directory: URL) throws -> StorageCeilingResult {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let chunkBytes = 4 * 1024 * 1024 // 4 MiB
        var block = Data(count: chunkBytes)
        block.withUnsafeMutableBytes { raw in
            let ptr = raw.bindMemory(to: UInt64.self)
            for i in 0..<ptr.count { ptr[i] = UInt64(i) &* 0x9E3779B97F4A7C15 }
        }
        let totalChunks = 64 // 256 MiB
        let totalBytes = Int64(totalChunks) * Int64(chunkBytes)

        // 1. Single-stream fsync + F_FULLFSYNC
        let singleURL = directory.appendingPathComponent("seq-single.bin")
        defer { try? FileManager.default.removeItem(at: singleURL) }
        let fd = open(singleURL.path, O_CREAT | O_WRONLY | O_TRUNC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let t0 = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<totalChunks {
            try block.withUnsafeBytes { raw in
                var written = 0
                while written < chunkBytes {
                    let n = write(fd, raw.baseAddress!.advanced(by: written), chunkBytes - written)
                    if n <= 0 { throw CocoaError(.fileWriteUnknown) }
                    written += n
                }
            }
        }
        fsync(fd)
        let tFsync = DispatchTime.now().uptimeNanoseconds
        _ = fcntl(fd, F_FULLFSYNC)
        let tFull = DispatchTime.now().uptimeNanoseconds
        close(fd)

        let fsyncSec = max(0.001, Double(tFsync - t0) / 1e9)
        let fullSec = max(0.001, Double(tFull - t0) / 1e9)
        let singleFsyncMBs = Double(totalBytes) / 1_048_576.0 / fsyncSec
        let singleFullMBs = Double(totalBytes) / 1_048_576.0 / fullSec

        // 2. Concurrent 4-stream sequential write (4 × 64 MiB = 256 MiB total)
        let chunksPerStream = 16
        let streamURLs = (0..<4).map { directory.appendingPathComponent("seq-stream-\($0).bin") }
        defer { for u in streamURLs { try? FileManager.default.removeItem(at: u) } }
        let group = DispatchGroup()
        final class ErrorBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Error?
            func set(_ e: Error) { lock.withLock { value = e } }
            func get() -> Error? { lock.withLock { value } }
        }
        let errorBox = ErrorBox()
        let frozenBlock = block
        let c0 = DispatchTime.now().uptimeNanoseconds
        for url in streamURLs {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                let sfd = open(url.path, O_CREAT | O_WRONLY | O_TRUNC, 0o600)
                guard sfd >= 0 else { errorBox.set(CocoaError(.fileWriteUnknown)); return }
                defer { close(sfd) }
                for _ in 0..<chunksPerStream {
                    let ok = frozenBlock.withUnsafeBytes { raw -> Bool in
                        var written = 0
                        while written < chunkBytes {
                            let n = write(sfd, raw.baseAddress!.advanced(by: written), chunkBytes - written)
                            if n <= 0 { return false }
                            written += n
                        }
                        return true
                    }
                    if !ok { errorBox.set(CocoaError(.fileWriteUnknown)); return }
                }
                fsync(sfd)
            }
        }
        group.wait()
        let c1 = DispatchTime.now().uptimeNanoseconds
        if let writeError = errorBox.get() { throw writeError }
        let concurrentMBs = Double(totalBytes) / 1_048_576.0 / max(0.001, Double(c1 - c0) / 1e9)

        // Compare sustained MB/s against recording bitrates (Mbps / 8 = MB/s).
        let rate1080p30 = 8.0 / 8.0      // 1.0 MB/s
        let rate4K30 = 25.0 / 8.0        // 3.125 MB/s
        let rate4x1080p30 = 32.0 / 8.0   // 4.0 MB/s
        let h1080 = singleFullMBs / rate1080p30
        let h4k = singleFullMBs / rate4K30
        let h4x = concurrentMBs / rate4x1080p30

        let checks: [PerformanceWorkloadCheck] = [
            .check("storageSequentialWriteCeiling", singleFullMBs >= 50.0 && concurrentMBs >= 50.0,
                   String(format: "Single fsync %.1f MB/s, F_FULLFSYNC %.1f MB/s (%.0fx 4K30), 4-stream concurrent %.1f MB/s (%.0fx 4x1080p30).",
                          singleFsyncMBs, singleFullMBs, h4k, concurrentMBs, h4x))
        ]
        return StorageCeilingResult(
            volumePath: directory.path,
            totalBytesWritten: totalBytes,
            singleStreamFsyncMBPerSecond: singleFsyncMBs,
            singleStreamFullFsyncMBPerSecond: singleFullMBs,
            concurrent4StreamFsyncMBPerSecond: concurrentMBs,
            headroomMultiple1080p30_8Mbps: h1080,
            headroomMultiple4K30_25Mbps: h4k,
            headroomMultiple4x1080p30_32Mbps: h4x,
            checks: checks
        )
    }

    // MARK: - Workload 5B: Local Loopback High-Bitrate RTMP + SRT Uplink Ceiling

    @MainActor
    private static func runLoopbackUplinkCeiling(
        directory: URL,
        sampler: DesktopResourceSampler,
        seconds: Double
    ) async throws -> LoopbackUplinkResult {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let ffmpeg = receiverExecutable() else {
            throw NSError(domain: "PerformanceQual", code: 77, userInfo: [NSLocalizedDescriptionKey: "ffmpeg-full with RTMP/SRT is required for uplink ceiling benchmark"])
        }
        let width = 1920, height = 1080, fps = 30
        let targetBitrate = 20_000_000 // 20 Mbps per transport -> 40 Mbps aggregate!
        let entropyPool = try DynamicDesktopBufferPool(width: width, height: height, count: 30, highEntropy: true)

        let outputs = DestinationOutputController(factory: { transport in
            if transport == .rtmp { return RTMPPublisher() }
            return SessionPublisher(protocol: .srt)
        })
        // Fixed-profile shared H.264/AAC encoding sustains full 20 Mbps per transport
        // (40 Mbps aggregate) simultaneously over RTMP and SRT loopback without
        // HaishinKit's loopback SRT byteSndBuf heuristic triggering spurious ABR cuts.
        outputs.sharedEncodingEnabled = true
        outputs.sharedSourceFrameRate = fps

        var receivers: [Process] = [], logHandles: [FileHandle] = []
        defer {
            outputs.stopAll()
            for p in receivers where p.isRunning { p.interrupt() }
            for h in logHandles { try? h.close() }
        }

        let rtmpFile = directory.appendingPathComponent("uplink-rtmp.mp4")
        let srtFile = directory.appendingPathComponent("uplink-srt.mp4")
        let transports: [(StreamCore.StreamProtocol, URL)] = [(.rtmp, rtmpFile), (.srt, srtFile)]
        var baseSettings = StreamSettings.default
        baseSettings.outputProfile = OutputProfile(canvasWidth: width, canvasHeight: height, frameRate: fps)
        baseSettings.videoQuality = min(width, height)
        baseSettings.frameRate = fps
        baseSettings.videoBitrate = targetBitrate
        baseSettings.audioBitrate = 192_000
        baseSettings.destinationKeyframeSeconds = 2

        var rtmpDestID = UUID(), srtDestID = UUID()
        for (transport, outFile) in transports {
            let port = Int.random(in: 24_000...44_000)
            let logFile = directory.appendingPathComponent("uplink-\(transport.rawValue).log")
            let (proc, handle) = try spawnReceiver(ffmpeg: ffmpeg, transport: transport, port: port, outputFile: outFile, logFile: logFile)
            receivers.append(proc); logHandles.append(handle)
            let bindDeadline = ContinuousClock.now.advanced(by: .seconds(10))
            while !receiverReady(proc, transport: transport, port: port) && ContinuousClock.now < bindDeadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            guard receiverReady(proc, transport: transport, port: port) else {
                throw NSError(domain: "PerformanceQual", code: 30, userInfo: [NSLocalizedDescriptionKey: "Uplink receiver did not bind for \(transport.rawValue)"])
            }
            var local = baseSettings
            local.selectedProtocol = transport
            local.rtmpURL = transport == .srt ? "srt://127.0.0.1:\(port)?mode=caller&latency=50&maxbw=0" : "rtmp://127.0.0.1:\(port)/live"
            local.streamKey = transport == .rtmp ? "qual" : ""
            let dest = StreamDestination(name: "Uplink \(transport.rawValue)", transport: transport,
                                         outputProfile: baseSettings.outputProfile, videoBitrate: targetBitrate, audioBitrate: 192_000)
            if transport == .rtmp { rtmpDestID = dest.id } else { srtDestID = dest.id }
            outputs.start(dest, settings: local, sourceSize: CGSize(width: width, height: height))
        }
        let liveDeadline = ContinuousClock.now.advanced(by: .seconds(10))
        while outputs.liveCount < 2 && ContinuousClock.now < liveDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        guard outputs.liveCount == 2 else {
            throw NSError(domain: "PerformanceQual", code: 31, userInfo: [NSLocalizedDescriptionKey: "Uplink publishers did not go live: \(outputs.states)"])
        }

        let fanout = outputs.fanout
        let clock = ContinuousClock()
        let started = clock.now
        sampler.reset(); _ = sampler.sample()
        let originPTS = CMTimeConvertScale(CMClockGetTime(CMClockGetHostTimeClock()), timescale: 48_000, method: .roundTowardNegativeInfinity)

        let videoFeed = Task.detached(priority: .userInitiated) {
            var frameIndex: Int64 = 0
            while !Task.isCancelled {
                let pts = originPTS + CMTime(value: frameIndex * 1600, timescale: 48_000) // exact 30fps
                let px = entropyPool.nextFrame()
                var fmt: CMVideoFormatDescription?
                CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: px, formatDescriptionOut: &fmt)
                var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: pts, decodeTimeStamp: .invalid)
                var sb: CMSampleBuffer?
                CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: px, formatDescription: fmt!, sampleTiming: &timing, sampleBufferOut: &sb)
                if let sb { fanout.enqueueVideo(sb, canvas: .program) }
                frameIndex += 1
                try await clock.sleep(until: started.advanced(by: .milliseconds(frameIndex * 1000 / 30)))
            }
        }
        let audioFeed = Task.detached(priority: .userInitiated) {
            var sampleFrames: Int64 = 0
            while !Task.isCancelled {
                let pts = originPTS + CMTime(value: sampleFrames, timescale: 48_000)
                let audio = try cueAudio(at: Double(sampleFrames) / 48_000.0, pts: pts, cues: [], backgroundAmplitude: 0.25)
                fanout.enqueueAudio(audio)
                sampleFrames += 480
                try await clock.sleep(until: started.advanced(by: .milliseconds(sampleFrames * 1000 / 48_000)))
            }
        }
        defer { videoFeed.cancel(); audioFeed.cancel() }

        var deadline = started
        var delays: [Double] = []
        var resources: [DesktopResourceSnapshot] = []
        var lastSampleTime = -Double.infinity
        var startupBaseline: (rtmp: Int, srt: Int)?
        while clock.now < started.advanced(by: .seconds(seconds)) {
            deadline = deadline.advanced(by: .milliseconds(20))
            try await clock.sleep(until: deadline)
            let d = deadline.duration(to: clock.now).components
            let delayMs = max(0, Double(d.seconds) * 1000.0 + Double(d.attoseconds) / 1e15)
            delays.append(delayMs)
            // Capture post-IDR startup baseline after 0.5s so pre-origin AAC priming packets
            // trimmed at DestinationEncodedMailbox alignment are not conflated with steady-state drops.
            if startupBaseline == nil && clock.now >= started.advanced(by: .milliseconds(500)) {
                let d0 = await outputs.diagnosticsSnapshot()
                let r0 = d0.first { $0.id == rtmpDestID.uuidString }?.videoMailboxDrops ?? 0
                let s0 = d0.first { $0.id == srtDestID.uuidString }?.videoMailboxDrops ?? 0
                startupBaseline = (r0, s0)
            }
            if ProcessInfo.processInfo.systemUptime - lastSampleTime >= 1.0 {
                let snap = sampler.sample(mainActorDelayMilliseconds: delayMs)
                resources.append(snap); lastSampleTime = snap.uptime
            }
        }

        let diag = await outputs.diagnosticsSnapshot()
        let rtmpDiag = diag.first { $0.id == rtmpDestID.uuidString }
        let srtDiag = diag.first { $0.id == srtDestID.uuidString }
        let rtmpDrops = max(0, (rtmpDiag?.videoMailboxDrops ?? 0) - (startupBaseline?.rtmp ?? 0)) + (rtmpDiag?.encoderCongestionDrops ?? 0)
        let srtDrops = max(0, (srtDiag?.videoMailboxDrops ?? 0) - (startupBaseline?.srt ?? 0)) + (srtDiag?.encoderCongestionDrops ?? 0)

        videoFeed.cancel(); audioFeed.cancel()
        outputs.stopAll()
        let stopDeadline = ContinuousClock.now.advanced(by: .seconds(12))
        while (outputs.activeCount > 0 || outputs.encoderSessionCount > 0) && ContinuousClock.now < stopDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let rxDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !receivers.allSatisfy({ !$0.isRunning }) && ContinuousClock.now < rxDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        for p in receivers where p.isRunning { p.interrupt() }
        try await Task.sleep(for: .milliseconds(200))

        let rtmpInfo = try await inspectDecodedMediaTrackCount(rtmpFile)
        let srtInfo = try await inspectDecodedMediaTrackCount(srtFile)
        let rtmpBytes = (try? FileManager.default.attributesOfItem(atPath: rtmpFile.path)[.size] as? NSNumber)?.int64Value ?? 0
        let srtBytes = (try? FileManager.default.attributesOfItem(atPath: srtFile.path)[.size] as? NSNumber)?.int64Value ?? 0
        let rtmpMbps = Double(rtmpBytes * 8) / max(1.0, rtmpInfo.durationSeconds) / 1_000_000.0
        let srtMbps = Double(srtBytes * 8) / max(1.0, srtInfo.durationSeconds) / 1_000_000.0
        let aggMbps = rtmpMbps + srtMbps
        let summary = ResourceWindowSummary.summarize(resources: resources, mainActorDelays: delays)
        let minExpectedFrames = Int(Double(fps) * max(1, seconds - 3))

        let checks: [PerformanceWorkloadCheck] = [
            .check("loopbackUplinkRTMP", rtmpInfo.videoFrames >= minExpectedFrames && rtmpMbps >= 10.0 && rtmpDrops == 0,
                   String(format: "RTMP loopback sustained %.2f Mbps (%d decoded frames, %.2fs, drops %d).", rtmpMbps, rtmpInfo.videoFrames, rtmpInfo.durationSeconds, rtmpDrops)),
            .check("loopbackUplinkSRT", srtInfo.videoFrames >= minExpectedFrames && srtMbps >= 10.0 && srtDrops == 0,
                   String(format: "SRT loopback sustained %.2f Mbps (%d decoded frames, %.2fs, drops %d).", srtMbps, srtInfo.videoFrames, srtInfo.durationSeconds, srtDrops)),
            .check("loopbackUplinkAggregate", aggMbps >= 20.0,
                   String(format: "Simultaneous RTMP+SRT loopback aggregate %.2f Mbps.", aggMbps))
        ]
        return LoopbackUplinkResult(
            seconds: seconds,
            targetRTMPMbps: Double(targetBitrate) / 1_000_000.0,
            targetSRTMbps: Double(targetBitrate) / 1_000_000.0,
            measuredRTMPMbps: rtmpMbps,
            measuredSRTMbps: srtMbps,
            measuredAggregateMbps: aggMbps,
            rtmpDecodedFrames: rtmpInfo.videoFrames,
            srtDecodedFrames: srtInfo.videoFrames,
            rtmpDrops: rtmpDrops,
            srtDrops: srtDrops,
            resourceSummary: summary,
            checks: checks
        )
    }
}
