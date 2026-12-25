import SwiftUI
import WindowTapCore

public struct OnboardingSheetView: View {
    @Bindable var vm: WindowTapViewModel

    public init(vm: WindowTapViewModel) {
        self.vm = vm
    }

    public var body: some View {
        VStack(spacing: 20) {
            // Header
            VStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [.cyan.opacity(0.25), .blue.opacity(0.18)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 68, height: 68)
                    Image(systemName: "waveform.badge.magnifyingglass")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(
                            LinearGradient(colors: [.cyan, .mint], startPoint: .top, endPoint: .bottom)
                        )
                }

                Text("Welcome to WindowTap")
                    .font(.system(size: 22, weight: .bold))

                Text("Reliable per-window & per-process audio capture powered directly by Apple's Core Audio Process Taps.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 400)
            }

            // Three core architecture guarantees
            HStack(spacing: 10) {
                FeaturePill(
                    icon: "checkmark.shield.fill",
                    title: "No Virtual Drivers",
                    subtitle: "Zero BlackHole or kexts"
                )
                FeaturePill(
                    icon: "airpodsmax",
                    title: "No Device Switching",
                    subtitle: "Keep your speakers & AirPods"
                )
                FeaturePill(
                    icon: "bolt.fill",
                    title: "0 ms Passthrough",
                    subtitle: "Zero lag + Anti-DAF Shield"
                )
            }

            // Live permission verification card
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    statusIcon
                    VStack(alignment: .leading, spacing: 3) {
                        Text(statusTitle)
                            .font(.system(size: 13, weight: .semibold))
                        Text(statusSubtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                }

                HStack(spacing: 10) {
                    if vm.permissionState.isVerified {
                        Button {
                            vm.showOnboardingSheet = false
                        } label: {
                            Label("Start Capturing", systemImage: "arrow.right.circle.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.mint)
                        .controlSize(.large)
                    } else {
                        Button {
                            vm.runPermissionVerification()
                        } label: {
                            HStack(spacing: 8) {
                                if vm.permissionState == .verifying {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Image(systemName: "waveform.circle.fill")
                                }
                                Text(vm.permissionState == .verifying
                                     ? "Triggering & Verifying Tap…"
                                     : "Grant & Verify Audio Capture")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(vm.permissionState == .verifying)

                        if case .deniedOrSilent = vm.permissionState {
                            Button {
                                vm.openSystemAudioSettings()
                            } label: {
                                Label("Open Settings", systemImage: "gearshape.fill")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                        }
                    }
                }
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
                    )
            )

            // Footer dismiss
            HStack {
                Button("Open Privacy Settings") {
                    vm.openSystemAudioSettings()
                }
                .buttonStyle(.link)
                .font(.system(size: 11.5))

                Spacer()

                if !vm.permissionState.isVerified {
                    Button("Skip for now") {
                        vm.showOnboardingSheet = false
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(24)
        .frame(width: 490)
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch vm.permissionState {
        case .unchecked:
            Image(systemName: "lock.open.display")
                .font(.system(size: 20))
                .foregroundStyle(.cyan)
        case .verifying:
            ProgressView()
                .controlSize(.regular)
        case .verified:
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 22))
                .foregroundStyle(.green)
        case .deniedOrSilent:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 22))
                .foregroundStyle(.orange)
        case .error:
            Image(systemName: "xmark.octagon.fill")
                .font(.system(size: 22))
                .foregroundStyle(.red)
        }
    }

    private var statusTitle: String {
        switch vm.permissionState {
        case .unchecked:
            return "One-Click System Audio Permission"
        case .verifying:
            return "Verifying Real Audio Samples…"
        case let .verified(peakDB):
            return String(format: "Verified & Ready (%.1f dBFS test signal)", peakDB)
        case .deniedOrSilent:
            return "Permission Needed in System Settings"
        case .error:
            return "Verification Error"
        }
    }

    private var statusSubtitle: String {
        switch vm.permissionState {
        case .unchecked:
            return "Triggers Apple's native \"System Audio Recording Only\" prompt and runs a quiet self-test tap to confirm real audio flows."
        case .verifying:
            return "Click Allow if macOS prompts you. WindowTap is checking live Core Audio PCM frames…"
        case .verified:
            return "Core Audio Process Taps are active and verified. You can capture any window, browser helper, or process immediately."
        case let .deniedOrSilent(reason):
            return reason
        case let .error(msg):
            return msg
        }
    }
}

private struct FeaturePill: View {
    let icon: String
    let title: String
    let subtitle: String

    var body: some View {
        VStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.cyan)
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .lineLimit(1)
            Text(subtitle)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }
}
