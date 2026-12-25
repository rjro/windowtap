import CoreAudio
import CoreGraphics
import Foundation

/// A single Core Audio HAL client process returned by `kAudioHardwarePropertyProcessObjectList`.
public struct AudioProcessInfo: Identifiable, Hashable, Sendable, Codable {
    public var id: AudioObjectID { objectID }
    public let objectID: AudioObjectID
    public let pid: pid_t
    public let parentPID: pid_t
    public let bundleID: String
    public let displayName: String
    public let executablePath: String
    public let isRunning: Bool
    public let isRunningOutput: Bool
    public let isRunningInput: Bool

    public init(
        objectID: AudioObjectID,
        pid: pid_t,
        parentPID: pid_t,
        bundleID: String,
        displayName: String,
        executablePath: String,
        isRunning: Bool,
        isRunningOutput: Bool,
        isRunningInput: Bool
    ) {
        self.objectID = objectID
        self.pid = pid
        self.parentPID = parentPID
        self.bundleID = bundleID
        self.displayName = displayName
        self.executablePath = executablePath
        self.isRunning = isRunning
        self.isRunningOutput = isRunningOutput
        self.isRunningInput = isRunningInput
    }
}

/// An on-screen macOS window discovered via `CGWindowListCopyWindowInfo` (requires NO Screen Recording permission).
public struct WindowTarget: Identifiable, Hashable, Sendable {
    public var id: CGWindowID { windowID }
    public let windowID: CGWindowID
    public let ownerPID: pid_t
    public let appName: String
    public let windowTitle: String?
    public let bundleID: String?
    public let bundlePath: String?
    public let bounds: CGRect
    public let layer: Int
    public let isActiveAudio: Bool
    public let relatedAudioProcessCount: Int

    public init(
        windowID: CGWindowID,
        ownerPID: pid_t,
        appName: String,
        windowTitle: String?,
        bundleID: String?,
        bundlePath: String?,
        bounds: CGRect,
        layer: Int,
        isActiveAudio: Bool,
        relatedAudioProcessCount: Int
    ) {
        self.windowID = windowID
        self.ownerPID = ownerPID
        self.appName = appName
        self.windowTitle = windowTitle
        self.bundleID = bundleID
        self.bundlePath = bundlePath
        self.bounds = bounds
        self.layer = layer
        self.isActiveAudio = isActiveAudio
        self.relatedAudioProcessCount = relatedAudioProcessCount
    }

    public var displayTitle: String {
        if let title = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        return "\(appName) Window"
    }
}

/// A running GUI application paired with its resolved Core Audio helper processes.
public struct AppTarget: Identifiable, Hashable, Sendable {
    public var id: pid_t { pid }
    public let pid: pid_t
    public let appName: String
    public let bundleID: String?
    public let bundlePath: String?
    public let windowCount: Int
    public let isActiveAudio: Bool
    public let relatedProcesses: [AudioProcessInfo]

    public init(
        pid: pid_t,
        appName: String,
        bundleID: String?,
        bundlePath: String?,
        windowCount: Int,
        isActiveAudio: Bool,
        relatedProcesses: [AudioProcessInfo]
    ) {
        self.pid = pid
        self.appName = appName
        self.bundleID = bundleID
        self.bundlePath = bundlePath
        self.windowCount = windowCount
        self.isActiveAudio = isActiveAudio
        self.relatedProcesses = relatedProcesses
    }
}

/// What the user chose to capture.
public enum CaptureTarget: Hashable, Sendable, Identifiable {
    case window(WindowTarget)
    case application(AppTarget)
    case process(AudioProcessInfo)
    case systemAudio

    public var id: String {
        switch self {
        case let .window(w): return "window-\(w.windowID)-\(w.ownerPID)"
        case let .application(a): return "app-\(a.pid)"
        case let .process(p): return "proc-\(p.pid)-\(p.objectID)"
        case .systemAudio: return "system-audio"
        }
    }

    public var title: String {
        switch self {
        case let .window(w): return w.appName
        case let .application(a): return a.appName
        case let .process(p): return p.displayName
        case .systemAudio: return "All System Audio"
        }
    }

    public var subtitle: String {
        switch self {
        case let .window(w):
            if let title = w.windowTitle, !title.isEmpty {
                return title
            }
            return "Window #\(w.windowID) • PID \(w.ownerPID)"
        case let .application(a):
            return a.bundleID ?? "PID \(a.pid)"
        case let .process(p):
            return "PID \(p.pid)" + (p.bundleID.isEmpty ? "" : " • \(p.bundleID)")
        case .systemAudio:
            return "Global stereo mixdown (excludes WindowTap)"
        }
    }

    public var ownerPID: pid_t? {
        switch self {
        case let .window(w): return w.ownerPID
        case let .application(a): return a.pid
        case let .process(p): return p.pid
        case .systemAudio: return nil
        }
    }

