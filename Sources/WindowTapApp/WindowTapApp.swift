import AppKit
import SwiftUI
import WindowTapCore

@main
struct WindowTapMainApp: App {
    @State private var vm = WindowTapViewModel()

    init() {
        // Ensure standard Dock + Menu Bar activation even if launched from build folder
        NSApplication.shared.setActivationPolicy(.regular)
    }

    var body: some Scene {
        WindowGroup("WindowTap") {
            ContentView(vm: vm)
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 960, height: 670)

        MenuBarExtra {
            VStack(alignment: .leading, spacing: 6) {
                Text("Target: \(vm.selectedTarget?.title ?? "All System Audio")")
                    .font(.headline)
                Divider()

                Button(vm.captureState.isRecording ? "Stop Recording" : "Start Recording") {
                    vm.toggleRecording()
                }
                .keyboardShortcut("r")

                Button("Pick Window on Screen…") {
                    vm.beginVisualWindowPick()
                }
                .keyboardShortcut("p")

                Toggle("Mute Source Locally", isOn: $vm.muteSourceLocally)

                Divider()

                Button("Open WindowTap") {
                    NSApp.activate(ignoringOtherApps: true)
                    for w in NSApp.windows where w.title == "WindowTap" || w.canBecomeMain {
                        w.makeKeyAndOrderFront(nil)
                    }
                }

                Button("Open Recordings Folder") {
                    vm.openRecordingsFolder()
                }

                Divider()

                Button("Quit WindowTap") {
                    vm.stopCapture()
                    NSApp.terminate(nil)
                }
                .keyboardShortcut("q")
            }
            .padding(6)
        } label: {
            Image(systemName: vm.captureState.isRecording ? "waveform.circle.fill" : "waveform")
                .symbolRenderingMode(.palette)
                .foregroundStyle(vm.captureState.isRecording ? Color.red : Color.primary)
        }
    }
}
