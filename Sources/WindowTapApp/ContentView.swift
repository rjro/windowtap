import AppKit
import SwiftUI
import WindowTapCore

public struct ContentView: View {
    @Bindable var vm: WindowTapViewModel

    public init(vm: WindowTapViewModel) {
        self.vm = vm
    }

    public var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 280, ideal: 315, max: 390)
        } detail: {
            captureDeck
        }
        .frame(minWidth: 880, minHeight: 610)
        .sheet(isPresented: $vm.showOnboardingSheet) {
            OnboardingSheetView(vm: vm)
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button {
                    vm.beginVisualWindowPick()
                } label: {
                    Label("Pick Window", systemImage: "scope")
                }
                .help("Click any window on screen to capture its audio")
            }

            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    vm.refreshSources()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("Refresh windows and Core Audio processes")

                Button {
                    vm.showOnboardingSheet = true
                } label: {
                    Label(
                        vm.permissionState.isVerified ? "Verified" : "Setup",
                        systemImage: vm.permissionState.isVerified ? "checkmark.shield.fill" : "shield.lefthalf.filled"
                    )
                    .foregroundStyle(vm.permissionState.isVerified ? .green : .orange)
                }
                .help("Verify System Audio Recording permission")
            }
        }
    }

    // MARK: - Sidebar Source Browser

    private var sidebar: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                // Visual crosshair picker + All System Audio quick actions
                HStack(spacing: 8) {
                    Button {
                        vm.beginVisualWindowPick()
                    } label: {
                        Label("Pick Window", systemImage: "scope")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.cyan)
                    .controlSize(.regular)

                    Button {
                        vm.selectTarget(.systemAudio)
                    } label: {
                        Label("System", systemImage: "hifispeaker.2.fill")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .tint(vm.selectedTarget == .systemAudio ? .cyan : .secondary)
                    .controlSize(.regular)
                }

                // Tabs
                Picker("Source", selection: $vm.selectedTab) {
                    ForEach(SourceTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)

                // Search + Active Audio filter
                HStack(spacing: 6) {
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        TextField("Filter sources…", text: $vm.searchQuery)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                        if !vm.searchQuery.isEmpty {
                            Button {
                                vm.searchQuery = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))

                    Toggle(isOn: $vm.activeAudioOnly) {
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.system(size: 11))
                    }
                    .toggleStyle(.button)
                    .tint(.mint)
                    .help("Show only sources actively outputting audio")
                }
            }
            .padding(12)

            Divider()

            // Source List
            ScrollView {
                LazyVStack(spacing: 4) {
                    switch vm.selectedTab {
                    case .windows:
                        if vm.filteredWindows.isEmpty {
                            emptyListPlaceholder("No matching windows found.")
                        } else {
                            ForEach(vm.filteredWindows) { win in
                                SourceRow(
                                    icon: WindowTapViewModel.icon(forPID: win.ownerPID),
                                    title: win.appName,
                                    subtitle: win.windowTitle ?? "Window #\(win.windowID) • \(win.relatedAudioProcessCount) audio proc",
                                    isActiveAudio: win.isActiveAudio,
                                    badgeText: win.relatedAudioProcessCount > 1 ? "\(win.relatedAudioProcessCount) procs" : nil,
                                    isSelected: vm.selectedTarget == .window(win)
                                ) {
                                    vm.selectTarget(.window(win))
                                }
                            }
                        }

                    case .apps:
                        if vm.filteredApps.isEmpty {
                            emptyListPlaceholder("No matching running apps.")
                        } else {
                            ForEach(vm.filteredApps) { app in
                                SourceRow(
                                    icon: WindowTapViewModel.icon(forPID: app.pid),
                                    title: app.appName,
                                    subtitle: app.relatedProcesses.isEmpty
                                        ? "Idle • will auto-hook on audio"
                                        : "\(app.relatedProcesses.count) Core Audio process(es)",
                                    isActiveAudio: app.isActiveAudio,
                                    badgeText: app.windowCount > 0 ? "\(app.windowCount) win" : nil,
                                    isSelected: vm.selectedTarget == .application(app)
                                ) {
                                    vm.selectTarget(.application(app))
                                }
                            }
                        }

                    case .processes:
                        if vm.filteredProcesses.isEmpty {
                            emptyListPlaceholder("No Core Audio client processes.")
                        } else {
                            ForEach(vm.filteredProcesses) { proc in
                                SourceRow(
                                    icon: WindowTapViewModel.icon(forPID: proc.pid),
                                    title: proc.displayName,
                                    subtitle: "PID \(proc.pid)" + (proc.bundleID.isEmpty ? "" : " • \(proc.bundleID)"),
                                    isActiveAudio: proc.isRunningOutput,
                                    badgeText: proc.isRunningInput ? "IN" : nil,
                                    isSelected: vm.selectedTarget == .process(proc)
                                ) {
                                    vm.selectTarget(.process(proc))
                                }
                            }
                        }
                    }
                }
                .padding(8)
            }

            Divider()

            // Default output info footer (never modified by WindowTap!)
            HStack(spacing: 6) {
                Image(systemName: "speaker.wave.2.circle.fill")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 12))
                Text(vm.defaultOutputSummary)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Text("Untouched")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.mint)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    private func emptyListPlaceholder(_ text: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: "waveform.slash")
                .font(.system(size: 22))
                .foregroundStyle(.tertiary)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    // MARK: - Main Studio Capture Deck

    private var captureDeck: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                targetHeaderCard
                signalHealthBanner
                meterAndControlsCard
                antiDAFCard
                recordingsCard
            }
            .padding(20)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var targetHeaderCard: some View {
        let target = vm.selectedTarget ?? .systemAudio
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                if case .systemAudio = target {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.cyan.opacity(0.16))
                            .frame(width: 48, height: 48)
                        Image(systemName: "hifispeaker.2.fill")
                            .font(.system(size: 22))
                            .foregroundStyle(.cyan)
                    }
                } else {
                    Image(nsImage: WindowTapViewModel.icon(forPID: target.ownerPID))
                        .resizable()
                        .frame(width: 48, height: 48)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(target.title)
                            .font(.system(size: 20, weight: .bold))
                        stateBadge
                    }
                    Text(target.subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                if vm.captureState.isActive {
                    Text(formatDuration(vm.metrics.elapsedSeconds))
                        .font(.system(size: 22, weight: .semibold, design: .monospaced))
                        .foregroundStyle(vm.captureState.isRecording ? .red : .cyan)
                }
            }

            // Live Resolved Process Graph Chips
            VStack(alignment: .leading, spacing: 6) {
                Text(vm.resolvedGraph.isGlobalSystemTap
                     ? "TAP GRAPH • GLOBAL MIXDOWN (EXCLUDING WINDOWTAP)"
                     : "RESOLVED AUDIO PROCESS GRAPH (\(vm.resolvedGraph.processes.count) LINKED)")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)

                if vm.resolvedGraph.isGlobalSystemTap {
                    HStack(spacing: 6) {
                        ProcessChip(
                            name: "All System Processes",
                            pid: nil,
                            isOutputActive: vm.resolvedGraph.anyOutputActive
                        )
                        if let selfID = vm.resolvedGraph.excludedSelfObjectID {
                            Text("Excludes self (HAL #\(selfID))")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                } else if vm.resolvedGraph.processes.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "bolt.badge.clock")
                            .foregroundStyle(.cyan)
                            .font(.system(size: 12))
                        Text("No active Core Audio client yet — press Monitor or Record to arm auto-latch the millisecond this app plays audio.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(vm.resolvedGraph.processes) { proc in
                                ProcessChip(
                                    name: proc.displayName,
                                    pid: proc.pid,
                                    isOutputActive: proc.isRunningOutput
                                )
                            }
                        }
                    }
                }
            }
        }
        .padding(16)
        .background(cardBackground)
    }

    @ViewBuilder
    private var signalHealthBanner: some View {
        if vm.metrics.signalHealth == .suspectedPermissionDenied {
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Target app is playing audio, but Core Audio delivered silent frames")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text("macOS returns zero-filled buffers when System Audio Recording permission is disabled for WindowTap.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Verify Setup") {
                    vm.showOnboardingSheet = true
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.small)
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.orange.opacity(0.12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.orange.opacity(0.4), lineWidth: 1)
                    )
            )
        } else if case let .failed(msg) = vm.captureState {
            HStack(spacing: 10) {
                Image(systemName: "xmark.octagon.fill")
                    .foregroundStyle(.red)
                Text(msg)
                    .font(.system(size: 12))
                Spacer()
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.red.opacity(0.12)))
        }
    }

    private var meterAndControlsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            WaveformAndMeterView(
                metrics: vm.metrics,
                isRecording: vm.captureState.isRecording,
                isActive: vm.captureState.isActive
            )

            // Telemetry strip
            HStack(spacing: 14) {
                TelemetryBadge(
                    icon: "waveform",
                    text: "\(String(format: "%.1f", vm.metrics.sampleRate / 1000)) kHz • \(vm.metrics.channelCount)ch"
                )
                TelemetryBadge(
                    icon: "gauge.with.needle",
                    text: vm.captureState.isActive
                        ? "\(vm.metrics.bufferFrames)f (~\(String(format: "%.1f", vm.metrics.estimatedLatencyMs)) ms HAL)"
                        : "0 ms speaker passthrough"
                )
                TelemetryBadge(
                    icon: "checkmark.circle",
                    text: "\(vm.metrics.droppedSamples) drops"
                )
                Spacer()
                Text(vm.metrics.signalHealth.label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(signalHealthColor)
            }

            Divider()

            // Primary Transport & Options
            HStack(spacing: 12) {
                Button {
                    vm.toggleRecording()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: vm.captureState.isRecording ? "stop.fill" : "record.circle")
                            .font(.system(size: 15, weight: .bold))
                        Text(vm.captureState.isRecording ? "Stop Recording" : "Record Audio")
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    .padding(.horizontal, 10)
                }
                .buttonStyle(.borderedProminent)
                .tint(vm.captureState.isRecording ? .red : .accentColor)
                .controlSize(.large)

                Button {
                    vm.toggleLiveMonitor()
                } label: {
                    Label(
                        isMonitoringOnly ? "Stop Monitor" : "Live Tap",
                        systemImage: isMonitoringOnly ? "stop.circle" : "ear.and.waveform"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                Picker("Format", selection: $vm.outputFormat) {
                    ForEach(CaptureOutputFormat.allCases) { fmt in
                        Text(fmt.shortLabel).tag(fmt)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 155)
                .disabled(vm.captureState.isRecording)

                Spacer()

                Toggle(isOn: $vm.muteSourceLocally) {
                    Label("Mute Locally", systemImage: vm.muteSourceLocally ? "speaker.slash.fill" : "speaker.wave.2")
                        .font(.system(size: 12, weight: .medium))
                }
                .toggleStyle(.button)
                .tint(.purple)
                .help("Silence the tapped window on your speakers while still capturing 100% full-volume audio")
            }
        }
        .padding(16)
        .background(cardBackground)
    }

    private var antiDAFCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Low-Latency & Anti-DAF Speech Shield", systemImage: "waveform.and.mic")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()

                if vm.antiDAFStatus.shieldMutingActive {
                    Label(
                        vm.antiDAFStatus.echoDetected
                            ? "Shield Active • \(vm.antiDAFStatus.detectedLagMs) ms echo muted"
                            : "Shield Muting While Speaking",
                        systemImage: "shield.checkered"
                    )
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.mint))
                } else if vm.antiDAFMode != .off {
                    Label(
                        vm.antiDAFStatus.micSpeaking ? "Voice Detected" : "Monitoring (Off-Monitor Mic)",
                        systemImage: "mic.fill"
                    )
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(vm.antiDAFStatus.micSpeaking ? .cyan : .secondary)
                }
            }

            Text("Prevents the \"speech jammer\" effect (Delayed Auditory Feedback). Speaker audio stays at 0 ms added latency via sidechain HAL taps, and Anti-DAF Shield detects 40–350 ms lagging self-echo in browser/call tabs to mute speaker feedback at the HAL level without interrupting capture.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)

            HStack(spacing: 14) {
                Picker("Anti-DAF Shield", selection: $vm.antiDAFMode) {
                    ForEach(AntiDAFMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .frame(maxWidth: 340)

                Spacer()

                Toggle("Ultra-Low Buffer (128f)", isOn: $vm.lowLatencyMode)
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            if vm.antiDAFStatus.micPermissionDenied {
                Text("Microphone access is denied. Enable Microphone permission in System Settings to use Anti-DAF Shield.")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
            }
        }
        .padding(14)
        .background(cardBackground)
    }

    private var recordingsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Recordings (\(vm.recordings.count))", systemImage: "folder.fill")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button {
                    vm.openRecordingsFolder()
                } label: {
                    Label("Open Folder", systemImage: "arrow.up.forward.square")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(.link)
            }

            if vm.recordings.isEmpty {
                Text("Captured recordings will appear here (saved to ~/Music/WindowTap).")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                VStack(spacing: 6) {
                    ForEach(vm.recordings.prefix(8)) { rec in
                        HStack(spacing: 10) {
                            Button {
                                vm.togglePlayback(for: rec)
                            } label: {
                                Image(systemName: vm.playingRecordingID == rec.id ? "stop.circle.fill" : "play.circle.fill")
                                    .font(.system(size: 20))
                                    .foregroundStyle(vm.playingRecordingID == rec.id ? .mint : .accentColor)
                            }
                            .buttonStyle(.plain)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(rec.url.lastPathComponent)
                                    .font(.system(size: 12, weight: .medium))
                                    .lineLimit(1)
                                Text("\(rec.format.shortLabel) • \(formatDuration(rec.duration)) • \(ByteCountFormatter.string(fromByteCount: rec.fileSizeBytes, countStyle: .file))")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            Button {
                                vm.revealRecording(rec)
                            } label: {
                                Image(systemName: "magnifyingglass.circle")
                                    .font(.system(size: 15))
                            }
                            .buttonStyle(.plain)
                            .help("Reveal in Finder")

                            Button {
                                vm.deleteRecording(rec)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Delete recording")
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
                    }
                }
            }
        }
        .padding(14)
        .background(cardBackground)
    }

    // MARK: - Helpers

    private var isMonitoringOnly: Bool {
        if case .running(.monitorOnly) = vm.captureState { return true }
        return vm.captureState == .armedWaitingForProcess
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
    }

    @ViewBuilder
    private var stateBadge: some View {
        switch vm.captureState {
        case .idle:
            EmptyView()
        case .armedWaitingForProcess:
            Text("ARMED")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.yellow))
        case .running(.monitorOnly):
            Text("LIVE TAP")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.cyan))
        case .running(.recordToFile):
            Text("REC")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.red))
        case .failed:
            Text("ERROR")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.red))
        }
    }

    private var signalHealthColor: Color {
        switch vm.metrics.signalHealth {
        case .idle: return .secondary
        case .armedWaitingForAudioClient: return .yellow
        case .waitingForAudio: return .secondary
        case .receivingSignal: return .mint
        case .suspectedPermissionDenied: return .orange
        }
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let mins = total / 60
        let secs = total % 60
        let tenths = Int((seconds - floor(seconds)) * 10)
        return String(format: "%02d:%02d.%d", mins, secs, tenths)
    }
}

private struct SourceRow: View {
    let icon: NSImage
    let title: String
    let subtitle: String
    let isActiveAudio: Bool
    let badgeText: String?
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 28, height: 28)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .lineLimit(1)
                        if isActiveAudio {
                            Circle()
                                .fill(Color.mint)
                                .frame(width: 7, height: 7)
                        }
                    }
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                if let badgeText {
                    Text(badgeText)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(isSelected ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
    }
}

private struct ProcessChip: View {
    let name: String
    let pid: pid_t?
    let isOutputActive: Bool

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(isOutputActive ? Color.mint : Color.secondary.opacity(0.4))
                .frame(width: 6, height: 6)
            Text(name)
                .font(.system(size: 11, weight: .medium))
            if let pid {
                Text("(\(pid))")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            Capsule()
                .fill(isOutputActive ? Color.mint.opacity(0.14) : Color.primary.opacity(0.06))
        )
    }
}

private struct TelemetryBadge: View {
    let icon: String
    let text: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
        }
    }
}
