import AVFoundation
import CoreMedia
import Foundation
import StreamCore

private final class StaticFrame: @unchecked Sendable {
    let buffer: CVPixelBuffer
    init() throws { buffer = CMSampleBufferGetImageBuffer(try ProgramRecordingFixtures.video(at: 0, noisy: true))! }
}

private final class ArrivalProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var firstPTS: Double?
    private var firstArrival: Double?
    private var lastPTS: Double?
    private var lastArrival: Double?
    private var monotonic = true
    private var accepting = true
    private var sourceEnd: CMTime = .invalid
    func receive(_ frame: CompositedFrame, warmingFrames: Int, recording: ProgramRecordingSession, bank: RawVideoResourceBank) {
        let arrival = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        lock.lock(); defer { lock.unlock() }
        guard accepting else { return }
        recording.appendPreparedVideo(.init(sample: frame.sampleBuffer, bank: bank))
        sourceEnd = frame.presentationTime + frame.frameDuration
        guard frame.sequence > warmingFrames else { return }
        if let lastPTS, frame.presentationTime.seconds <= lastPTS { monotonic = false }
        if firstPTS == nil { firstPTS = frame.presentationTime.seconds; firstArrival = arrival }
        lastPTS = frame.presentationTime.seconds; lastArrival = arrival; count += 1
    }
    // Closing admission under the same lock fences an in-flight sink callback;
    // no frame can enter the recorder after this source frontier is returned.
    func closeVideo() -> CMTime {
        lock.lock(); defer { lock.unlock() }
        accepting = false
        return sourceEnd
    }
    func snapshot() -> (count: Int, error: Double, monotonic: Bool) {
        lock.lock(); defer { lock.unlock() }
        let error = abs(((lastPTS ?? 0) - (firstPTS ?? 0)) - ((lastArrival ?? 0) - (firstArrival ?? 0)))
        return (count, error, monotonic)
    }
}

private final class AudioFinishBoundary: @unchecked Sendable {
    private let lock = NSLock()
    private var value: CMTime?
    func set(_ time: CMTime) { lock.lock(); value = time; lock.unlock() }
    func snapshot() -> CMTime? { lock.lock(); defer { lock.unlock() }; return value }
}

private final class RecordingFailureFinalizer: @unchecked Sendable {
    private let lock = NSLock()
    private weak var session: ProgramRecordingSession?
    private var failedBeforeInstall = false
    func install(_ session: ProgramRecordingSession) {
        lock.lock(); self.session = session; let finish = failedBeforeInstall; lock.unlock()
        if finish { session.finish { _ in } }
    }
    func failed() {
        lock.lock(); let session = self.session; failedBeforeInstall = true; lock.unlock()
        session?.finish { _ in }
    }
}

private struct PerformanceVideoResourcePolicy: Codable {
    let sourcePoolThreshold: Int
    let recordingQueueCapacity: Int
    let recordingQueueByteBudget: Int
    let recordingHeadroom: Int
    let recordingPoolThreshold: Int
    let recordingBytesPerBuffer: UInt64
    let recordingQueueCostBytes: UInt64
    let slowPoolThreshold: Int
}

private struct WorkloadResult: Codable {
    var width: Int
    var height: Int
    var fps: Int
    var layers: Int
    var seconds: Double
    var compositor: CompositionMetrics
    var videoResourcePolicy: PerformanceVideoResourcePolicy
    var recordingVideoDelivery: FrameDeliveryStatistics
    var slowVideoDelivery: FrameDeliveryStatistics
    var healthySinkFrames: Int
    var hostClockDurationErrorSeconds: Double
    var maxMainActorSchedulingDelayMilliseconds: Double
    var processCPUSeconds: Double
    var peakMemoryBytes: Int64
    var recording: ProgramRecordingSession.Progress
    var recordingComplete: Bool
    var producedAudioFrames: Int64
    var sourceAudioTailCoverageSeconds: Double?
    var workload: String
    var decodedSourceFrames: Int
    var resources: [DesktopResourceSnapshot]
    var kernels: CompositionKernelMetrics
    var storageBytesPerSecond: Double
    var maximumRecordingFrontierSkewSeconds: Double?
    var validationSeconds: Double
    var replaySource: PerformanceReplayInventory?
    var periodicAVSync: PeriodicAVSyncResult?
    var checks: [PerformanceWorkloadCheck]
    var validationComplete: Bool
}

