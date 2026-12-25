import CAudioRingBuffer
import Foundation
import Testing
@testable import WindowTapCore

@Suite("CAudioRingBuffer Wait-Free SPSC Tests")
struct RingBufferTests {
    @Test("Basic write, read, and wrap-around preserve sample order")
    func basicWriteReadWrapAround() {
        let rb = ca_ring_buffer_create(1024)!
        defer { ca_ring_buffer_destroy(rb) }

        #expect(ca_ring_buffer_capacity(rb) == 1024)
        #expect(ca_ring_buffer_available_read(rb) == 0)

        // Write 700 samples, read 500, then write 700 again (forces wrap-around across index 1024)
        let batch1 = (0..<700).map { Float($0) }
        let w1 = batch1.withUnsafeBufferPointer { ca_ring_buffer_write(rb, $0.baseAddress!, 700) }
        #expect(w1 == 700)

        var out1 = [Float](repeating: -1, count: 500)
        let r1 = out1.withUnsafeMutableBufferPointer { ca_ring_buffer_read(rb, $0.baseAddress!, 500) }
        #expect(r1 == 500)
        #expect(out1 == Array(batch1[0..<500]))

        let batch2 = (700..<1400).map { Float($0) }
        let w2 = batch2.withUnsafeBufferPointer { ca_ring_buffer_write(rb, $0.baseAddress!, 700) }
        #expect(w2 == 700)
        #expect(ca_ring_buffer_available_read(rb) == 900)

        var out2 = [Float](repeating: -1, count: 900)
        let r2 = out2.withUnsafeMutableBufferPointer { ca_ring_buffer_read(rb, $0.baseAddress!, 900) }
        #expect(r2 == 900)
        let expected = (500..<1400).map { Float($0) }
        #expect(out2 == expected)
        #expect(ca_ring_buffer_dropped_samples(rb) == 0)
    }

    @Test("Overflow drops excess samples without corrupting unread data")
    func overflowTracking() {
        let rb = ca_ring_buffer_create(1024)!
        defer { ca_ring_buffer_destroy(rb) }

        let huge = (0..<1500).map { Float($0) }
        let written = huge.withUnsafeBufferPointer { ca_ring_buffer_write(rb, $0.baseAddress!, 1500) }
        #expect(written == 1024)
        #expect(ca_ring_buffer_dropped_samples(rb) == 476)

        var out = [Float](repeating: 0, count: 1024)
        let read = out.withUnsafeMutableBufferPointer { ca_ring_buffer_read(rb, $0.baseAddress!, 1024) }
        #expect(read == 1024)
        #expect(out == Array(huge[0..<1024]))
    }
}

@Suite("ProcessGraphResolver Multi-Process Attribution Tests")
struct ProcessGraphResolverTests {
    @Test("Safari matches Safari Graphics and Media WebKit.GPU and NEVER matches Mail Graphics and Media")
    func safariWebKitIsolation() {
        let safariMain = AudioProcessInfo(
            objectID: 100, pid: 430, parentPID: 1,
            bundleID: "com.apple.Safari", displayName: "Safari",
            executablePath: "/System/Applications/Safari.app/Contents/MacOS/Safari",
            isRunning: false, isRunningOutput: false, isRunningInput: false
        )
        let safariGPU = AudioProcessInfo(
            objectID: 92, pid: 545, parentPID: 1,
            bundleID: "com.apple.WebKit.GPU", displayName: "Safari Graphics and Media",
            executablePath: "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.GPU.xpc/Contents/MacOS/com.apple.WebKit.GPU",
            isRunning: true, isRunningOutput: true, isRunningInput: false
        )
        let mailGPU = AudioProcessInfo(
            objectID: 108, pid: 22927, parentPID: 1,
            bundleID: "com.apple.WebKit.GPU", displayName: "Mail Graphics and Media",
            executablePath: "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.GPU.xpc/Contents/MacOS/com.apple.WebKit.GPU",
            isRunning: false, isRunningOutput: false, isRunningInput: false
        )

        let safariWindow = WindowTarget(
            windowID: 10, ownerPID: 430, appName: "Safari", windowTitle: "YouTube",
            bundleID: "com.apple.Safari", bundlePath: "/System/Applications/Safari.app",
            bounds: CGRect(x: 0, y: 0, width: 1200, height: 800), layer: 0,
            isActiveAudio: true, relatedAudioProcessCount: 2
        )

        let graph = ProcessGraphResolver.resolveGraph(
            for: .window(safariWindow),
            allAudioProcesses: [safariMain, safariGPU, mailGPU],
            ownPID: 99999,
            parentLookup: { _ in 1 }
        )

        let pids = Set(graph.processes.map(\.pid))
        #expect(pids == Set([430, 545]))
        #expect(!pids.contains(22927))
        #expect(graph.anyOutputActive == true)
    }

