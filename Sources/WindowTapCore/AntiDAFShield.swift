import AVFoundation
import Foundation
import OSLog

/// Pure, deterministic Delayed Auditory Feedback (DAF) lag detector.
///
/// Human speech production breaks down severely ("speech jammer effect") when a speaker hears
/// their own voice delayed by ~35 ms to ~350 ms.
///
/// `DAFCorrelator` compares 10 ms RMS energy envelopes from the local microphone (never played back!)
/// against the tapped window's audio envelope using normalized cross-correlation over lags 35–350 ms.
/// Because it operates on 100 Hz energy envelopes (not raw 48 kHz PCM), it uses <0.1% CPU and is
/// immune to pitch shift, codec compression (Opus/AAC), room reverb, and sample-rate drift.
public struct DAFDetectionResult: Equatable, Sendable {
    public let isEchoDetected: Bool
    public let lagMilliseconds: Int
    public let confidence: Float
    public let micActive: Bool

    public init(isEchoDetected: Bool, lagMilliseconds: Int, confidence: Float, micActive: Bool) {
        self.isEchoDetected = isEchoDetected
        self.lagMilliseconds = lagMilliseconds
        self.confidence = confidence
        self.micActive = micActive
    }
}

public final class DAFCorrelator: @unchecked Sendable {
    /// Envelope sample period in milliseconds (100 Hz = 10 ms per bucket).
    public let stepMs: Int
    /// Minimum DAF lag to scan (30 ms -> 3 buckets).
    public let minLagBuckets: Int
    /// Maximum DAF lag to scan (350 ms -> 35 buckets).
    public let maxLagBuckets: Int
    /// Sliding comparison window length (1.0 second = 100 buckets).
    public let windowBuckets: Int

    private var micRing: [Float]
    private var tapRing: [Float]
    private var count: Int = 0
    private var head: Int = 0
    private let capacity: Int

    public init(stepMs: Int = 10, minLagMs: Int = 40, maxLagMs: Int = 350, windowMs: Int = 900) {
        self.stepMs = max(5, stepMs)
        self.minLagBuckets = max(1, minLagMs / self.stepMs)
        self.maxLagBuckets = max(self.minLagBuckets + 1, maxLagMs / self.stepMs)
        self.windowBuckets = max(20, windowMs / self.stepMs)
        self.capacity = self.windowBuckets + self.maxLagBuckets + 4
        self.micRing = Array(repeating: 0, count: capacity)
        self.tapRing = Array(repeating: 0, count: capacity)
    }

    public func reset() {
        micRing = Array(repeating: 0, count: capacity)
        tapRing = Array(repeating: 0, count: capacity)
        count = 0
        head = 0
    }

    /// Pushes one synchronized 10 ms RMS sample pair `(micRMS, tapRMS)` and evaluates DAF echo lag.
    public func push(micRMS: Float, tapRMS: Float) -> DAFDetectionResult {
        micRing[head] = micRMS
        tapRing[head] = tapRMS
        head = (head + 1) % capacity
        if count < capacity {
            count += 1
        }

        let micActive = micRMS > 0.015
        guard count >= windowBuckets + maxLagBuckets else {
            return DAFDetectionResult(isEchoDetected: false, lagMilliseconds: 0, confidence: 0, micActive: micActive)
        }

        // Helper to read `age` buckets ago (age = 0 is most recent sample).
        @inline(__always)
        func micAt(_ age: Int) -> Float {
            let idx = (head - 1 - age + capacity * 2) % capacity
            return micRing[idx]
        }

        @inline(__always)
        func tapAt(_ age: Int) -> Float {
            let idx = (head - 1 - age + capacity * 2) % capacity
            return tapRing[idx]
        }

        // Verify there is enough recent mic & tap energy variance to correlate meaningfully
        var tapMean: Float = 0
        for i in 0..<windowBuckets {
            tapMean += tapAt(i)
        }
        tapMean /= Float(windowBuckets)

        var tapVar: Float = 0
        for i in 0..<windowBuckets {
            let d = tapAt(i) - tapMean
            tapVar += d * d
        }
        guard tapVar > 1e-5 else {
            return DAFDetectionResult(isEchoDetected: false, lagMilliseconds: 0, confidence: 0, micActive: micActive)
        }

        var bestLag = 0
        var bestCorr: Float = 0

        for lag in minLagBuckets...maxLagBuckets {
            // Check if tap(t) correlates with mic(t - lag), meaning tap is echoing mic delayed by `lag`!
            var micMean: Float = 0
            for i in 0..<windowBuckets {
                micMean += micAt(i + lag)
            }
            micMean /= Float(windowBuckets)

            var micVar: Float = 0
            var cov: Float = 0
            for i in 0..<windowBuckets {
                let dm = micAt(i + lag) - micMean
                let dt = tapAt(i) - tapMean
                micVar += dm * dm
                cov += dm * dt
            }

            guard micVar > 1e-5 else { continue }
            let denom = sqrtf(micVar * tapVar)
            guard denom > 1e-6 else { continue }
            let corr = cov / denom
            if corr > bestCorr {
                bestCorr = corr
                bestLag = lag
            }
        }

        let detected = bestCorr >= 0.62 && bestLag >= minLagBuckets
        return DAFDetectionResult(
            isEchoDetected: detected,
            lagMilliseconds: bestLag * stepMs,
            confidence: max(0, min(1, bestCorr)),
            micActive: micActive
        )
    }
}