private final class PerformanceRecordingProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var maximumSkew: Double?
    func receive(_ event: ProgramRecordingSession.Event) {
        guard case .progress(let value) = event, let skew = value.avEndDifferenceSeconds, skew.isFinite else { return }
        lock.withLock { maximumSkew = max(maximumSkew ?? 0, abs(skew)) }
    }
    var skew: Double? { lock.withLock { maximumSkew } }
}

private struct PerformanceReport: Codable {
    var date = Date()
    var os = ProcessInfo.processInfo.operatingSystemVersionString
    var hardwareModel = StudioDiagnosticSnapshot.machineModel()
    var processors = ProcessInfo.processInfo.processorCount
    var physicalMemory = ProcessInfo.processInfo.physicalMemory
    var architecture = DesktopResourceSampler.architecture
    var processTranslated = DesktopResourceSampler.isTranslated
    var configuration = PerformanceQualification.buildConfiguration
    var limitations: String
    var metal: DesktopMetalCapabilities
    var publishingOutputs = 0
    var encoderSessions = 1
    var uplinkQualification = "Not measured by this local recorder workload; use the actual healthy RTMP/SRT fixture."
    var status: String
    var workloads: [WorkloadResult]
    var qualification: PerformanceQualificationReport?
}

@main struct StudioPerformanceHarness {
    @MainActor static func main() async throws {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .userInitiated, .latencyCritical],
            reason: "Studio performance qualification"
        )
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let sustained = CommandLine.arguments.contains("--sustained")
        let fullQualification = CommandLine.arguments.contains("--full-qualification")
            || ProcessInfo.processInfo.environment["PERFORMANCE_FULL_QUALIFICATION"] == "1"
        let extrasOnly = CommandLine.arguments.contains("--qualification-extras-only")
        let quickExtras = CommandLine.arguments.contains("--quick-extras")
        let requestedSeconds = ProcessInfo.processInfo.environment["STUDIO_PERFORMANCE_SECONDS"].flatMap(Double.init) ?? 180
        guard requestedSeconds.isFinite, !sustained || (120...600).contains(requestedSeconds) else {
            throw NSError(domain: "StudioPerformance", code: 1, userInfo: [NSLocalizedDescriptionKey: "Sustained workloads require 120–600 seconds per case."])
        }
        let workloadSeconds = sustained ? requestedSeconds : 10
        let allCases = [(1280, 720, 30), (1920, 1080, 30), (1920, 1080, 60), (3840, 2160, 30)]
        let cases = extrasOnly ? [] : (sustained ? [allCases[1], allCases[1]] : (CommandLine.arguments.contains("--4k-only") ? [allCases[3]] : allCases))
        var results: [WorkloadResult] = []
        var qualificationReport: PerformanceQualificationReport?
        var previousRecording: URL?
        let sampler = DesktopResourceSampler()
        let journal = PerformanceEvidenceJournal(directory: directory)
        let limitations = sustained
            ? (fullQualification
                ? "Apple Silicon (arm64) Release qualification: sustained static/layer + H.264 replay with periodic flash/tone waveform A/V sync (<80ms), representative multi-source mix with optional preview degradation, 1->4 concurrent encoder scaling + shared-encoder path + 5th refusal, local storage write ceilings, and local loopback RTMP/SRT uplink ceilings. Public Internet WAN uplink jitter remains external to loopback testing. Main-actor delay is a responsiveness proxy; kernel time is not GPU utilization."
                : "Sustained owned static/layer and actual H.264 replay/encoding workloads with periodic flash/tone waveform A/V sync (<80ms); no physical capture, universal capacity, or public Internet uplink qualification. Actual-source decoder cadence is distinct from nominal output capacity. Main-actor delay is a responsiveness proxy; kernel time is not GPU utilization.")
            : (extrasOnly
                ? "Apple Silicon (arm64) standalone qualification extras (representative multi-source mix, 1->4 encoder scaling + shared encoder, storage ceiling, loopback RTMP/SRT uplink ceiling)."
                : "Ten-second owned static/layer smoke baseline with periodic flash/tone waveform A/V sync (<80ms); not sustained or physical/network qualification.")
        func persist() throws {
            let workloadFailed = results.contains { $0.checks.contains { $0.status == .failed } }
            let qualFailed = qualificationReport?.checks.contains { $0.status == .failed } ?? false
            let failed = workloadFailed || qualFailed
            let workloadsComplete = results.count == cases.count && results.allSatisfy(\.validationComplete)
            let qualComplete = !(fullQualification || extrasOnly) || qualificationReport != nil
            let complete = workloadsComplete && qualComplete
            let uplinkNote = qualificationReport.map {
                String(format: "Measured local loopback simultaneous RTMP %.2f Mbps + SRT %.2f Mbps (%.2f Mbps aggregate, %d/%d drops). Public Internet WAN variance remains external.",
                       $0.loopbackUplink.measuredRTMPMbps, $0.loopbackUplink.measuredSRTMbps,
                       $0.loopbackUplink.measuredAggregateMbps, $0.loopbackUplink.rtmpDrops, $0.loopbackUplink.srtDrops)
            } ?? "Not measured by this local recorder workload; run with --full-qualification or the actual healthy RTMP/SRT fixture."
            try journal.write(PerformanceReport(limitations: limitations, metal: sampler.metalCapabilities,
                publishingOutputs: qualificationReport != nil ? 2 : 0,
                encoderSessions: qualificationReport != nil ? 4 : 1,
                uplinkQualification: uplinkNote,
                status: failed ? "failed" : complete ? "passed" : "incomplete",
                workloads: results, qualification: qualificationReport), name: "performance.json")
        }
        try persist()
        print("Performance artifacts: \(directory.path)")
        let fixed = try StaticFrame()
        for (caseIndex, (width, height, fps)) in cases.enumerated() {
            let replay = PerformanceOwnedReplay()
            let replayURL = sustained && caseIndex == 1 ? previousRecording : nil
            let replaySource: PerformanceReplayInventory?
            if let replayURL { replaySource = try await PerformanceOwnedReplay.inventory(url: replayURL, workloadSeconds: workloadSeconds) }
            else { replaySource = nil }
            var scene = Scene.screenPlusCam(name: "Synthetic static desktop and camera")
            for index in 0..<6 {
                scene.layers.append(LayerNode(name: "Editable shape \(index)", payload: .shape(ShapeSourcePayload(fillColorHex: "#245A86")),
                    transform: LayerTransform(position: GraphPoint(x: 0.1 + Double(index) * 0.12, y: 0.76), size: GraphSize(width: 0.08, height: 0.12), anchor: .topLeft)))
            }
            for index in 0..<4 {
                scene.layers.append(LayerNode(name: "Editable title \(index)", payload: .text(TextSourcePayload(text: "Workload title \(index)", fontSize: 30)),
                    transform: LayerTransform(position: GraphPoint(x: 0.02, y: Double(index) * 0.08), size: GraphSize(width: 0.65, height: 0.07), anchor: .topLeft)))
            }
            let periodicCues = PerformanceQualification.cueSchedule(workloadSeconds: workloadSeconds)
            let cueClock = PeriodicCueClock(cues: periodicCues, duration: 0.12)
            var cueScene = scene
            cueScene.layers[2].payload = .shape(ShapeSourcePayload(fillColorHex: "#FFFFFF"))
            let frozenCueScene = cueScene
            let engine = CompositionEngine(screenProvider: { replay.frame(fallback: fixed.buffer) }, cameraProvider: { .init(buffer: replay.frame(fallback: fixed.buffer), position: .back) },
                sourcePayloadProvider: { [:] }, overlayContextProvider: { .empty }, sceneRegistryProvider: { [:] },
                transitionRequestProvider: { nil }, annotationProvider: { .empty }, canvasSize: CGSize(width: width, height: height), frameRate: fps,
                frameOverrideProvider: {
                    let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
                    return cueClock.isCueActive(atHostSeconds: now) ? frozenCueScene : nil
                })
            let probe = ArrivalProbe()
            var configuration = ProgramRecordingSession.Configuration()
            configuration.frameRate = fps
            if sustained { configuration.minimumSpaceBytes = 512 * 1_024 * 1_024; configuration.lowSpaceWarningBytes = 256 * 1_024 * 1_024 }
            else { configuration.minimumSpaceBytes = 1; configuration.lowSpaceWarningBytes = 1 }
            // Match shipping Program recording: preserve the original queue
            // count/byte policy plus pending2, callback1, native1 and copy1.
            // Admit the actual source4 in the SAME pre-writer transaction.
            let workspace = UUID(), generation = UUID()
            let recordingDomain = StableFrameDomainID(workspace: workspace, kind: .recording,
                outputID: "performance-recording", plane: .program)
            let slowDomain = StableFrameDomainID(workspace: workspace, kind: .validation,
                outputID: "deliberate80ms", plane: .program)
            let sourceRequest = try engine.sourceFrameResourceRequest(canvasSize: CGSize(width: width, height: height))
            let videoAdmissionResources = try RawVideoResourceCoordinator.shared.reserveBatch([
                sourceRequest,
                .init(domain: recordingDomain, descriptor: .init(width: width, height: height, capacityPolicy:
                    .recording(videoCapacity: configuration.videoCapacity,
                        maxQueuedBytes: UInt64(configuration.maxVideoMemoryBytes), headroom: 5)), sessionGeneration: generation),
                // This recipient has one pending callback, one active callback
                // and one incoming copy; it has no downstream native queue.
                .init(domain: slowDomain, descriptor: .init(width: width, height: height, capacity: 3), sessionGeneration: generation)
            ])
            defer { RawVideoResourceCoordinator.shared.rollback(videoAdmissionResources) }
            let sourceResources = try videoAdmissionResources.selecting(domain: sourceRequest.domain)
            defer { RawVideoResourceCoordinator.shared.rollback(sourceResources) }
            let recordingResources = try videoAdmissionResources.selecting(domain: recordingDomain)
            defer { RawVideoResourceCoordinator.shared.rollback(recordingResources) }
            let slowResources = try videoAdmissionResources.selecting(domain: slowDomain)
            defer { RawVideoResourceCoordinator.shared.rollback(slowResources) }
            let sourceBank = sourceResources.banks[0], recordingBank = recordingResources.banks[0], slowBank = slowResources.banks[0]
            let recordingCancellation = FrameDeliveryCancellation(), slowCancellation = FrameDeliveryCancellation()
            defer {
                recordingCancellation.cancel(); slowCancellation.cancel()
                RawVideoResourceCoordinator.shared.retire(bankID: recordingBank.id)
                RawVideoResourceCoordinator.shared.retire(bankID: slowBank.id)
                // Per-child defers release every selected claim, including
                // partial selection failure. Engine installation MOVES its
                // source claim, so stale caller rollback cannot revoke it.
            }
            configuration.videoBank = recordingBank
            let videoResourcePolicy = PerformanceVideoResourcePolicy(sourcePoolThreshold: sourceBank.allocationThreshold,
                recordingQueueCapacity: configuration.videoCapacity, recordingQueueByteBudget: configuration.maxVideoMemoryBytes,
                recordingHeadroom: 5, recordingPoolThreshold: recordingBank.allocationThreshold,
                recordingBytesPerBuffer: recordingBank.bytesPerBuffer, recordingQueueCostBytes: recordingBank.queueCostBytes,
                slowPoolThreshold: slowBank.allocationThreshold)
            let url = directory.appendingPathComponent("case\(caseIndex)-\(width)x\(height)-\(fps).mp4")
            let finalizer = RecordingFailureFinalizer()
            let recordingProbe = PerformanceRecordingProbe()
            let recording = ProgramRecordingSession(outputURL: url, configuration: configuration, event: { event in
                recordingProbe.receive(event)
                if case .failed = event { finalizer.failed() }
            })
            finalizer.install(recording)
            let token = UUID(), slowToken = UUID()
            let recordingLease = try await engine.installFrameDelivery(token: token, domain: recordingDomain, generation: generation,
                bank: recordingBank, sourceBank: sourceBank, sourceReceipt: sourceResources,
                capacity: 2, cancellation: recordingCancellation) { frame in
                probe.receive(frame, warmingFrames: fps, recording: recording, bank: recordingBank)
            }
            // The original deliberate80ms consumer and pending1 behavior remain.
            let slowLease = try await engine.installFrameDelivery(token: slowToken, domain: slowDomain, generation: generation,
                bank: slowBank, capacity: 1, cancellation: slowCancellation) { _ in Thread.sleep(forTimeInterval: 0.080) }
            var before = StudioDiagnosticSnapshot(); before.sampleProcess()
            let clock = ContinuousClock(); let started = clock.now
            // Discard the baseline so retained CPU deltas cover only this case.
            sampler.reset()
            _ = sampler.sample()
            let decode: Task<Void, Error>? = replayURL.map { url in Task.detached { try await replay.run(url: url) } }
            defer { decode?.cancel() }
            let sourceStart = CMTimeConvertScale(CMClockGetTime(CMClockGetHostTimeClock()), timescale: 48_000, method: .roundTowardNegativeInfinity)
            cueClock.start(atHostSeconds: sourceStart.seconds)
            let audioBoundary = AudioFinishBoundary()
            // Independent PCM follows its original 48 kHz source grid while
            // the engine runs, carrying deterministic 1 kHz flash/tone cue
            // bursts aligned with PeriodicCueClock on Editable shape 0.
            let audio = Task { () throws -> Int64 in
                var frames: Int64 = 0
                while true {
                    let pts = sourceStart + CMTime(value: frames, timescale: 48_000)
                    if let boundary = audioBoundary.snapshot(), pts >= boundary { return frames }
                    let sample = try PerformanceQualification.cueAudio(
                        at: Double(frames) / 48_000,
                        pts: pts,
                        cues: periodicCues,
                        cueDuration: 0.12,
                        amplitude: 0.8
                    )
                    recording.appendAudio(sample)
                    frames += Int64(sample.numSamples)
                    try await clock.sleep(until: started.advanced(by: .milliseconds(frames * 1000 / 48_000)))
                }
            }
            await engine.run(scene: scene, canvasSize: CGSize(width: width, height: height), frameRate: fps)
            var deadline = started
            var maxDelay = 0.0
            var resources: [DesktopResourceSnapshot] = []
            var lastResourceTime = -Double.infinity
            while clock.now < started.advanced(by: .seconds(workloadSeconds)) {
                deadline = deadline.advanced(by: .milliseconds(20))
                try await clock.sleep(until: deadline)
                let delta = deadline.duration(to: clock.now).components
                maxDelay = max(maxDelay, Double(delta.seconds) * 1000 + Double(delta.attoseconds) / 1e15)
                if ProcessInfo.processInfo.systemUptime - lastResourceTime >= 1 {
                    let sample = sampler.sample(mainActorDelayMilliseconds: Double(delta.seconds) * 1000 + Double(delta.attoseconds) / 1e15)
                    resources.append(sample); lastResourceTime = sample.uptime
                }
            }
            await engine.stop()
            recordingCancellation.cancel(); slowCancellation.cancel()
            let recordingVideoDelivery = await engine.removeFrameDelivery(recordingLease)
            let slowVideoDelivery = await engine.removeFrameDelivery(slowLease)
            recording.updateVideoDelivery(.init(recordingVideoDelivery))
            let finalVideoSourceEnd = probe.closeVideo()
            var decodeError: String?
            if let decode {
                decode.cancel()
                do { try await decode.value }
                catch is CancellationError { /* Sampling ended; evaluate accepted frames against source PTS below. */ }
                catch { decodeError = error.localizedDescription }
            }
            recording.sealVideo()
            audioBoundary.set(finalVideoSourceEnd.isNumeric ? finalVideoSourceEnd : CMClockGetTime(CMClockGetHostTimeClock()))
            let audioFrames = try await audio.value
            let sourceAudioTailCoverage: Double? = finalVideoSourceEnd.isNumeric
                ? (sourceStart + CMTime(value: audioFrames, timescale: 48_000) - finalVideoSourceEnd).seconds : nil
            var metrics = await engine.metricsSnapshot()
            // Both registrations are now removed; their frozen receipts keep
            // truthful aggregate drops after the active-map snapshot is empty.
            metrics.subscriberDrops = recordingVideoDelivery.drops + slowVideoDelivery.drops
            let kernels = await engine.kernelMetricsSnapshot()
            let result = await withCheckedContinuation { continuation in recording.finish { continuation.resume(returning: $0) } }
            var after = StudioDiagnosticSnapshot(); after.sampleProcess()
            let arrival = probe.snapshot()
            FileHandle.standardOutput.write(Data("ARRIVALS: \(width)x\(height) count \(arrival.count), monotonic \(arrival.monotonic), rendered \(metrics.rendered), failed \(metrics.failed)\n".utf8))
            var checks: [PerformanceWorkloadCheck] = [
                .check("videoSourceFrontier", finalVideoSourceEnd.isNumeric, "An actual submitted video endpoint is required."),
                .check("monotonicArrivals", arrival.count > fps && arrival.monotonic,
                    "Actual post-warmup arrivals \(arrival.count); monotonic \(arrival.monotonic); required > \(fps)."),
                .check("hostClockDuration", arrival.error < 0.08, "Duration error \(arrival.error)s; original bound <0.08s."),
                .check("audioSourceTailCoverage", sourceAudioTailCoverage.map { $0 >= 0 } ?? false,
                    "Independent PCM must cover the final submitted video endpoint; actual \(String(describing: sourceAudioTailCoverage))s."),
                .check("recordingFinalization", result.completed, result.error ?? "Actual writer completion."),
                .init(name: "recordingDecodeInspection", status: result.completed ? .pending : .failed,
                    detail: "Original track/start/end/decode inspection has not completed.")
            ]
            if sustained {
                checks += PerformanceWorkloadCheck.cadence(fps: fps, seconds: workloadSeconds,
                    rendered: metrics.rendered, decoded: replay.decodedFrames, source: replaySource)
            }
            if replayURL != nil {
                checks.append(.check("replayDecoderCompletion", decodeError == nil, decodeError ?? "No decoder error before sampling ended."))
            }
            let measured = started.duration(to: clock.now).components
            let samplingSeconds = max(0, metrics.sampledAt - metrics.startedAt)
            let totalSeconds = Double(measured.seconds) + Double(measured.attoseconds) / 1e18
            results.append(.init(width: width, height: height, fps: fps, layers: scene.layers.count,
                seconds: samplingSeconds, compositor: metrics,
                videoResourcePolicy: videoResourcePolicy, recordingVideoDelivery: recordingVideoDelivery, slowVideoDelivery: slowVideoDelivery,
                healthySinkFrames: arrival.count, hostClockDurationErrorSeconds: arrival.error,
                maxMainActorSchedulingDelayMilliseconds: maxDelay, processCPUSeconds: after.processCPUSeconds - before.processCPUSeconds,
                peakMemoryBytes: after.peakMemoryBytes, recording: result.progress, recordingComplete: result.completed,
                producedAudioFrames: audioFrames, sourceAudioTailCoverageSeconds: sourceAudioTailCoverage,
                workload: replayURL == nil ? "Static owned desktop/camera placeholders + 10 shape/title layers" : "Real owned 1080p H.264 decode reused by desktop/camera placeholders + 10 shape/title layers",
                decodedSourceFrames: replay.decodedFrames, resources: resources, kernels: kernels,
                storageBytesPerSecond: Double(result.progress.bytesWritten) / max(1, workloadSeconds),
                maximumRecordingFrontierSkewSeconds: recordingProbe.skew,
                validationSeconds: max(0, totalSeconds - samplingSeconds), replaySource: replaySource,
                checks: checks, validationComplete: false))
            // Persist all observed resources and failed/pending gates BEFORE
            // inspecting media. Even an OS decoder stall or an internal trap
            // leaves this case and the preceding cases available to CI upload.
            try journal.write(results[caseIndex], name: "case-\(caseIndex).json")
            try persist()
            if result.completed {
                do {
                    try await ProgramRecordingFixtures.inspect(url, expectedDuration: nil, checkSync: false)
                    checks[5].status = .passed
                    checks[5].detail = "Original track/start/end/decode inspection completed."
                } catch {
                    checks[5].status = .failed
                    checks[5].detail = error.localizedDescription
                }
                do {
                    let avSync = try await PerformanceQualification.verifyPeriodicAVSync(
                        url: url, width: width, height: height,
                        sampleXFraction: 0.14, sampleYFraction: 0.82,
                        expectedCues: periodicCues, maxOffsetMilliseconds: 80.0
                    )
                    results[caseIndex].periodicAVSync = avSync
                    checks.append(.check("periodicWaveformAVSync", avSync.passed, avSync.summary))
                    print("AV-SYNC: \(width)x\(height) \(fps) fps -> \(avSync.summary)")
                } catch {
                    checks.append(.check("periodicWaveformAVSync", false, error.localizedDescription))
                }
            }
            results[caseIndex].checks = checks
            results[caseIndex].validationComplete = true
            let validated = started.duration(to: clock.now).components
            results[caseIndex].validationSeconds = max(0, Double(validated.seconds) + Double(validated.attoseconds) / 1e18 - samplingSeconds)
            try journal.write(results[caseIndex], name: "case-\(caseIndex).json")
            try persist()
            previousRecording = url
            print("SOURCE GRID: \(width)x\(height) \(fps) fps, \(audioFrames) independent PCM frames, final video source end \(finalVideoSourceEnd.seconds), PCM tail coverage \(String(describing: sourceAudioTailCoverage)) seconds, recording complete \(result.completed)")
            print("MEASURED: \(width)x\(height) \(fps) fps, \(scene.layers.count) layers, achieved \(metrics.achievedFPS), mean render \(metrics.meanRenderMilliseconds) ms, host-clock error \(arrival.error), main actor max lag \(maxDelay) ms")
        }
        if fullQualification || extrasOnly {
            let report = try await PerformanceQualification.runFullSuite(
                directory: directory,
                replaySourceURL: previousRecording,
                sampler: sampler,
                quick: quickExtras
            )
            qualificationReport = report
            try journal.write(report, name: "qualification.json")
        }
        try persist()
        let failures = results.flatMap(\.checks).filter { $0.status == .failed }
            + (qualificationReport?.checks.filter { $0.status == .failed } ?? [])
        if !failures.isEmpty {
            print("FAIL: workload qualification failed; original gates and per-case evidence retained at \(directory.path)")
            for failure in failures { print("FAILED GATE: \(failure.name): \(failure.detail)") }
            exit(1)
        }
        print("PASS: \(fullQualification ? "full Apple Silicon qualification" : extrasOnly ? "qualification extras" : sustained ? "sustained owned media" : "short smoke") workload checks and observations persisted. Artifacts: \(directory.path)")
    }
}
