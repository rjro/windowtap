import AppKit
import AVFoundation
import Foundation
import Observation
import WindowTapCore

public enum SourceTab: String, CaseIterable, Identifiable {
    case windows = "Windows"
    case apps = "Apps"
    case processes = "Processes"

    public var id: String { rawValue }
}

@MainActor
@Observable
public final class WindowTapViewModel: NSObject, AVAudioPlayerDelegate {
    // MARK: - Discovery State
    public var selectedTab: SourceTab = .windows
    public var searchQuery: String = ""
    public var activeAudioOnly: Bool = false

    public var windows: [WindowTarget] = []
    public var apps: [AppTarget] = []
    public var processes: [AudioProcessInfo] = []
    public var defaultOutputSummary: String = "System Output"

    // MARK: - Selection & Capture State
    public var selectedTarget: CaptureTarget? = .systemAudio
    public var resolvedGraph: ResolvedProcessGraph = ResolvedProcessGraph(processes: [], isGlobalSystemTap: true)
    public var captureState: CaptureState = .idle
    public var metrics: CaptureMetrics = CaptureMetrics()

    // MARK: - Settings
    public var outputFormat: CaptureOutputFormat = .m4a
    public var muteSourceLocally: Bool = false {
        didSet {
            engine.setMuteSourceLocally(muteSourceLocally)
        }
    }
    public var lowLatencyMode: Bool = true {
        didSet {
            engine.setLowLatencyMode(lowLatencyMode)
        }
    }
    public var antiDAFMode: AntiDAFMode = .off {
        didSet {
            antiDAFShield.configure(mode: antiDAFMode)
        }
    }
    public var antiDAFStatus: AntiDAFStatus = AntiDAFStatus()

    // MARK: - Onboarding & Permission Verification
    public var permissionState: PermissionVerificationState = .unchecked
    public var showOnboardingSheet: Bool = false

    // MARK: - Window Overlay Picker
    public var isPickingWindow: Bool = false

    // MARK: - Recordings & Inline Player
    public var recordings: [SavedRecording] = []
    public var playingRecordingID: UUID?

    private let engine = AudioCaptureEngine()
    private let antiDAFShield = AntiDAFShield()
    private let verifier = PermissionVerifier()
    private var windowPicker: WindowOverlayPicker?
    private var refreshTimer: Timer?
    private var audioPlayer: AVAudioPlayer?

    private static let onboardingCompletedKey = "com.rjro.windowtap.onboardingVerified"