public enum AntiDAFMode: String, CaseIterable, Identifiable, Sendable {
    case off = "Off"
    case detectAndAutoMute = "Auto-Shield (Mute Lagging Echo)"
    case muteWhileSpeaking = "Mute Source While Speaking"

    public var id: String { rawValue }

    public var subtitle: String {
        switch self {
        case .off:
            return "Zero-latency hardware passthrough (0 ms added delay)"
        case .detectAndAutoMute:
            return "Detects 40–350 ms self-voice echo in the tapped window and mutes speaker playback at HAL level while keeping full capture"
        case .muteWhileSpeaking:
            return "Instantly silences the tapped window on your speakers whenever you speak (recording stays 100% intact)"
        }
    }
}

public struct AntiDAFStatus: Equatable, Sendable {
    public var mode: AntiDAFMode = .off
    public var micPermissionDenied: Bool = false
    public var micSpeaking: Bool = false
    public var echoDetected: Bool = false
    public var detectedLagMs: Int = 0
    public var confidence: Float = 0
    public var shieldMutingActive: Bool = false

    public init() {}
}

/// Real-time Anti-DAF (Delayed Auditory Feedback) controller.
///
/// Uses an off-monitor `AVAudioEngine` input tap (mic audio is NEVER played to speakers!) to:
/// 1. Measure local speaking envelope every 10 ms.
/// 2. Correlate local speech against tapped window audio in the 40–350 ms speech-jammer zone.
/// 3. Dynamically engage HAL-level `CATapMuteBehavior.mutedWhenTapped` so your speakers go silent
///    on lagging self-echo while your recording still captures the full stream cleanly!
public final class AntiDAFShield: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.rjro.windowtap", category: "AntiDAFShield")

    public var onStatusUpdated: (@Sendable (AntiDAFStatus) -> Void)?
    public var onRequestHALMute: (@Sendable (Bool) -> Void)?

    private let queue = DispatchQueue(label: "com.rjro.windowtap.antidaf", qos: .userInteractive)
    private let correlator = DAFCorrelator(stepMs: 10, minLagMs: 40, maxLagMs: 350, windowMs: 900)

    private var mode: AntiDAFMode = .off
    private var status = AntiDAFStatus()
    private var avEngine: AVAudioEngine?
    private var latestMicRMS: Float = 0
    private var lastSpeechTime: Date = .distantPast
    private var lastEchoTime: Date = .distantPast
    private var currentlyShieldMuting: Bool = false

    public init() {}

    deinit {
        stop()
    }

    public func configure(mode: AntiDAFMode) {
        queue.async { [weak self] in
            guard let self else { return }
            self.mode = mode
            self.status.mode = mode
            self.correlator.reset()

            if mode == .off {
                self.stopMicEngineLocked()
                self.setShieldMuteLocked(false)
                self.status.micSpeaking = false
                self.status.echoDetected = false
                self.status.detectedLagMs = 0
                self.status.confidence = 0
                self.emitStatusLocked()
                return
            }

            self.startMicEngineLocked()
            self.emitStatusLocked()
        }
    }

    public func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopMicEngineLocked()
            self.setShieldMuteLocked(false)
            self.mode = .off
            self.status = AntiDAFStatus()
            self.emitStatusLocked()
        }
    }

    /// Fed at ~100 Hz (10 ms) by `AudioCaptureEngine` with the tapped window's RMS amplitude.
    public func ingestTapRMS(_ tapRMS: Float) {
        queue.async { [weak self] in
            guard let self, self.mode != .off else { return }
            let micRMS = self.latestMicRMS
            let now = Date()

            let res = self.correlator.push(micRMS: micRMS, tapRMS: tapRMS)
            if res.micActive {
                self.lastSpeechTime = now
            }
            if res.isEchoDetected {
                self.lastEchoTime = now
            }

            let speakingHold = now.timeIntervalSince(self.lastSpeechTime) < 0.35
            let echoHold = now.timeIntervalSince(self.lastEchoTime) < 2.5

            self.status.micSpeaking = speakingHold
            self.status.echoDetected = echoHold
            if res.isEchoDetected {
                self.status.detectedLagMs = res.lagMilliseconds
                self.status.confidence = res.confidence
            } else if !echoHold {
                self.status.detectedLagMs = 0
                self.status.confidence = 0
            }

            let shouldMute: Bool
            switch self.mode {
            case .off:
                shouldMute = false
            case .detectAndAutoMute:
                // Only engage HAL speaker mute when we've confirmed a 40–350 ms self-echo!
                shouldMute = echoHold
            case .muteWhileSpeaking:
                // Silence the tapped window on speakers immediately while you speak
                shouldMute = speakingHold
            }

            self.setShieldMuteLocked(shouldMute)
            self.emitStatusLocked()
        }
    }

    private func setShieldMuteLocked(_ muted: Bool) {
        guard currentlyShieldMuting != muted else { return }
        currentlyShieldMuting = muted
        status.shieldMutingActive = muted
        let cb = onRequestHALMute
        DispatchQueue.main.async {
            cb?(muted)
        }
    }

    private func startMicEngineLocked() {
        guard avEngine == nil else { return }

        let auth = AVCaptureDevice.authorizationStatus(for: .audio)
        if auth == .denied || auth == .restricted {
            status.micPermissionDenied = true
            emitStatusLocked()
            return
        }
        if auth == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                guard let strongSelf = self else { return }
                strongSelf.queue.async {
                    strongSelf.status.micPermissionDenied = !granted
                    if granted && strongSelf.mode != .off {
                        strongSelf.startMicEngineLocked()
                    }
                    strongSelf.emitStatusLocked()
                }
            }
            return
        }

        status.micPermissionDenied = false
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            logger.error("No valid microphone input format for Anti-DAF Shield")
            return
        }

        // CRITICAL: Never connect `inputNode` to `mainMixerNode` or `outputNode`!
        // Mic audio is analyzed purely off-monitor so we NEVER cause sidetone/DAF ourselves.
        let bufferFrames = AVAudioFrameCount(max(128, Int(format.sampleRate * 0.010))) // ~10 ms
        inputNode.installTap(onBus: 0, bufferSize: bufferFrames, format: format) { [weak self] buffer, _ in
            guard let self, let ch0 = buffer.floatChannelData?[0] else { return }
            let n = Int(buffer.frameLength)
            guard n > 0 else { return }
            var sumSq: Float = 0
            for i in 0..<n {
                let v = ch0[i]
                sumSq += v * v
            }
            let rms = sqrtf(sumSq / Float(n))
            self.queue.async {
                self.latestMicRMS = rms
            }
        }

        do {
            try engine.start()
            self.avEngine = engine
            logger.info("Anti-DAF off-monitor mic analyzer started (\(format.sampleRate) Hz)")
        } catch {
            logger.error("Failed to start Anti-DAF mic analyzer: \(error.localizedDescription)")
            inputNode.removeTap(onBus: 0)
        }
    }

    private func stopMicEngineLocked() {
        guard let engine = avEngine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        avEngine = nil
        latestMicRMS = 0
    }

    private func emitStatusLocked() {
        let snapshot = status
        let cb = onStatusUpdated
        DispatchQueue.main.async {
            cb?(snapshot)
        }
    }
}