    public var bundleID: String? {
        switch self {
        case let .window(w): return w.bundleID
        case let .application(a): return a.bundleID
        case let .process(p): return p.bundleID.isEmpty ? nil : p.bundleID
        case .systemAudio: return nil
        }
    }

    public var filenameStem: String {
        let raw = title
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw
            .replacingOccurrences(of: " ", with: "-")
            .unicodeScalars
            .filter { allowed.contains($0) }
        let result = String(String.UnicodeScalarView(cleaned))
        return result.isEmpty ? "capture" : String(result.prefix(40))
    }
}

/// Resolution result mapping a CaptureTarget to concrete Core Audio HAL process objects.
public struct ResolvedProcessGraph: Equatable, Sendable {
    public let processes: [AudioProcessInfo]
    public let isGlobalSystemTap: Bool
    public let excludedSelfObjectID: AudioObjectID?

    public init(
        processes: [AudioProcessInfo],
        isGlobalSystemTap: Bool = false,
        excludedSelfObjectID: AudioObjectID? = nil
    ) {
        self.processes = processes
        self.isGlobalSystemTap = isGlobalSystemTap
        self.excludedSelfObjectID = excludedSelfObjectID
    }

    public var objectIDs: [AudioObjectID] {
        processes.map(\.objectID)
    }

    public var anyOutputActive: Bool {
        processes.contains(where: \.isRunningOutput)
    }
}

public enum CaptureOutputFormat: String, CaseIterable, Identifiable, Sendable {
    case m4a = "m4a"
    case wav = "wav"
    case caf = "caf"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .m4a: return "M4A (AAC 256 kbps)"
        case .wav: return "WAV (Lossless PCM)"
        case .caf: return "CAF (32-bit Float)"
        }
    }

    public var shortLabel: String {
        rawValue.uppercased()
    }
}

public enum CaptureMode: String, Sendable {
    case monitorOnly
    case recordToFile
}

public enum CaptureState: Equatable, Sendable {
    case idle
    case armedWaitingForProcess
    case running(CaptureMode)
    case failed(String)

    public var isActive: Bool {
        switch self {
        case .armedWaitingForProcess, .running:
            return true
        case .idle, .failed:
            return false
        }
    }

    public var isRecording: Bool {
        if case .running(.recordToFile) = self { return true }
        return false
    }
}

public enum SignalHealth: Equatable, Sendable {
    case idle
    case armedWaitingForAudioClient
    case waitingForAudio
    case receivingSignal
    case suspectedPermissionDenied

    public var label: String {
        switch self {
        case .idle: return "Idle"
        case .armedWaitingForAudioClient: return "Armed — waiting for app to start audio"
        case .waitingForAudio: return "Connected — waiting for audio"
        case .receivingSignal: return "Receiving live audio"
        case .suspectedPermissionDenied: return "Zero signal while app is playing — check permission"
        }
    }
}

public struct CaptureMetrics: Sendable {
    public var leftPeakDB: Float = -60
    public var rightPeakDB: Float = -60
    public var leftRMSDB: Float = -60
    public var rightRMSDB: Float = -60
    public var peakLinear: Float = 0
    public var sampleRate: Double = 48_000
    public var channelCount: UInt32 = 2
    public var bufferFrames: UInt32 = 128
    public var estimatedLatencyMs: Double = 0
    public var elapsedSeconds: TimeInterval = 0
    public var capturedFrames: UInt64 = 0
    public var droppedSamples: UInt64 = 0
    public var waveformHistory: [Float] = Array(repeating: 0, count: 64)
    public var signalHealth: SignalHealth = .idle

    public init() {}

    public static func linearToDB(_ linear: Float) -> Float {
        guard linear > 1e-6 else { return -60.0 }
        return max(-60.0, min(0.0, 20.0 * log10f(linear)))
    }
}

public struct SavedRecording: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let url: URL
    public let targetTitle: String
    public let format: CaptureOutputFormat
    public let createdAt: Date
    public let duration: TimeInterval
    public let fileSizeBytes: Int64

    public init(
        id: UUID = UUID(),
        url: URL,
        targetTitle: String,
        format: CaptureOutputFormat,
        createdAt: Date = Date(),
        duration: TimeInterval,
        fileSizeBytes: Int64
    ) {
        self.id = id
        self.url = url
        self.targetTitle = targetTitle
        self.format = format
        self.createdAt = createdAt
        self.duration = duration
        self.fileSizeBytes = fileSizeBytes
    }
}

public enum PermissionVerificationState: Equatable, Sendable {
    case unchecked
    case verifying
    case verified(peakDB: Float)
    case deniedOrSilent(reason: String)
    case error(String)

    public var isVerified: Bool {
        if case .verified = self { return true }
        return false
    }
}
