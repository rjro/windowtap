import AppKit
import AVFoundation
import CoreAudio
import Foundation
import OSLog

/// 100% public-API onboarding permission trigger & self-verifier.
///
/// Why this exists:
/// macOS Core Audio Process Taps (`AudioHardwareCreateProcessTap`) do not provide a public TCC
/// preflight API — and when System Audio Recording permission is denied, `AudioHardwareCreateProcessTap`
/// still returns `noErr` while filling buffers with zeros!
///
/// How `PermissionVerifier` solves this cleanly without private frameworks:
/// 1. Starts a short, gentle sine verification chime on our own process (`AVAudioEngine`).
/// 2. Creates a private Core Audio Process Tap targeting our own process (`getpid()`),
///    which triggers macOS's official System Audio Recording prompt on first run.
/// 3. Measures real peak PCM amplitude delivered through the tap:
///    - Peak > threshold -> Permission is genuinely granted & Core Audio tapping works end-to-end!
///    - Peak == 0 -> Permission is denied (or muted/blocked), so we guide the user with one click to
///      System Settings -> Privacy & Security -> Screen & System Audio Recording.
public final class PermissionVerifier: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.rjro.windowtap", category: "PermissionVerifier")

    public static let systemSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture"
    )!

    public init() {}

    @MainActor
    public static func openSystemAudioSettings() {
        NSWorkspace.shared.open(systemSettingsURL)
    }

    public func verifyPermission() async -> PermissionVerificationState {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = self.runVerificationSync()
                continuation.resume(returning: result)
            }
        }
    }

    private func runVerificationSync() -> PermissionVerificationState {
        // 1. Play a very soft, pleasant 220ms verification tone on our own process so our PID
        //    registers in Core Audio HAL and produces a known non-zero audio signal.
        let avEngine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        avEngine.attach(player)

        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        avEngine.connect(player, to: avEngine.mainMixerNode, format: format)
        avEngine.mainMixerNode.outputVolume = 0.08 // gentle, non-jarring ping

        let frameCount = AVAudioFrameCount(48_000 * 0.45) // 450ms soft chime
        guard let chimeBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            return .error("Could not allocate verification buffer.")
        }
        chimeBuffer.frameLength = frameCount

        if let chData = chimeBuffer.floatChannelData {
            let sr: Float = 48_000
            let f1: Float = 523.25 // C5
            let f2: Float = 659.25 // E5
            for i in 0..<Int(frameCount) {
                let t = Float(i) / sr
                let env = sinf(Float.pi * min(1.0, t / 0.45)) // smooth Hann-like envelope
                let sample = 0.25 * env * (sinf(2 * Float.pi * f1 * t) + 0.6 * sinf(2 * Float.pi * f2 * t))
                chData[0][i] = sample
                chData[1][i] = sample
            }
        }

        do {
            try avEngine.start()
        } catch {
            return .error("Could not start local audio engine: \(error.localizedDescription)")
        }
        defer {
            player.stop()
            avEngine.stop()
        }

        player.scheduleBuffer(chimeBuffer, at: nil, options: .loops)
        player.play()

        // Wait briefly for our process to appear in Core Audio's HAL process list
        var ownObjectID: AudioObjectID?
        for _ in 0..<25 {
            if let id = CoreAudioHAL.translatePIDToProcessObject(getpid()) {
                ownObjectID = id
                break
            }
            Thread.sleep(forTimeInterval: 0.03)
        }

        guard let ownObjectID else {
            return .error("Core Audio HAL did not register local audio output device.")
        }

        // 2. Create a private Core Audio Process Tap on our own process (triggers TCC prompt if undecided)
        let desc = CATapDescription(stereoMixdownOfProcesses: [ownObjectID])
        desc.name = "WindowTap Permission Check"
        desc.isPrivate = true
        desc.muteBehavior = .mutedWhenTapped // keep verification quiet when tapped!

        var tapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(desc, &tapID)
        guard tapStatus == noErr, tapID != AudioObjectID(kAudioObjectUnknown) else {
            return .error("AudioHardwareCreateProcessTap failed: \(CoreAudioHAL.formatStatus(tapStatus))")
        }
        defer {
            AudioHardwareDestroyProcessTap(tapID)
        }

        // 3. Wrap in a private tap-only aggregate device
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "WindowTap Verification Aggregate",
            kAudioAggregateDeviceUIDKey: "com.rjro.windowtap.verify.\(UUID().uuidString)",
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

        var aggID = AudioDeviceID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggID)
        guard aggStatus == noErr, aggID != AudioDeviceID(kAudioObjectUnknown) else {
            return .error("AudioHardwareCreateAggregateDevice failed: \(CoreAudioHAL.formatStatus(aggStatus))")
        }
        defer {
            AudioHardwareDestroyAggregateDevice(aggID)
        }

        // 4. Listen for up to 1.2s (or longer if system prompt is being displayed) for non-zero PCM
        final class PeakBox: @unchecked Sendable {
            let lock = NSLock()
            var maxPeak: Float = 0
            var callbacks: Int = 0
        }
        let peakBox = PeakBox()
        let q = DispatchQueue(label: "com.rjro.windowtap.verify.io", qos: .userInteractive)

        var ioProcID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggID, q) { _, inInputData, _, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            var localPeak: Float = 0
            for buf in list {
                guard let mData = buf.mData, buf.mDataByteSize > 0 else { continue }
                let count = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
                let ptr = mData.assumingMemoryBound(to: Float.self)
                for i in 0..<count {
                    let v = abs(ptr[i])
                    if v > localPeak { localPeak = v }
                }
            }
            peakBox.lock.lock()
            peakBox.callbacks += 1
            if localPeak > peakBox.maxPeak {
                peakBox.maxPeak = localPeak
            }
            peakBox.lock.unlock()
        }
        guard procStatus == noErr, let ioProcID else {
            return .error("AudioDeviceCreateIOProcIDWithBlock failed: \(CoreAudioHAL.formatStatus(procStatus))")
        }

        let startStatus = AudioDeviceStart(aggID, ioProcID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(aggID, ioProcID)
            return .error("AudioDeviceStart failed: \(CoreAudioHAL.formatStatus(startStatus))")
        }
        defer {
            AudioDeviceStop(aggID, ioProcID)
            AudioDeviceDestroyIOProcID(aggID, ioProcID)
        }

        // Poll up to 1.4 seconds — exit immediately as soon as we detect non-zero signal
        for _ in 0..<28 {
            Thread.sleep(forTimeInterval: 0.05)
            peakBox.lock.lock()
            let peak = peakBox.maxPeak
            peakBox.lock.unlock()
            if peak > 1e-4 {
                let db = CaptureMetrics.linearToDB(peak)
                logger.info("System Audio Recording permission verified (peak: \(db) dBFS)")
                return .verified(peakDB: db)
            }
        }

        peakBox.lock.lock()
        let callbacks = peakBox.callbacks
        peakBox.lock.unlock()

        logger.warning("Verification received \(callbacks) callbacks with zero amplitude (TCC likely denied).")
        return .deniedOrSilent(
            reason: "Core Audio returned silent buffers (\(callbacks) callbacks). Enable WindowTap in System Settings → Privacy & Security → Screen & System Audio Recording → System Audio Recording Only."
        )
    }
}
