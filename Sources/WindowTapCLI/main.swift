import Foundation
import WindowTapCore

@main
struct WindowTapCLI {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let cmd = args.first else {
            printUsage()
            exit(0)
        }

        switch cmd {
        case "list":
            handleList(args: Array(args.dropFirst()))
        case "record":
            handleRecord(args: Array(args.dropFirst()))
        case "help", "--help", "-h":
            printUsage()
        default:
            fputs("Unknown command: \(cmd)\n", stderr)
            printUsage()
            exit(1)
        }
    }

    static func printUsage() {
        print("""
        windowtap-cli — Native macOS Core Audio Process Tap CLI (no virtual drivers)

        USAGE:
          windowtap-cli list [--json]
              List active windows, apps (with resolved helper processes), and Core Audio client processes.

          windowtap-cli record (--app <name> | --pid <pid> | --system) [--duration <sec>] [--output <path>] [--format m4a|wav|caf] [--mute]
              Capture audio from a target application (including helper processes), specific PID, or all system audio.
              Note: macOS requires System Audio Recording permission granted to the invoking app/terminal.
        """)
    }

    static func handleList(args: [String]) {
        let asJSON = args.contains("--json")
        let procs = ProcessGraphResolver.listAudioProcesses()
        let apps = ProcessGraphResolver.listApplications(audioProcesses: procs)
        let wins = ProcessGraphResolver.listWindows(excludingOwnPID: true, audioProcesses: procs)

        if asJSON {
            struct JSONPayload: Encodable {
                let processes: [AudioProcessInfo]
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(JSONPayload(processes: procs)),
               let str = String(data: data, encoding: .utf8) {
                print(str)
            }
            return
        }

        if let dev = CoreAudioHAL.defaultOutputDeviceInfo() {
            print("Default Output: \(dev.name) (\(String(format: "%.1f", dev.sampleRate / 1000)) kHz) [never modified]\n")
        }

        print("=== Visible Windows (\(wins.count)) ===")
        for w in wins.prefix(20) {
            let status = w.isActiveAudio ? " [PLAYING]" : ""
            let title = w.windowTitle.map { " — \($0)" } ?? ""
            print("  #\(w.windowID)  \(w.appName)\(title) (PID \(w.ownerPID), \(w.relatedAudioProcessCount) audio proc)\(status)")
        }

        print("\n=== Running Apps with Resolved Audio Graphs (\(apps.filter { !$0.relatedProcesses.isEmpty }.count) active/connected) ===")
        for app in apps where !app.relatedProcesses.isEmpty {
            let status = app.isActiveAudio ? " [PLAYING]" : ""
            let helpers = app.relatedProcesses.map { "\($0.displayName)(\($0.pid)\($0.isRunningOutput ? "*" : ""))" }.joined(separator: ", ")
            print("  \(app.appName) (PID \(app.pid))\(status) -> \(helpers)")
        }

        print("\n=== All Core Audio Client Processes (\(procs.count)) ===")
        for p in procs {
            let tag = p.isRunningOutput ? "[OUT]" : (p.isRunning ? "[RUN]" : "[   ]")
            let bid = p.bundleID.isEmpty ? "" : " (\(p.bundleID))"
            print("  \(tag) HAL#\(p.objectID) PID=\(p.pid) PPID=\(p.parentPID) \(p.displayName)\(bid)")
        }
    }

    static func handleRecord(args: [String]) {
        var appQuery: String?
        var pidTarget: pid_t?
        var systemMode = false
        var duration: Double = 5.0
        var outputPath: String?
        var format: CaptureOutputFormat = .wav
        var muteLocally = false

        var i = 0
        while i < args.count {
            switch args[i] {
            case "--app":
                i += 1
                if i < args.count { appQuery = args[i] }
            case "--pid":
                i += 1
                if i < args.count { pidTarget = pid_t(args[i]) }
            case "--system":
                systemMode = true
            case "--duration", "-d":
                i += 1
                if i < args.count, let v = Double(args[i]) { duration = max(0.5, v) }
            case "--output", "-o":
                i += 1
                if i < args.count { outputPath = args[i] }
            case "--format", "-f":
                i += 1
                if i < args.count, let f = CaptureOutputFormat(rawValue: args[i].lowercased()) { format = f }
            case "--mute":
                muteLocally = true
            default:
                break
            }
            i += 1
        }

        let target: CaptureTarget
        if systemMode {
            target = .systemAudio
        } else if let pid = pidTarget {
            let procs = ProcessGraphResolver.listAudioProcesses()
            guard let found = procs.first(where: { $0.pid == pid }) else {
                fputs("No Core Audio process found for PID \(pid). Run `windowtap-cli list`.\n", stderr)
                exit(1)
            }
            target = .process(found)
        } else if let q = appQuery {
            let apps = ProcessGraphResolver.listApplications()
            guard let found = apps.first(where: {
                $0.appName.localizedCaseInsensitiveContains(q)
                    || ($0.bundleID?.localizedCaseInsensitiveContains(q) ?? false)
            }) else {
                fputs("No running application matching '\(q)' found.\n", stderr)
                exit(1)
            }
            target = .application(found)
        } else {
            fputs("Specify --app <name>, --pid <pid>, or --system.\n", stderr)
            exit(1)
        }

        let outURL = outputPath.map { URL(fileURLWithPath: $0) }
        if let ext = outURL?.pathExtension.lowercased(), let inferred = CaptureOutputFormat(rawValue: ext) {
            format = inferred
        }

        let graph = ProcessGraphResolver.resolveGraph(for: target)
        print("Target: \(target.title)")
        if graph.isGlobalSystemTap {
            print("Mode: Global system stereo mixdown")
        } else {
            print("Resolved \(graph.processes.count) Core Audio process(es): \(graph.processes.map { "\($0.displayName)(\($0.pid))" }.joined(separator: ", "))")
        }

        let engine = AudioCaptureEngine()
        let done = DispatchSemaphore(value: 0)
        final class CLIStats: @unchecked Sendable {
            var maxPeakDB: Float = -60
            var frames: UInt64 = 0
            var savedPath: String?
            var errorMessage: String?
        }
        let stats = CLIStats()

        engine.onStateChanged = { st in
            if case let .failed(msg) = st {
                stats.errorMessage = msg
                done.signal()
            }
        }
        engine.onMetricsUpdated = { m in
            let p = max(m.leftPeakDB, m.rightPeakDB)
            if p > stats.maxPeakDB { stats.maxPeakDB = p }
            stats.frames = m.capturedFrames
        }
        engine.onRecordingSaved = { rec in
            stats.savedPath = rec.url.path
        }

        print("Recording for \(String(format: "%.1f", duration))s (\(format.shortLabel), muteLocally=\(muteLocally))…")
        engine.start(
            target: target,
            mode: .recordToFile,
            outputFormat: format,
            muteSourceLocally: muteLocally,
            customOutputURL: outURL
        )

        DispatchQueue.global().asyncAfter(deadline: .now() + duration) {
            engine.stop {
                done.signal()
            }
        }

        // Pump main runloop briefly until semaphore fires so MainActor callbacks run cleanly
        while done.wait(timeout: .now() + .milliseconds(50)) == .timedOut {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        if let err = stats.errorMessage {
            fputs("Capture failed: \(err)\n", stderr)
            exit(1)
        }
        print(String(format: "Done. Frames=%llu Peak=%.1f dBFS", stats.frames, stats.maxPeakDB))
        if let savedPath = stats.savedPath {
            print("Saved: \(savedPath)")
        }
    }
}