    public override init() {
        super.init()
        setupCallbacks()
        refreshSources()
        loadExistingRecordings()

        if !UserDefaults.standard.bool(forKey: Self.onboardingCompletedKey) {
            showOnboardingSheet = true
        }

        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshSources()
            }
        }
    }

    private func setupCallbacks() {
        engine.onStateChanged = { [weak self] newState in
            Task { @MainActor [weak self] in
                self?.captureState = newState
            }
        }
        engine.onMetricsUpdated = { [weak self] newMetrics in
            Task { @MainActor [weak self] in
                self?.metrics = newMetrics
            }
        }
        engine.onResolvedGraphUpdated = { [weak self] graph in
            Task { @MainActor [weak self] in
                self?.resolvedGraph = graph
            }
        }
        engine.onRecordingSaved = { [weak self] rec in
            Task { @MainActor [weak self] in
                self?.recordings.insert(rec, at: 0)
            }
        }

        // 100 Hz envelope bridge for ultra-fast Anti-DAF lag correlation
        let shield = antiDAFShield
        engine.onEnvelopeSample = { rms in
            shield.ingestTapRMS(rms)
        }

        antiDAFShield.onStatusUpdated = { [weak self] status in
            Task { @MainActor [weak self] in
                self?.antiDAFStatus = status
            }
        }
        antiDAFShield.onRequestHALMute = { [weak self] muted in
            Task { @MainActor [weak self] in
                self?.engine.setShieldMuteOverride(muted)
            }
        }
    }

    // MARK: - Source Discovery

    public func refreshSources() {
        let procs = ProcessGraphResolver.listAudioProcesses()
        let wins = ProcessGraphResolver.listWindows(excludingOwnPID: true, audioProcesses: procs)
        let runningApps = ProcessGraphResolver.listApplications(audioProcesses: procs, windows: wins)

        self.processes = procs
        self.windows = wins
        self.apps = runningApps

        if let dev = CoreAudioHAL.defaultOutputDeviceInfo() {
            let khz = String(format: "%.1f kHz", dev.sampleRate / 1000.0)
            self.defaultOutputSummary = "\(dev.name) • \(khz)"
        }

        if let target = selectedTarget, !captureState.isActive {
            self.resolvedGraph = ProcessGraphResolver.resolveGraph(for: target, allAudioProcesses: procs)
        }
    }

    public func selectTarget(_ target: CaptureTarget) {
        let wasActive = captureState.isActive
        let wasRecording = captureState.isRecording
        selectedTarget = target
        resolvedGraph = ProcessGraphResolver.resolveGraph(for: target, allAudioProcesses: processes)
        if wasActive {
            engine.start(
                target: target,
                mode: wasRecording ? .recordToFile : .monitorOnly,
                outputFormat: outputFormat,
                muteSourceLocally: muteSourceLocally
            )
        }
    }

    // MARK: - Capture Actions

    public func toggleRecording() {
        if captureState.isRecording {
            stopCapture()
        } else {
            startCapture(mode: .recordToFile)
        }
    }

    public func toggleLiveMonitor() {
        if case .running(.monitorOnly) = captureState {
            stopCapture()
        } else if captureState == .armedWaitingForProcess {
            stopCapture()
        } else {
            startCapture(mode: .monitorOnly)
        }
    }

    public func startCapture(mode: CaptureMode) {
        let target = selectedTarget ?? .systemAudio
        selectedTarget = target
        engine.setLowLatencyMode(lowLatencyMode)
        if antiDAFMode != .off {
            antiDAFShield.configure(mode: antiDAFMode)
        }
        engine.start(
            target: target,
            mode: mode,
            outputFormat: outputFormat,
            muteSourceLocally: muteSourceLocally
        )
    }

    public func stopCapture() {
        engine.stop()
        engine.setShieldMuteOverride(false)
    }

    // MARK: - Onboarding & Permission Verification

    public func runPermissionVerification() {
        guard permissionState != .verifying else { return }
        permissionState = .verifying
        Task {
            let result = await verifier.verifyPermission()
            self.permissionState = result
            if result.isVerified {
                UserDefaults.standard.set(true, forKey: Self.onboardingCompletedKey)
            }
        }
    }

    public func openSystemAudioSettings() {
        PermissionVerifier.openSystemAudioSettings()
    }

    // MARK: - Visual Window Picker

    public func beginVisualWindowPick() {
        guard !isPickingWindow else { return }
        isPickingWindow = true
        refreshSources()

        let picker = WindowOverlayPicker(
            onPicked: { [weak self] window in
                guard let self else { return }
                self.isPickingWindow = false
                self.windowPicker = nil
                self.selectedTab = .windows
                self.selectTarget(.window(window))
                NSApp.activate(ignoringOtherApps: true)
            },
            onCancelled: { [weak self] in
                guard let self else { return }
                self.isPickingWindow = false
                self.windowPicker = nil
                NSApp.activate(ignoringOtherApps: true)
            }
        )
        self.windowPicker = picker
        picker.begin()
    }

    // MARK: - Filtered Collections

    public var filteredWindows: [WindowTarget] {
        windows.filter { w in
            if activeAudioOnly && !w.isActiveAudio { return false }
            guard !searchQuery.isEmpty else { return true }
            return w.appName.localizedCaseInsensitiveContains(searchQuery)
                || (w.windowTitle?.localizedCaseInsensitiveContains(searchQuery) ?? false)
                || (w.bundleID?.localizedCaseInsensitiveContains(searchQuery) ?? false)
        }
    }

    public var filteredApps: [AppTarget] {
        apps.filter { a in
            if activeAudioOnly && !a.isActiveAudio { return false }
            guard !searchQuery.isEmpty else { return true }
            return a.appName.localizedCaseInsensitiveContains(searchQuery)
                || (a.bundleID?.localizedCaseInsensitiveContains(searchQuery) ?? false)
        }
    }

    public var filteredProcesses: [AudioProcessInfo] {
        processes.filter { p in
            if activeAudioOnly && !p.isRunningOutput { return false }
            guard !searchQuery.isEmpty else { return true }
            return p.displayName.localizedCaseInsensitiveContains(searchQuery)
                || p.bundleID.localizedCaseInsensitiveContains(searchQuery)
                || String(p.pid).contains(searchQuery)
        }
    }

    // MARK: - Recordings Library & Playback

    public var recordingsFolderURL: URL {
        engine.currentRecordingsDirectory
    }

    public func openRecordingsFolder() {
        try? FileManager.default.createDirectory(at: recordingsFolderURL, withIntermediateDirectories: true)
        NSWorkspace.shared.open(recordingsFolderURL)
    }

    public func revealRecording(_ recording: SavedRecording) {
        NSWorkspace.shared.activateFileViewerSelecting([recording.url])
    }

    public func deleteRecording(_ recording: SavedRecording) {
        if playingRecordingID == recording.id {
            stopPlayback()
        }
        try? FileManager.default.removeItem(at: recording.url)
        recordings.removeAll { $0.id == recording.id }
    }

    public func togglePlayback(for recording: SavedRecording) {
        if playingRecordingID == recording.id {
            stopPlayback()
            return
        }
        stopPlayback()
        do {
            let player = try AVAudioPlayer(contentsOf: recording.url)
            player.delegate = self
            player.play()
            self.audioPlayer = player
            self.playingRecordingID = recording.id
        } catch {
            self.playingRecordingID = nil
        }
    }

    public func stopPlayback() {
        audioPlayer?.stop()
        audioPlayer = nil
        playingRecordingID = nil
    }

    nonisolated public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            self?.playingRecordingID = nil
            self?.audioPlayer = nil
        }
    }

    private func loadExistingRecordings() {
        let dir = engine.currentRecordingsDirectory
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.creationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        let loaded: [SavedRecording] = urls.compactMap { url in
            guard let fmt = CaptureOutputFormat(rawValue: url.pathExtension.lowercased()) else { return nil }
            let vals = try? url.resourceValues(forKeys: [.creationDateKey, .fileSizeKey])
            let created = vals?.creationDate ?? Date()
            let size = Int64(vals?.fileSize ?? 0)
            guard size > 0 else { return nil }
            let duration: TimeInterval
            if let file = try? AVAudioFile(forReading: url) {
                duration = Double(file.length) / max(1.0, file.processingFormat.sampleRate)
            } else {
                duration = 0
            }
            return SavedRecording(
                url: url,
                targetTitle: url.deletingPathExtension().lastPathComponent,
                format: fmt,
                createdAt: created,
                duration: duration,
                fileSizeBytes: size
            )
        }
        self.recordings = loaded.sorted { $0.createdAt > $1.createdAt }
    }

    // MARK: - App Icon Lookup

    public static func icon(forPID pid: pid_t?) -> NSImage {
        if let pid, let app = NSRunningApplication(processIdentifier: pid), let icon = app.icon {
            return icon
        }
        return NSImage(systemSymbolName: "waveform.circle.fill", accessibilityDescription: nil)
            ?? NSImage(size: NSSize(width: 32, height: 32))
    }
}
