import AppKit
import SwiftUI
import WindowTapCore

/// Visual click-a-window picker that works WITHOUT Screen Recording permission!
///
/// Tracks cursor hover across all displays using `CGWindowListCopyWindowInfo` hit-testing,
/// draws a crisp glowing selection border around the hovered window + live "Playing Audio" badge,
/// and locks onto the clicked window's process graph.
@MainActor
public final class WindowOverlayPicker {
    private let onPicked: (WindowTarget) -> Void
    private let onCancelled: () -> Void

    private var highlightWindow: NSWindow?
    private var hudWindow: NSWindow?
    private var backdropWindows: [NSWindow] = []
    private var localKeyMonitor: Any?
    private var localMouseMonitor: Any?
    private var globalMouseMonitor: Any?
    private var refreshTimer: Timer?

    private var cachedWindows: [WindowTarget] = []
    private var hoveredWindow: WindowTarget?

    fileprivate final class HighlightModel: ObservableObject {
        @Published var window: WindowTarget?
    }
    private let highlightModel = HighlightModel()

    public init(
        onPicked: @escaping (WindowTarget) -> Void,
        onCancelled: @escaping () -> Void
    ) {
        self.onPicked = onPicked
        self.onCancelled = onCancelled
    }

    public func begin() {
        cachedWindows = ProcessGraphResolver.listWindows(excludingOwnPID: true)
        createOverlayWindows()
        installEventMonitors()
        NSCursor.crosshair.push()

        refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.cachedWindows = ProcessGraphResolver.listWindows(excludingOwnPID: true)
                self?.updateHover(at: NSEvent.mouseLocation)
            }
        }
        updateHover(at: NSEvent.mouseLocation)
    }

    public func cancel() {
        cleanup()
        onCancelled()
    }

    private func confirmSelection(_ target: WindowTarget) {
        cleanup()
        onPicked(target)
    }

    private func createOverlayWindows() {
        // Transparent click-capturing backdrop on every display so clicking any window
        // selects it cleanly without activating or clicking buttons inside the target app!
        for screen in NSScreen.screens {
            let win = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.backgroundColor = NSColor.black.withAlphaComponent(0.001)
            win.isOpaque = false
            win.hasShadow = false
            win.level = .screenSaver - 2
            win.ignoresMouseEvents = false
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            win.orderFrontRegardless()
            backdropWindows.append(win)
        }

        // Dynamic highlight frame snapped to hovered window bounds
        let hl = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 150),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        hl.backgroundColor = .clear
        hl.isOpaque = false
        hl.hasShadow = false
        hl.level = .screenSaver - 1
        hl.ignoresMouseEvents = true
        hl.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hl.contentView = NSHostingView(rootView: HighlightOverlayView(model: highlightModel))
        self.highlightWindow = hl

        // Top-center floating instruction HUD
        if let primary = NSScreen.main ?? NSScreen.screens.first {
            let hudWidth: CGFloat = 410
            let hudHeight: CGFloat = 46
            let frame = NSRect(
                x: primary.frame.midX - hudWidth / 2,
                y: primary.visibleFrame.maxY - hudHeight - 16,
                width: hudWidth,
                height: hudHeight
            )
            let hud = NSWindow(
                contentRect: frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            hud.backgroundColor = .clear
            hud.isOpaque = false
            hud.hasShadow = true
            hud.level = .screenSaver
            hud.ignoresMouseEvents = true
            hud.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            hud.contentView = NSHostingView(rootView: PickerHUDView())
            hud.orderFrontRegardless()
            self.hudWindow = hud
        }

        NSApp.activate(ignoringOtherApps: true)
    }

    private func installEventMonitors() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            if event.keyCode == 53 { // Escape
                self?.cancel()
                return nil
            }
            return event
        }

        localMouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            guard let self else { return event }
            switch event.type {
            case .mouseMoved:
                self.updateHover(at: NSEvent.mouseLocation)
                return event
            case .leftMouseDown:
                self.updateHover(at: NSEvent.mouseLocation)
                if let win = self.hoveredWindow {
                    self.confirmSelection(win)
                } else {
                    self.cancel()
                }
                return nil
            case .rightMouseDown:
                self.cancel()
                return nil
            default:
                return event
            }
        }

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateHover(at: NSEvent.mouseLocation)
            }
        }
    }

    private func updateHover(at cocoaPoint: CGPoint) {
        let hit = ProcessGraphResolver.window(atCocoaScreenPoint: cocoaPoint, windows: cachedWindows)
        hoveredWindow = hit
        highlightModel.window = hit

        guard let hit, let primary = NSScreen.screens.first, let hl = highlightWindow else {
            highlightWindow?.orderOut(nil)
            return
        }

        // Convert CG top-left coordinates back to Cocoa bottom-left screen coordinates
        let cocoaRect = NSRect(
            x: hit.bounds.origin.x,
            y: primary.frame.maxY - hit.bounds.origin.y - hit.bounds.height,
            width: hit.bounds.width,
            height: hit.bounds.height
        )
        hl.setFrame(cocoaRect, display: true)
        hl.orderFrontRegardless()
    }

    private func cleanup() {
        refreshTimer?.invalidate()
        refreshTimer = nil

        if let m = localKeyMonitor { NSEvent.removeMonitor(m) }
        if let m = localMouseMonitor { NSEvent.removeMonitor(m) }
        if let m = globalMouseMonitor { NSEvent.removeMonitor(m) }
        localKeyMonitor = nil
        localMouseMonitor = nil
        globalMouseMonitor = nil

        highlightWindow?.orderOut(nil)
        highlightWindow = nil
        hudWindow?.orderOut(nil)
        hudWindow = nil
        for w in backdropWindows { w.orderOut(nil) }
        backdropWindows.removeAll()
        NSCursor.pop()
    }
}

private extension WindowOverlayPicker {
    struct HighlightOverlayView: View {
        @ObservedObject fileprivate var model: HighlightModel

        var body: some View {
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.cyan.opacity(0.11))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [.cyan, .mint],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 3.5
                            )
                    )

                if let win = model.window {
                    HStack(spacing: 10) {
                        Image(nsImage: WindowTapViewModel.icon(forPID: win.ownerPID))
                            .resizable()
                            .frame(width: 24, height: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(win.appName)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.white)
                                if win.isActiveAudio {
                                    Label("Playing Audio", systemImage: "speaker.wave.2.fill")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.black)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Capsule().fill(Color.mint))
                                }
                            }
                            Text(win.relatedAudioProcessCount > 0
                                 ? "\(win.relatedAudioProcessCount) audio process(es) linked • Click to tap"
                                 : "Click to arm capture (auto-hooks when audio starts)")
                                .font(.system(size: 11))
                                .foregroundStyle(.white.opacity(0.8))
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.black.opacity(0.82))
                    )
                    .padding(14)
                }
            }
            .ignoresSafeArea()
        }
    }
}

private struct PickerHUDView: View {
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "scope")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.cyan)
            Text("Click any window to capture its audio")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
            Spacer()
            Text("ESC to cancel")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.75))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5).fill(.white.opacity(0.14)))
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            Capsule()
                .fill(.ultraThinMaterial)
                .overlay(Capsule().fill(Color.black.opacity(0.55)))
                .overlay(Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 1))
        )
    }
}
