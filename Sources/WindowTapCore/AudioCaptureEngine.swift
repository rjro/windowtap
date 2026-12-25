import Accelerate
@preconcurrency import AVFoundation
import CAudioRingBuffer
import CoreAudio
import Foundation
import OSLog

/// Real-time Core Audio Process Tap engine.
///
/// Key design guarantees:
/// 1. Zero virtual audio drivers & zero changes to default input/output devices.
/// 2. Private tap-only Aggregate Device — immune to AirPods/speaker switching.
/// 3. Wait-free C11 SPSC ring buffer between the Core Audio HAL IOProc thread and the background writer/meter queue.
/// 4. Live dynamic re-tapping when child/helper audio processes (Chrome Helper, WebKit.GPU, Electron) spawn or exit.
/// 5. On-the-fly format normalization (`AVAudioConverter`) into consistent stereo WAV/M4A/CAF files.
public final class AudioCaptureEngine: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.rjro.windowtap", category: "AudioCaptureEngine")

    // MARK: - Public Callbacks (dispatched on MainActor)

    public var onStateChanged: (@Sendable (CaptureState) -> Void)?
    public var onMetricsUpdated: (@Sendable (CaptureMetrics) -> Void)?
    public var onResolvedGraphUpdated: (@Sendable (ResolvedProcessGraph) -> Void)?
    public var onRecordingSaved: (@Sendable (SavedRecording) -> Void)?
    /// High-frequency (~100 Hz / 10 ms) RMS envelope callback for ultra-low-latency Anti-DAF analysis.
    public var onEnvelopeSample: (@Sendable (Float) -> Void)?

    // MARK: - Internal Synchronized State (owned by `controlQueue`)

    private let controlQueue = DispatchQueue(label: "com.rjro.windowtap.engine.control", qos: .userInitiated)
    private let drainQueue = DispatchQueue(label: "com.rjro.windowtap.engine.drain", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "com.rjro.windowtap.engine.io", qos: .userInteractive)

    private var state: CaptureState = .idle
    private var currentTarget: CaptureTarget?
    private var currentMode: CaptureMode = .monitorOnly
    private var outputFormat: CaptureOutputFormat = .m4a
    private var userMuteSourceLocally: Bool = false
    private var shieldMuteOverride: Bool = false
    private var lowLatencyMode: Bool = true
    private var customOutputURL: URL?
    private var recordingsDirectory: URL

    // Core Audio HAL handles
    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var tapDescription: CATapDescription?
    private var aggregateDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var resolvedGraph: ResolvedProcessGraph = ResolvedProcessGraph(processes: [])

    // HAL property listeners
    private var processListListenerBlock: AudioObjectPropertyListenerBlock?
    private var serviceRestartListenerBlock: AudioObjectPropertyListenerBlock?
    private var tapFormatListenerBlock: AudioObjectPropertyListenerBlock?

    // Real-time ring buffer & streaming state
    private var ringBuffer: OpaquePointer?
    private var streamASBD = AudioStreamBasicDescription()
    private var drainTimer: DispatchSourceTimer?

    // Recording file writer state (accessed only on `drainQueue`)
    private var audioFile: AVAudioFile?
    private var recordingURL: URL?
    private var recordingStartTime: Date?
    private var converter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?
    private var fileProcessingFormat: AVAudioFormat?

    // Signal health & metering state (accessed only on `drainQueue`)
    private var metrics = CaptureMetrics()
    private var waveformBuckets: [Float] = Array(repeating: 0, count: 64)
    private var activeSilenceSeconds: TimeInterval = 0
    private var lastDrainDate: Date = Date()
    private var lastUIEmitDate: Date = .distantPast
    private var scratchReadBuffer: [Float] = []

    public init(recordingsDirectory: URL? = nil) {
        if let dir = recordingsDirectory {
            self.recordingsDirectory = dir
        } else {
            let music = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser
            self.recordingsDirectory = music.appendingPathComponent("WindowTap", isDirectory: true)
        }
    }

    deinit {
        stopSync()
    }

    // MARK: - Public Controls

    public var currentRecordingsDirectory: URL {
        recordingsDirectory
    }

    public func start(
        target: CaptureTarget,
        mode: CaptureMode,
        outputFormat: CaptureOutputFormat = .m4a,
        muteSourceLocally: Bool = false,
        customOutputURL: URL? = nil
    ) {
        controlQueue.async { [weak self] in
            self?.startSync(
                target: target,
                mode: mode,
                outputFormat: outputFormat,
                muteSourceLocally: muteSourceLocally,
                customOutputURL: customOutputURL
            )
        }
    }

    public func stop(completion: (@Sendable () -> Void)? = nil) {
        controlQueue.async { [weak self] in
            self?.stopSync()
            completion?()
        }
    }

    public func setMuteSourceLocally(_ muted: Bool) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.userMuteSourceLocally = muted
            self.applyEffectiveMuteBehaviorSync()
        }
    }

    /// Temporary HAL-level mute override driven by `AntiDAFShield` without overwriting the user's toggle.
    public func setShieldMuteOverride(_ muted: Bool) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            guard self.shieldMuteOverride != muted else { return }
            self.shieldMuteOverride = muted
            self.applyEffectiveMuteBehaviorSync()
        }
    }

    public func setLowLatencyMode(_ enabled: Bool) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.lowLatencyMode = enabled
            if self.aggregateDeviceID != AudioDeviceID(kAudioObjectUnknown) {
                let applied = self.configureLowLatencyBufferSizeSync(
                    deviceID: self.aggregateDeviceID,
                    desiredFrames: enabled ? 128 : 512
                )
                let rate = self.streamASBD.mSampleRate > 0 ? self.streamASBD.mSampleRate : 48_000
                let latMs = (Double(applied) / rate) * 1000.0
                self.drainQueue.async {
                    self.metrics.bufferFrames = applied
                    self.metrics.estimatedLatencyMs = latMs
                }
            }
        }
    }

    private func applyEffectiveMuteBehaviorSync() {
        let effectiveMuted = userMuteSourceLocally || shieldMuteOverride
        guard tapID != AudioObjectID(kAudioObjectUnknown), let desc = tapDescription else {
            return
        }
        desc.muteBehavior = effectiveMuted ? .mutedWhenTapped : .unmuted
        do {
            try CoreAudioHAL.updateTapDescription(tapID: tapID, description: desc)
            logger.info("Updated tap mute behavior to \(effectiveMuted ? "mutedWhenTapped" : "unmuted")")
        } catch {
            logger.error("Failed to update tap mute behavior: \(error.localizedDescription)")
        }
    }

    // MARK: - Lifecycle Implementation (on `controlQueue`)

    private func startSync(
        target: CaptureTarget,
        mode: CaptureMode,
        outputFormat: CaptureOutputFormat,
        muteSourceLocally: Bool,
        customOutputURL: URL?
    ) {
        teardownHALAndDrainSync(finalizeRecording: false)

        self.currentTarget = target
        self.currentMode = mode
        self.outputFormat = outputFormat
        self.userMuteSourceLocally = muteSourceLocally
        self.shieldMuteOverride = false
        self.customOutputURL = customOutputURL

        let graph = ProcessGraphResolver.resolveGraph(for: target)
        self.resolvedGraph = graph
        emitResolvedGraph(graph)

        installSystemListenersSync()

        // If the target app hasn't opened a Core Audio client yet, arm the engine and wait
        // seamlessly until `kAudioHardwarePropertyProcessObjectList` reports the first matching client.
        if !graph.isGlobalSystemTap && graph.objectIDs.isEmpty {
            logger.info("Target '\(target.title)' has 0 active Core Audio processes; arming watcher.")
            transitionState(.armedWaitingForProcess)
            var m = CaptureMetrics()
            m.signalHealth = .armedWaitingForAudioClient
            emitMetrics(m)
            return
        }

        do {
            try buildAndStartTapPipelineSync(target: target, graph: graph, mode: mode)
        } catch {
            logger.error("Failed to start audio capture: \(error.localizedDescription)")
            teardownHALAndDrainSync(finalizeRecording: false)
            removeSystemListenersSync()
            transitionState(.failed(error.localizedDescription))
        }
    }

    private func stopSync() {
        removeSystemListenersSync()
        teardownHALAndDrainSync(finalizeRecording: true)
        currentTarget = nil
        transitionState(.idle)
        var idleMetrics = CaptureMetrics()
        idleMetrics.signalHealth = .idle
        emitMetrics(idleMetrics)
    }

    private func buildAndStartTapPipelineSync(
        target: CaptureTarget,
        graph: ResolvedProcessGraph,
        mode: CaptureMode
    ) throws {
        // 1. Build CATapDescription
        let desc: CATapDescription
        if graph.isGlobalSystemTap {
            let excludes = graph.excludedSelfObjectID.map { [$0] } ?? []
            desc = CATapDescription(stereoGlobalTapButExcludeProcesses: excludes)
        } else {
            desc = CATapDescription(stereoMixdownOfProcesses: graph.objectIDs)
        }
        desc.name = "WindowTap - \(target.title)"
        desc.isPrivate = true
        desc.muteBehavior = (userMuteSourceLocally || shieldMuteOverride) ? .mutedWhenTapped : .unmuted

        // 2. Create Process Tap in Core Audio HAL
        var createdTapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(desc, &createdTapID)
        guard tapStatus == noErr, createdTapID != AudioObjectID(kAudioObjectUnknown) else {
            throw CoreAudioHALError.osStatus(tapStatus, context: "AudioHardwareCreateProcessTap")
        }
        self.tapID = createdTapID
        self.tapDescription = desc

        // 3. Create Private Tap-Only Aggregate Device (no hardware subdevices, no device switching!)
        let aggregateUID = "com.rjro.windowtap.agg.\(UUID().uuidString)"
        let aggregateDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "WindowTap Private Aggregate",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: desc.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            ],
        ]

        var createdAggID = AudioDeviceID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggregateDesc as CFDictionary, &createdAggID)
        guard aggStatus == noErr, createdAggID != AudioDeviceID(kAudioObjectUnknown) else {
            throw CoreAudioHALError.osStatus(aggStatus, context: "AudioHardwareCreateAggregateDevice")
        }
        self.aggregateDeviceID = createdAggID

        // 3b. Tune HAL IO buffer size to ultra-low latency (128 frames ≈ 2.67 ms @ 48 kHz)
        let appliedBufferFrames = configureLowLatencyBufferSizeSync(
            deviceID: createdAggID,
            desiredFrames: lowLatencyMode ? 128 : 512
        )

        // 4. Inspect exact stream format of the aggregate device's tap input stream
        let asbd: AudioStreamBasicDescription
        if let devFmt = try? CoreAudioHAL.getDeviceInputFormat(deviceID: createdAggID), devFmt.mSampleRate > 0 {
            asbd = devFmt
        } else {
            asbd = try CoreAudioHAL.getTapFormat(tapID: createdTapID)
        }
        self.streamASBD = asbd

        let channels = max(UInt32(1), asbd.mChannelsPerFrame)
        let sampleRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 48_000
        let safetyFrames = (try? CoreAudioHAL.getProperty(
            objectID: createdAggID,
            selector: kAudioDevicePropertySafetyOffset,
            scope: kAudioObjectPropertyScopeInput,
            as: UInt32.self
        )) ?? 0
        let deviceLatencyFrames = (try? CoreAudioHAL.getProperty(
            objectID: createdAggID,
            selector: kAudioDevicePropertyLatency,
            scope: kAudioObjectPropertyScopeInput,
            as: UInt32.self
        )) ?? 0
        let totalLatencyMs = (Double(appliedBufferFrames + safetyFrames + deviceLatencyFrames) / sampleRate) * 1000.0
        logger.info("Tap active: \(sampleRate) Hz, \(channels) ch, buf=\(appliedBufferFrames)f (~\(String(format: "%.1f", totalLatencyMs)) ms)")

        // 5. Allocate wait-free C11 SPSC ring buffer (~2 seconds of interleaved Float32 samples)
        let minSamples = Int(sampleRate) * Int(channels) * 2
        guard let rb = ca_ring_buffer_create(minSamples) else {
            throw CoreAudioHALError.invalidData("Failed to allocate lock-free audio ring buffer")
        }
        self.ringBuffer = rb

        // 6. Prepare file writer (if recording) and reset metrics on drainQueue
        let preparedURL: URL?
        if mode == .recordToFile {
            preparedURL = try prepareRecordingFileSync(target: target, format: outputFormat, customURL: customOutputURL)
        } else {
            preparedURL = nil
        }

        drainQueue.sync {
            self.metrics = CaptureMetrics()
            self.metrics.sampleRate = sampleRate
            self.metrics.channelCount = channels
            self.metrics.bufferFrames = appliedBufferFrames
            self.metrics.estimatedLatencyMs = totalLatencyMs
            self.metrics.signalHealth = .waitingForAudio
            self.waveformBuckets = Array(repeating: 0, count: 64)
            self.activeSilenceSeconds = 0
            self.lastDrainDate = Date()
            self.lastUIEmitDate = .distantPast
            self.recordingStartTime = Date()
            self.recordingURL = preparedURL
            self.configureConverterOnDrainQueue(sourceASBD: asbd)
        }

        // 7. Install tap format change listener
        installTapFormatListenerSync(tapID: createdTapID)

        // 8. Install wait-free real-time Core Audio IOProc callback
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let expectedChannels = Int(channels)
        let ringPtr = rb

        var procID: AudioDeviceIOProcID?
        let ioProcStatus = AudioDeviceCreateIOProcIDWithBlock(
            &procID,
            createdAggID,
            ioQueue
        ) { _, inInputData, _, _, _ in
            Self.processRealTimeInputBuffers(
                inputData: inInputData,
                ringBuffer: ringPtr,
                isNonInterleaved: isNonInterleaved,
                expectedChannels: expectedChannels
            )
        }
        guard ioProcStatus == noErr, let createdProcID = procID else {
            throw CoreAudioHALError.osStatus(ioProcStatus, context: "AudioDeviceCreateIOProcIDWithBlock")
        }
        self.ioProcID = createdProcID

        // 9. Start IO on the private Aggregate Device
        let startStatus = AudioDeviceStart(createdAggID, createdProcID)
        guard startStatus == noErr else {
            throw CoreAudioHALError.osStatus(startStatus, context: "AudioDeviceStart")
        }

        // 10. Start 30 Hz background drain / meter / disk writer timer
        startDrainTimerSync(channels: Int(channels), sampleRate: sampleRate)
        transitionState(.running(mode))
    }

    // MARK: - Real-Time Audio Thread (WAIT-FREE, ZERO ALLOCATIONS)

    private static func processRealTimeInputBuffers(
        inputData: UnsafePointer<AudioBufferList>,
        ringBuffer: OpaquePointer,
        isNonInterleaved: Bool,
        expectedChannels: Int
    ) {
        let bufferList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        guard !bufferList.isEmpty else { return }

        if !isNonInterleaved || bufferList.count == 1 {
            let buf = bufferList[0]
            guard let mData = buf.mData, buf.mDataByteSize > 0 else { return }
            let sampleCount = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            let floatPtr = mData.assumingMemoryBound(to: Float.self)
            _ = ca_ring_buffer_write(ringBuffer, floatPtr, sampleCount)
        } else {
            // Convert non-interleaved planar Float32 buffers into interleaved Float32 samples
            // using stack-allocated fixed chunking (zero heap allocations!).
            let channels = min(bufferList.count, max(1, expectedChannels))
            guard let firstData = bufferList[0].mData else { return }
            let frameCount = Int(bufferList[0].mDataByteSize) / MemoryLayout<Float>.size
            guard frameCount > 0 else { return }

            if channels == 2, let secondData = bufferList[1].mData {
                let left = firstData.assumingMemoryBound(to: Float.self)
                let right = secondData.assumingMemoryBound(to: Float.self)
                var interleaved = (
                    Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0),
                    Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0),
                    Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0),
                    Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0),
                    Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0),
                    Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0),
                    Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0),
                    Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0)
                ) // 64 floats = 32 stereo frames on stack
                withUnsafeMutableBytes(of: &interleaved) { rawBuf in
                    let dst = rawBuf.bindMemory(to: Float.self).baseAddress!
                    var offset = 0
                    while offset < frameCount {
                        let chunk = min(32, frameCount - offset)
                        for i in 0..<chunk {
                            dst[i * 2] = left[offset + i]
                            dst[i * 2 + 1] = right[offset + i]
                        }
                        _ = ca_ring_buffer_write(ringBuffer, dst, chunk * 2)
                        offset += chunk
                    }
                }
            } else {
                // Mono or >2ch fallback: push channel 0
                let ch0 = firstData.assumingMemoryBound(to: Float.self)
                _ = ca_ring_buffer_write(ringBuffer, ch0, frameCount)
            }
        }
    }

    /// Requests a tight HAL IO buffer frame size (e.g. 128 frames = 2.67 ms at 48 kHz),
    /// clamped safely to the aggregate device's advertised `kAudioDevicePropertyBufferFrameSizeRange`.
    private func configureLowLatencyBufferSizeSync(deviceID: AudioDeviceID, desiredFrames: UInt32) -> UInt32 {
        var target = desiredFrames
        if let range = try? CoreAudioHAL.getProperty(
            objectID: deviceID,
            selector: kAudioDevicePropertyBufferFrameSizeRange,
            as: AudioValueRange.self
        ) {
            let minF = UInt32(max(32.0, range.mMinimum))
            let maxF = UInt32(max(Double(minF), range.mMaximum))
            target = min(maxF, max(minF, desiredFrames))
        }
        var addr = CoreAudioHAL.makeAddress(kAudioDevicePropertyBufferFrameSize)
        var mutableTarget = target
        _ = AudioObjectSetPropertyData(
            deviceID,
            &addr,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &mutableTarget
        )
        let actual = (try? CoreAudioHAL.getProperty(
            objectID: deviceID,
            selector: kAudioDevicePropertyBufferFrameSize,
            as: UInt32.self
        )) ?? target
        return actual
    }

    // MARK: - Background Drain, Metering, & File Writing (`drainQueue`)

    private func startDrainTimerSync(channels: Int, sampleRate: Double) {
        let timer = DispatchSource.makeTimerSource(queue: drainQueue)
        // 100 Hz (10 ms) drain gives ultra-tight latency & 10 ms resolution for Anti-DAF lag correlation;
        // UI meter updates are throttled smoothly to 30 Hz below.
        timer.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            self?.drainRingBufferOnDrainQueue(channels: channels, sampleRate: sampleRate)
        }
        self.drainTimer = timer
        timer.resume()
    }

    private func drainRingBufferOnDrainQueue(channels: Int, sampleRate: Double) {
        guard let rb = self.ringBuffer else { return }

        let now = Date()
        lastDrainDate = now

        let available = ca_ring_buffer_available_read(rb)
        let alignedSamples = (available / max(1, channels)) * max(1, channels)

        var peakL: Float = 0
        var peakR: Float = 0
        var rmsL: Float = 0
        var rmsR: Float = 0

        if alignedSamples > 0 {
            if scratchReadBuffer.count < alignedSamples {
                scratchReadBuffer = Array(repeating: 0, count: alignedSamples)
            }
            let readCount = scratchReadBuffer.withUnsafeMutableBufferPointer { ptr in
                ca_ring_buffer_read(rb, ptr.baseAddress!, alignedSamples)
            }
            let frames = readCount / max(1, channels)

            if frames > 0 {
                // Compute stereo peak & RMS
                var sumSqL: Float = 0
                var sumSqR: Float = 0
                if channels >= 2 {
                    for f in 0..<frames {
                        let l: Float = scratchReadBuffer[f * channels]
                        let r: Float = scratchReadBuffer[f * channels + 1]
                        let absL: Float = abs(l)
                        let absR: Float = abs(r)
                        if absL > peakL { peakL = absL }
                        if absR > peakR { peakR = absR }
                        sumSqL += l * l
                        sumSqR += r * r
                    }
                    rmsL = sqrtf(sumSqL / Float(frames))
                    rmsR = sqrtf(sumSqR / Float(frames))
                } else {
                    for f in 0..<frames {
                        let s: Float = scratchReadBuffer[f]
                        let absS: Float = abs(s)
                        if absS > peakL { peakL = absS }
                        sumSqL += s * s
                    }
                    peakR = peakL
                    rmsL = sqrtf(sumSqL / Float(frames))
                    rmsR = rmsL
                }

                // Write converted PCM to recording file if recording
                writeSamplesToFileOnDrainQueue(
                    interleavedSamples: scratchReadBuffer,
                    frameCount: frames,
                    channels: channels,
                    sampleRate: sampleRate
                )

                metrics.capturedFrames += UInt64(frames)
            }
        }

        let maxPeak = max(peakL, peakR)
        let combinedRMS = max(rmsL, rmsR)
        onEnvelopeSample?(combinedRMS)

        metrics.peakLinear = maxPeak
        metrics.leftPeakDB = CaptureMetrics.linearToDB(peakL)
        metrics.rightPeakDB = CaptureMetrics.linearToDB(peakR)
        metrics.leftRMSDB = CaptureMetrics.linearToDB(rmsL)
        metrics.rightRMSDB = CaptureMetrics.linearToDB(rmsR)
        metrics.droppedSamples = ca_ring_buffer_dropped_samples(rb)
        if let start = recordingStartTime {
            metrics.elapsedSeconds = now.timeIntervalSince(start)
        }

        // Throttle UI waveform & meter publishing to ~30 Hz (every 33 ms)
        guard now.timeIntervalSince(lastUIEmitDate) >= 0.032 else { return }
        lastUIEmitDate = now

        // Scrolling waveform bar (normalized 0...1 from dBFS)
        let combinedDB = max(metrics.leftRMSDB, metrics.rightRMSDB)
        let normalizedBar = max(0.0, min(1.0, (combinedDB + 56.0) / 56.0))
        waveformBuckets.removeFirst()
        waveformBuckets.append(maxPeak > 1e-6 ? max(0.04, normalizedBar) : 0.0)
        metrics.waveformHistory = waveformBuckets

        // Signal health heuristic: detect macOS silent-zero TCC denial
        if maxPeak > 1e-5 {
            activeSilenceSeconds = 0
            metrics.signalHealth = .receivingSignal
        } else {
            let targetIsPlaying = isAnyTargetProcessOutputtingAudio()
            if targetIsPlaying {
                activeSilenceSeconds += 0.033
                if activeSilenceSeconds >= 2.2 {
                    metrics.signalHealth = .suspectedPermissionDenied
                } else if metrics.signalHealth != .receivingSignal {
                    metrics.signalHealth = .waitingForAudio
                }
            } else {
                activeSilenceSeconds = 0
                if metrics.signalHealth != .receivingSignal {
                    metrics.signalHealth = .waitingForAudio
                }
            }
        }

        emitMetrics(metrics)
    }

    private func isAnyTargetProcessOutputtingAudio() -> Bool {
        let graph = self.resolvedGraph
        if graph.isGlobalSystemTap {
            return CoreAudioHAL.allProcessObjectIDs().contains { objID in
                if objID == graph.excludedSelfObjectID { return false }
                let out = (try? CoreAudioHAL.getProperty(
                    objectID: objID,
                    selector: kAudioProcessPropertyIsRunningOutput,
                    as: UInt32.self
                )) ?? 0
                return out != 0
            }
        }
        return graph.objectIDs.contains { objID in
            let out = (try? CoreAudioHAL.getProperty(
                objectID: objID,
                selector: kAudioProcessPropertyIsRunningOutput,
                as: UInt32.self
            )) ?? 0
            return out != 0
        }
    }

    // MARK: - Audio File Writer & Format Conversion

    private func prepareRecordingFileSync(
        target: CaptureTarget,
        format: CaptureOutputFormat,
        customURL: URL?
    ) throws -> URL {
        let targetURL: URL
        if let customURL {
            try FileManager.default.createDirectory(
                at: customURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if FileManager.default.fileExists(atPath: customURL.path) {
                try FileManager.default.removeItem(at: customURL)
            }
            targetURL = customURL
        } else {
            try FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
            let stamp = formatter.string(from: Date())
            let filename = "\(stamp)_\(target.filenameStem).\(format.rawValue)"
            targetURL = recordingsDirectory.appendingPathComponent(filename)
        }

        let targetSampleRate: Double = 48_000
        let targetChannels: AVAudioChannelCount = 2

        let settings: [String: Any]
        switch format {
        case .m4a:
            settings = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: targetSampleRate,
                AVNumberOfChannelsKey: targetChannels,
                AVEncoderBitRateKey: 256_000,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            ]
        case .wav:
            settings = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: targetSampleRate,
                AVNumberOfChannelsKey: targetChannels,
                AVLinearPCMBitDepthKey: 24,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
        case .caf:
            settings = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: targetSampleRate,
                AVNumberOfChannelsKey: targetChannels,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false,
            ]
        }

        let file = try AVAudioFile(
            forWriting: targetURL,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )

        drainQueue.sync {
            self.audioFile = file
            self.fileProcessingFormat = file.processingFormat
        }
        return targetURL
    }

    private func configureConverterOnDrainQueue(sourceASBD: AudioStreamBasicDescription) {
        let rate = sourceASBD.mSampleRate > 0 ? sourceASBD.mSampleRate : 48_000
        let ch = max(AVAudioChannelCount(1), sourceASBD.mChannelsPerFrame)
        guard let inFmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: rate,
            channels: ch,
            interleaved: true
        ) else {
            converter = nil
            converterInputFormat = nil
            return
        }
        converterInputFormat = inFmt
        if let outFmt = fileProcessingFormat {
            converter = AVAudioConverter(from: inFmt, to: outFmt)
        } else {
            converter = nil
        }
    }

    private func writeSamplesToFileOnDrainQueue(
        interleavedSamples: [Float],
        frameCount: Int,
        channels: Int,
        sampleRate: Double
    ) {
        guard let audioFile, let inFmt = converterInputFormat, let outFmt = fileProcessingFormat else {
            return
        }
        guard frameCount > 0 else { return }

        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: AVAudioFrameCount(frameCount)) else {
            return
        }
        inBuffer.frameLength = AVAudioFrameCount(frameCount)
        if let dst = inBuffer.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self) {
            interleavedSamples.withUnsafeBufferPointer { src in
                dst.update(from: src.baseAddress!, count: frameCount * channels)
            }
        }

        let ratio = outFmt.sampleRate / max(1.0, sampleRate)
        let outCapacity = max(AVAudioFrameCount(frameCount), AVAudioFrameCount(ceil(Double(frameCount) * ratio)) + 64)
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: outCapacity) else {
            return
        }

        guard let converter else { return }
        final class OneShotBufferBox: @unchecked Sendable {
            var buffer: AVAudioPCMBuffer?
            init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
        }
        let box = OneShotBufferBox(inBuffer)
        var conversionError: NSError?
        let status = converter.convert(to: outBuffer, error: &conversionError) { _, outStatus in
            guard let buf = box.buffer else {
                outStatus.pointee = .noDataNow
                return nil
            }
            box.buffer = nil
            outStatus.pointee = .haveData
            return buf
        }

        if status != .error && outBuffer.frameLength > 0 {
            do {
                try audioFile.write(from: outBuffer)
            } catch {
                logger.error("AVAudioFile write failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Dynamic Re-Tapping & System Recovery Listeners

    private func installSystemListenersSync() {
        removeSystemListenersSync()

        var procAddr = CoreAudioHAL.makeAddress(kAudioHardwarePropertyProcessObjectList)
        let procBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let strongSelf = self else { return }
            strongSelf.controlQueue.async {
                strongSelf.handleProcessListChangedSync()
            }
        }
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &procAddr,
            controlQueue,
            procBlock
        ) == noErr {
            processListListenerBlock = procBlock
        }

        var restartAddr = CoreAudioHAL.makeAddress(kAudioHardwarePropertyServiceRestarted)
        let restartBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let strongSelf = self else { return }
            strongSelf.controlQueue.async {
                strongSelf.handleCoreAudioServiceRestartedSync()
            }
        }
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &restartAddr,
            controlQueue,
            restartBlock
        ) == noErr {
            serviceRestartListenerBlock = restartBlock
        }
    }

    private func installTapFormatListenerSync(tapID: AudioObjectID) {
        var fmtAddr = CoreAudioHAL.makeAddress(kAudioTapPropertyFormat)
        let fmtBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let strongSelf = self else { return }
            strongSelf.controlQueue.async {
                strongSelf.handleTapFormatChangedSync()
            }
        }
        if AudioObjectAddPropertyListenerBlock(tapID, &fmtAddr, controlQueue, fmtBlock) == noErr {
            tapFormatListenerBlock = fmtBlock
        }
    }

    private func removeSystemListenersSync() {
        if let procBlock = processListListenerBlock {
            var addr = CoreAudioHAL.makeAddress(kAudioHardwarePropertyProcessObjectList)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, controlQueue, procBlock)
            processListListenerBlock = nil
        }
        if let restartBlock = serviceRestartListenerBlock {
            var addr = CoreAudioHAL.makeAddress(kAudioHardwarePropertyServiceRestarted)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, controlQueue, restartBlock)
            serviceRestartListenerBlock = nil
        }
    }

    private func handleProcessListChangedSync() {
        guard let target = currentTarget, state.isActive else { return }
        let updatedGraph = ProcessGraphResolver.resolveGraph(for: target)

        // Case 1: We were armed & waiting for the target app to spawn its first Core Audio client!
        if state == .armedWaitingForProcess {
            guard updatedGraph.isGlobalSystemTap || !updatedGraph.objectIDs.isEmpty else { return }
            logger.info("Armed target '\(target.title)' appeared in Core Audio (\(updatedGraph.objectIDs.count) processes); starting tap!")
            self.resolvedGraph = updatedGraph
            emitResolvedGraph(updatedGraph)
            do {
                try buildAndStartTapPipelineSync(target: target, graph: updatedGraph, mode: currentMode)
            } catch {
                logger.error("Deferred tap start failed: \(error.localizedDescription)")
                transitionState(.failed(error.localizedDescription))
            }
            return
        }

        // Case 2: Already running — dynamically add newly spawned helper processes (Chrome/WebKit/Electron) in-place!
        let oldSet = Set(resolvedGraph.objectIDs)
        let newSet = Set(updatedGraph.objectIDs)
        guard oldSet != newSet else { return }

        self.resolvedGraph = updatedGraph
        emitResolvedGraph(updatedGraph)

        guard !updatedGraph.isGlobalSystemTap,
              !updatedGraph.objectIDs.isEmpty,
              tapID != AudioObjectID(kAudioObjectUnknown),
              let desc = tapDescription else {
            return
        }

        desc.processes = updatedGraph.objectIDs
        do {
            try CoreAudioHAL.updateTapDescription(tapID: tapID, description: desc)
            logger.info("Live-updated process tap with \(updatedGraph.objectIDs.count) process object(s)")
        } catch {
            logger.error("Failed live-updating tap description: \(error.localizedDescription)")
        }
    }

    private func handleTapFormatChangedSync() {
        guard tapID != AudioObjectID(kAudioObjectUnknown) else { return }
        let newASBD: AudioStreamBasicDescription
        if aggregateDeviceID != AudioDeviceID(kAudioObjectUnknown),
           let devFmt = try? CoreAudioHAL.getDeviceInputFormat(deviceID: aggregateDeviceID),
           devFmt.mSampleRate > 0 {
            newASBD = devFmt
        } else if let tapFmt = try? CoreAudioHAL.getTapFormat(tapID: tapID), tapFmt.mSampleRate > 0 {
            newASBD = tapFmt
        } else {
            return
        }

        if newASBD.mSampleRate != streamASBD.mSampleRate || newASBD.mChannelsPerFrame != streamASBD.mChannelsPerFrame {
            logger.info("Tap format changed to \(newASBD.mSampleRate) Hz / \(newASBD.mChannelsPerFrame) ch — updating converter")
            streamASBD = newASBD
            drainQueue.async { [weak self] in
                self?.metrics.sampleRate = newASBD.mSampleRate
                self?.metrics.channelCount = newASBD.mChannelsPerFrame
                self?.configureConverterOnDrainQueue(sourceASBD: newASBD)
            }
        }
    }

    private func handleCoreAudioServiceRestartedSync() {
        guard let target = currentTarget, state.isActive else { return }
        logger.warning("Core Audio daemon restarted; attempting seamless tap recovery")
        let mode = currentMode
        let format = outputFormat
        let muted = userMuteSourceLocally
        let custom = customOutputURL
        startSync(target: target, mode: mode, outputFormat: format, muteSourceLocally: muted, customOutputURL: custom)
    }

    // MARK: - Teardown

    private func teardownHALAndDrainSync(finalizeRecording: Bool) {
        if let timer = drainTimer {
            timer.cancel()
            drainTimer = nil
        }

        if aggregateDeviceID != AudioDeviceID(kAudioObjectUnknown), let procID = ioProcID {
            AudioDeviceStop(aggregateDeviceID, procID)
            AudioDeviceDestroyIOProcID(aggregateDeviceID, procID)
            ioProcID = nil
        }

        if tapID != AudioObjectID(kAudioObjectUnknown), let fmtBlock = tapFormatListenerBlock {
            var addr = CoreAudioHAL.makeAddress(kAudioTapPropertyFormat)
            AudioObjectRemovePropertyListenerBlock(tapID, &addr, controlQueue, fmtBlock)
            tapFormatListenerBlock = nil
        }

        if aggregateDeviceID != AudioDeviceID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = AudioDeviceID(kAudioObjectUnknown)
        }

        if tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        tapDescription = nil

        // Drain any trailing frames and close the AVAudioFile cleanly
        let targetTitle = currentTarget?.title ?? "Capture"
        let fmt = outputFormat
        var saved: SavedRecording?

        drainQueue.sync {
            if self.ringBuffer != nil {
                let ch = max(1, Int(self.streamASBD.mChannelsPerFrame))
                let sr = self.streamASBD.mSampleRate > 0 ? self.streamASBD.mSampleRate : 48_000
                self.drainRingBufferOnDrainQueue(channels: ch, sampleRate: sr)
            }

            let url = self.recordingURL
            let duration = self.recordingStartTime.map { Date().timeIntervalSince($0) } ?? 0
            self.audioFile = nil
            self.converter = nil
            self.converterInputFormat = nil
            self.fileProcessingFormat = nil
            self.recordingURL = nil
            self.recordingStartTime = nil

            if finalizeRecording, let url, FileManager.default.fileExists(atPath: url.path) {
                let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
                let bytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                if bytes > 0 {
                    saved = SavedRecording(
                        url: url,
                        targetTitle: targetTitle,
                        format: fmt,
                        createdAt: Date(),
                        duration: duration,
                        fileSizeBytes: bytes
                    )
                }
            }
        }

        if let rb = ringBuffer {
            ca_ring_buffer_destroy(rb)
            ringBuffer = nil
        }

        if let saved {
            emitRecordingSaved(saved)
        }
    }

    // MARK: - Event Dispatch

    private func transitionState(_ newState: CaptureState) {
        self.state = newState
        let cb = onStateChanged
        DispatchQueue.main.async {
            cb?(newState)
        }
    }

    private func emitMetrics(_ snapshot: CaptureMetrics) {
        let cb = onMetricsUpdated
        DispatchQueue.main.async {
            cb?(snapshot)
        }
    }

    private func emitResolvedGraph(_ graph: ResolvedProcessGraph) {
        let cb = onResolvedGraphUpdated
        DispatchQueue.main.async {
            cb?(graph)
        }
    }

    private func emitRecordingSaved(_ recording: SavedRecording) {
        let cb = onRecordingSaved
        DispatchQueue.main.async {
            cb?(recording)
        }
    }
}