    @Test("Chrome and Electron apps resolve child Audio Service helpers by PPID, bundle path, and bundle prefix")
    func chromiumAndElectronHelpers() {
        let chromeMain = AudioProcessInfo(
            objectID: 111, pid: 27402, parentPID: 1,
            bundleID: "com.google.Chrome", displayName: "Google Chrome",
            executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
            isRunning: false, isRunningOutput: false, isRunningInput: false
        )
        let chromeHelper = AudioProcessInfo(
            objectID: 110, pid: 27500, parentPID: 27402,
            bundleID: "com.google.Chrome.helper", displayName: "Google Chrome Helper",
            executablePath: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper",
            isRunning: true, isRunningOutput: true, isRunningInput: false
        )
        let claudeHelper = AudioProcessInfo(
            objectID: 114, pid: 94207, parentPID: 94110,
            bundleID: "com.anthropic.claudefordesktop.helper", displayName: "Claude Helper",
            executablePath: "/Applications/Claude.app/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper",
            isRunning: false, isRunningOutput: false, isRunningInput: false
        )

        let chromeApp = AppTarget(
            pid: 27402, appName: "Google Chrome",
            bundleID: "com.google.Chrome", bundlePath: "/Applications/Google Chrome.app",
            windowCount: 1, isActiveAudio: true, relatedProcesses: []
        )

        let parentMap: [pid_t: pid_t] = [27500: 27402, 94207: 94110]
        let graph = ProcessGraphResolver.resolveGraph(
            for: .application(chromeApp),
            allAudioProcesses: [chromeMain, chromeHelper, claudeHelper],
            ownPID: 99999,
            parentLookup: { parentMap[$0] ?? 1 }
        )

        #expect(Set(graph.processes.map(\.pid)) == Set([27402, 27500]))
    }
}

@Suite("Anti-DAF Delayed Auditory Feedback Correlator Tests")
struct DAFCorrelatorTests {
    @Test("Detects a 140 ms delayed self-voice echo accurately")
    func detects140msDelayedEcho() {
        let correlator = DAFCorrelator(stepMs: 10, minLagMs: 40, maxLagMs: 350, windowMs: 900)

        // Synthesize realistic syllabic speech bursts at 100 Hz (10 ms per step)
        let totalSteps = 180 // 1.8 seconds
        let lagSteps = 14    // 140 ms lag (classic speech-jammer zone!)
        var micEnv = [Float](repeating: 0, count: totalSteps)
        for t in 0..<totalSteps {
            // Syllabic envelope pulses
            let syllable = max(0, sinf(Float(t) * 0.31) * cosf(Float(t) * 0.13))
            micEnv[t] = syllable > 0.15 ? 0.08 + 0.35 * syllable : 0.002
        }

        var lastResult = DAFDetectionResult(isEchoDetected: false, lagMilliseconds: 0, confidence: 0, micActive: false)
        for t in 0..<totalSteps {
            let tapVal: Float = t >= lagSteps ? (micEnv[t - lagSteps] * 0.65 + 0.003) : 0.002
            lastResult = correlator.push(micRMS: micEnv[t], tapRMS: tapVal)
        }

        #expect(lastResult.isEchoDetected == true)
        #expect(abs(lastResult.lagMilliseconds - 140) <= 10)
        #expect(lastResult.confidence > 0.90)
    }

    @Test("Ignores uncorrelated background audio while speaking")
    func ignoresUncorrelatedAudio() {
        let correlator = DAFCorrelator(stepMs: 10, minLagMs: 40, maxLagMs: 350, windowMs: 900)
        var lastResult = DAFDetectionResult(isEchoDetected: false, lagMilliseconds: 0, confidence: 0, micActive: false)

        // Use two orthogonal/incommensurate signals (e.g. steady drone vs pulsing speech)
        for t in 0..<200 {
            let mic: Float = (t % 29 < 10) ? 0.25 : 0.002
            let tap: Float = (t % 17 < 8) ? 0.18 : 0.04
            lastResult = correlator.push(micRMS: mic, tapRMS: tap)
        }

        #expect(lastResult.isEchoDetected == false)
    }
}

@Suite("CaptureModels Formatting & Metering Tests")
struct CaptureModelTests {
    @Test("dBFS conversion clamps cleanly between -60 dB and 0 dB")
    func dbConversion() {
        #expect(CaptureMetrics.linearToDB(0.0) == -60.0)
        #expect(CaptureMetrics.linearToDB(1.0) == 0.0)
        #expect(abs(CaptureMetrics.linearToDB(0.5) - (-6.0206)) < 0.05)
    }

    @Test("Filename stem sanitization strips unsafe characters")
    func filenameSanitization() {
        let win = WindowTarget(
            windowID: 1, ownerPID: 10, appName: "Google Chrome: /Test*?",
            windowTitle: nil, bundleID: nil, bundlePath: nil,
            bounds: .zero, layer: 0, isActiveAudio: false, relatedAudioProcessCount: 0
        )
        #expect(CaptureTarget.window(win).filenameStem == "Google-Chrome-Test")
    }
}
