import AppKit
import CoreAudio
import CoreGraphics
import Darwin
import Foundation

/// Resolves macOS windows, apps, and multi-process helper trees (Chrome Helpers, Electron Helpers,
/// WebKit GPU/WebContent XPC services) into the exact Core Audio HAL Process `AudioObjectID`s to tap.
public enum ProcessGraphResolver {

    // MARK: - POSIX Process Metadata Helpers

    public static func parentPID(of pid: pid_t) -> pid_t {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let res = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard res == size else { return 0 }
        return pid_t(info.pbi_ppid)
    }

    public static func executablePath(of pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let len = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard len > 0 else { return "" }
        let bytes = buffer.prefix(Int(len)).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Walks up the POSIX parent-PID chain to check whether `ancestorPID` is an ancestor of `pid`.
    public static func isDescendant(
        pid: pid_t,
        of ancestorPID: pid_t,
        parentLookup: (pid_t) -> pid_t = parentPID(of:),
        maxDepth: Int = 16
    ) -> Bool {
        guard pid > 0, ancestorPID > 0 else { return false }
        var current = pid
        for _ in 0..<maxDepth {
            if current == ancestorPID { return true }
            let ppid = parentLookup(current)
            if ppid <= 1 || ppid == current { break }
            current = ppid
        }
        return false
    }

    // MARK: - Core Audio HAL Process Enumeration

    public static func listAudioProcesses() -> [AudioProcessInfo] {
        let objectIDs = CoreAudioHAL.allProcessObjectIDs()
        var results: [AudioProcessInfo] = []
        results.reserveCapacity(objectIDs.count)

        for objectID in objectIDs {
            guard let pid = try? CoreAudioHAL.getProperty(
                objectID: objectID,
                selector: kAudioProcessPropertyPID,
                as: pid_t.self
            ), pid > 0 else {
                continue
            }

            let bundleID = (try? CoreAudioHAL.getStringProperty(
                objectID: objectID,
                selector: kAudioProcessPropertyBundleID
            )) ?? ""

            let isRunning = ((try? CoreAudioHAL.getProperty(
                objectID: objectID,
                selector: kAudioProcessPropertyIsRunning,
                as: UInt32.self
            )) ?? 0) != 0

            let isRunningOutput = ((try? CoreAudioHAL.getProperty(
                objectID: objectID,
                selector: kAudioProcessPropertyIsRunningOutput,
                as: UInt32.self
            )) ?? 0) != 0

            let isRunningInput = ((try? CoreAudioHAL.getProperty(
                objectID: objectID,
                selector: kAudioProcessPropertyIsRunningInput,
                as: UInt32.self
            )) ?? 0) != 0

            let ppid = parentPID(of: pid)
            let execPath = executablePath(of: pid)
            let runningApp = NSRunningApplication(processIdentifier: pid)
            let displayName = resolveDisplayName(
                runningAppName: runningApp?.localizedName,
                bundleID: bundleID,
                executablePath: execPath,
                pid: pid
            )

            results.append(
                AudioProcessInfo(
                    objectID: objectID,
                    pid: pid,
                    parentPID: ppid,
                    bundleID: bundleID,
                    displayName: displayName,
                    executablePath: execPath,
                    isRunning: isRunning,
                    isRunningOutput: isRunningOutput,
                    isRunningInput: isRunningInput
                )
            )
        }

        return results.sorted { lhs, rhs in
            if lhs.isRunningOutput != rhs.isRunningOutput {
                return lhs.isRunningOutput && !rhs.isRunningOutput
            }
            if lhs.isRunning != rhs.isRunning {
                return lhs.isRunning && !rhs.isRunning
            }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    public static func resolveDisplayName(
        runningAppName: String?,
        bundleID: String,
        executablePath: String,
        pid: pid_t
    ) -> String {
        if let name = runningAppName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        if !executablePath.isEmpty {
            let last = URL(fileURLWithPath: executablePath).lastPathComponent
            if !last.isEmpty { return last }
        }
        if !bundleID.isEmpty {
            return bundleID.components(separatedBy: ".").last ?? bundleID
        }
        return "PID \(pid)"
    }

    // MARK: - 4-Layer Multi-Process Matching Engine (Pure & Unit-Testable)

    /// Determines whether an `AudioProcessInfo` belongs to a host application/window.
    ///
    /// Layers:
    /// 1. Direct PID match.
    /// 2. POSIX parent-PID ancestry (Chrome Audio Service, Electron helpers, Firefox media helpers, child CLI tools).
    /// 3. `.app` bundle directory containment OR dotted Bundle ID prefix (`com.google.Chrome` -> `com.google.Chrome.helper`).
    /// 4. WebKit / XPC host-app attribution (`com.apple.WebKit.GPU` with localizedName `"Safari Graphics and Media"`
    ///    matches Safari and will NOT match `"Mail Graphics and Media"`).
    public static func matchesApplication(
        process: AudioProcessInfo,
        appPID: pid_t,
        appName: String,
        appBundleID: String?,
        appBundlePath: String?,
        parentLookup: (pid_t) -> pid_t = parentPID(of:)
    ) -> Bool {
        // Layer 1: Direct PID match
        if process.pid == appPID {
            return true
        }

        // Layer 2: POSIX process tree ancestry
        if process.parentPID == appPID || isDescendant(pid: process.pid, of: appPID, parentLookup: parentLookup) {
            return true
        }

        // Layer 3a: Executable resides inside the host app's `.app` bundle
        if let bundlePath = appBundlePath, !bundlePath.isEmpty, !process.executablePath.isEmpty {
            let prefix = bundlePath.hasSuffix("/") ? bundlePath : bundlePath + "/"
            if process.executablePath.hasPrefix(prefix) {
                return true
            }
        }

        // Layer 3b: Exact or dotted-prefix bundle ID match (e.g. com.google.Chrome -> com.google.Chrome.helper)
        if let appBundleID, !appBundleID.isEmpty, !process.bundleID.isEmpty {
            if process.bundleID == appBundleID || process.bundleID.hasPrefix(appBundleID + ".") {
                return true
            }
        }

        // Layer 4: WebKit XPC host-app attribution
        // macOS spawns Safari / Mail / Notes media playback inside launchd-parented XPC services
        // (`com.apple.WebKit.GPU`, `com.apple.WebKit.WebContent`) whose `NSRunningApplication.localizedName`
        // is "<HostAppName> Graphics and Media" or "<HostAppName> Web Content".
        if !appName.isEmpty && process.bundleID.hasPrefix("com.apple.WebKit.") {
            let expectedSuffixes = [
                "\(appName) Graphics and Media",
                "\(appName) Web Content",
                "\(appName) Networking",
            ]
            if expectedSuffixes.contains(where: { process.displayName.caseInsensitiveCompare($0) == .orderedSame }) {
                return true
            }
            if process.displayName.hasPrefix("\(appName) ") {
                return true
            }
        }

        return false
    }

    public static func resolveGraph(
        for target: CaptureTarget,
        allAudioProcesses: [AudioProcessInfo]? = nil,
        ownPID: pid_t = getpid(),
        parentLookup: (pid_t) -> pid_t = parentPID(of:)
    ) -> ResolvedProcessGraph {
        let processes = allAudioProcesses ?? listAudioProcesses()

        switch target {
        case .systemAudio:
            let selfObject = processes.first(where: { $0.pid == ownPID })?.objectID
                ?? CoreAudioHAL.translatePIDToProcessObject(ownPID)
            let others = processes.filter { $0.pid != ownPID }
            return ResolvedProcessGraph(
                processes: others,
                isGlobalSystemTap: true,
                excludedSelfObjectID: selfObject
            )

        case let .process(proc):
            // Re-match by PID in case the HAL AudioObjectID was refreshed
            let matched = processes.filter { $0.pid == proc.pid }
            return ResolvedProcessGraph(processes: matched)

        case let .window(win):
            let matched = processes.filter { proc in
                proc.pid != ownPID && matchesApplication(
                    process: proc,
                    appPID: win.ownerPID,
                    appName: win.appName,
                    appBundleID: win.bundleID,
                    appBundlePath: win.bundlePath,
                    parentLookup: parentLookup
                )
            }
            return ResolvedProcessGraph(processes: matched)

        case let .application(app):
            let matched = processes.filter { proc in
                proc.pid != ownPID && matchesApplication(
                    process: proc,
                    appPID: app.pid,
                    appName: app.appName,
                    appBundleID: app.bundleID,
                    appBundlePath: app.bundlePath,
                    parentLookup: parentLookup
                )
            }
            return ResolvedProcessGraph(processes: matched)
        }
    }

    // MARK: - Window & App Discovery (No Screen Recording Permission Required!)

    public static func listWindows(
        excludingOwnPID: Bool = true,
        audioProcesses: [AudioProcessInfo]? = nil
    ) -> [WindowTarget] {
        let ownPID = getpid()
        let procs = audioProcesses ?? listAudioProcesses()

        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        var windows: [WindowTarget] = []
        for entry in rawList {
            guard let layer = entry[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let ownerPID = entry[kCGWindowOwnerPID as String] as? pid_t, ownerPID > 0 else { continue }
            if excludingOwnPID && ownerPID == ownPID { continue }
            guard let windowID = entry[kCGWindowNumber as String] as? CGWindowID else { continue }
            guard let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 60, bounds.height >= 40 else {
                continue
            }

            let alpha = (entry[kCGWindowAlpha as String] as? Double) ?? 1.0
            if alpha <= 0.01 { continue }

            let runningApp = NSRunningApplication(processIdentifier: ownerPID)
            let ownerName = (entry[kCGWindowOwnerName as String] as? String)
                ?? runningApp?.localizedName
                ?? "PID \(ownerPID)"

            // Skip Finder desktop / WindowServer system chrome
            if ownerName == "Window Server" || ownerName == "Control Center" || ownerName == "Dock" {
                continue
            }

            let windowTitle = entry[kCGWindowName as String] as? String
            let bundleID = runningApp?.bundleIdentifier
            let bundlePath = runningApp?.bundleURL?.path

            let related = procs.filter { proc in
                proc.pid != ownPID && matchesApplication(
                    process: proc,
                    appPID: ownerPID,
                    appName: ownerName,
                    appBundleID: bundleID,
                    appBundlePath: bundlePath
                )
            }

            windows.append(
                WindowTarget(
                    windowID: windowID,
                    ownerPID: ownerPID,
                    appName: ownerName,
                    windowTitle: windowTitle,
                    bundleID: bundleID,
                    bundlePath: bundlePath,
                    bounds: bounds,
                    layer: layer,
                    isActiveAudio: related.contains(where: \.isRunningOutput),
                    relatedAudioProcessCount: related.count
                )
            )
        }

        return windows
    }

    public static func listApplications(
        audioProcesses: [AudioProcessInfo]? = nil,
        windows: [WindowTarget]? = nil
    ) -> [AppTarget] {
        let ownPID = getpid()
        let procs = audioProcesses ?? listAudioProcesses()
        let wins = windows ?? listWindows(excludingOwnPID: true, audioProcesses: procs)
        let windowCountsByPID = Dictionary(grouping: wins, by: \.ownerPID).mapValues(\.count)

        let runningApps = NSWorkspace.shared.runningApplications.filter { app in
            app.processIdentifier != ownPID
                && app.activationPolicy == .regular
                && !app.isTerminated
        }

        var targets: [AppTarget] = []
        for app in runningApps {
            let pid = app.processIdentifier
            let name = app.localizedName ?? app.bundleIdentifier ?? "PID \(pid)"
            let bundleID = app.bundleIdentifier
            let bundlePath = app.bundleURL?.path

            let related = procs.filter { proc in
                proc.pid != ownPID && matchesApplication(
                    process: proc,
                    appPID: pid,
                    appName: name,
                    appBundleID: bundleID,
                    appBundlePath: bundlePath
                )
            }

            targets.append(
                AppTarget(
                    pid: pid,
                    appName: name,
                    bundleID: bundleID,
                    bundlePath: bundlePath,
                    windowCount: windowCountsByPID[pid] ?? 0,
                    isActiveAudio: related.contains(where: \.isRunningOutput),
                    relatedProcesses: related
                )
            )
        }

        return targets.sorted { lhs, rhs in
            if lhs.isActiveAudio != rhs.isActiveAudio {
                return lhs.isActiveAudio && !rhs.isActiveAudio
            }
            if lhs.relatedProcesses.isEmpty != rhs.relatedProcesses.isEmpty {
                return !lhs.relatedProcesses.isEmpty
            }
            return lhs.appName.localizedCaseInsensitiveCompare(rhs.appName) == .orderedAscending
        }
    }

    /// Hit-tests the frontmost visible window at a Cocoa screen point (`NSEvent.mouseLocation`, bottom-left origin).
    @MainActor
    public static func window(atCocoaScreenPoint point: CGPoint, windows: [WindowTarget]? = nil) -> WindowTarget? {
        guard let primaryScreen = NSScreen.screens.first else { return nil }
        // CGWindowList bounds use top-left origin anchored to the primary display (screens[0]).
        let cgPoint = CGPoint(x: point.x, y: primaryScreen.frame.maxY - point.y)
        let list = windows ?? listWindows(excludingOwnPID: true)
        return list.first { $0.bounds.contains(cgPoint) }
    }
}
