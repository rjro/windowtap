import SwiftUI
import WindowTapCore

public struct WaveformAndMeterView: View {
    public let metrics: CaptureMetrics
    public let isRecording: Bool
    public let isActive: Bool

    public init(metrics: CaptureMetrics, isRecording: Bool, isActive: Bool) {
        self.metrics = metrics
        self.isRecording = isRecording
        self.isActive = isActive
    }

    public var body: some View {
        VStack(spacing: 12) {
            // Mirrored studio waveform canvas
            Canvas { context, size in
                let bars = metrics.waveformHistory
                guard !bars.isEmpty else { return }

                let count = bars.count
                let spacing: CGFloat = 3
                let totalSpacing = spacing * CGFloat(count - 1)
                let barWidth = max(2, (size.width - totalSpacing) / CGFloat(count))
                let midY = size.height / 2

                // Subtle center baseline
                var baseline = Path()
                baseline.move(to: CGPoint(x: 0, y: midY))
                baseline.addLine(to: CGPoint(x: size.width, y: midY))
                context.stroke(baseline, with: .color(.white.opacity(0.08)), lineWidth: 1)

                let activeGradient = Gradient(colors: isRecording
                    ? [Color.red, Color.orange, Color.pink]
                    : [Color.cyan, Color.mint, Color.blue])

                for (idx, value) in bars.enumerated() {
                    let clamped = CGFloat(max(0.0, min(1.0, value)))
                    let barHeight = max(isActive ? 3.0 : 2.0, clamped * (size.height - 10))
                    let x = CGFloat(idx) * (barWidth + spacing)
                    let rect = CGRect(x: x, y: midY - barHeight / 2, width: barWidth, height: barHeight)
                    let path = Path(roundedRect: rect, cornerRadius: barWidth / 2)

                    if clamped > 0.01 {
                        context.fill(
                            path,
                            with: .linearGradient(
                                activeGradient,
                                startPoint: CGPoint(x: x, y: rect.minY),
                                endPoint: CGPoint(x: x, y: rect.maxY)
                            )
                        )
                    } else {
                        context.fill(path, with: .color(.white.opacity(0.12)))
                    }
                }
            }
            .frame(height: 92)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.black.opacity(0.28))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(
                                isRecording ? Color.red.opacity(0.45) : Color.white.opacity(0.08),
                                lineWidth: 1
                            )
                    )
            )

            // Stereo L / R dBFS meters
            VStack(spacing: 6) {
                ChannelMeterBar(label: "L", rmsDB: metrics.leftRMSDB, peakDB: metrics.leftPeakDB)
                ChannelMeterBar(label: "R", rmsDB: metrics.rightRMSDB, peakDB: metrics.rightPeakDB)
            }
        }
    }
}

private struct ChannelMeterBar: View {
    let label: String
    let rmsDB: Float
    let peakDB: Float

    private var rmsFraction: CGFloat {
        CGFloat(max(0, min(1, (rmsDB + 60.0) / 60.0)))
    }

    private var peakFraction: CGFloat {
        CGFloat(max(0, min(1, (peakDB + 60.0) / 60.0)))
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 12)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.primary.opacity(0.09))

                    RoundedRectangle(cornerRadius: 3)
                        .fill(
                            LinearGradient(
                                colors: [.mint, .cyan, .yellow, .red],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(0, geo.size.width * rmsFraction))

                    if peakFraction > 0.02 {
                        Rectangle()
                            .fill(peakDB > -2 ? Color.red : Color.white.opacity(0.85))
                            .frame(width: 2)
                            .offset(x: max(0, min(geo.size.width - 2, geo.size.width * peakFraction)))
                    }
                }
            }
            .frame(height: 8)

            Text(peakDB <= -59.5 ? "-∞ dB" : String(format: "%+.1f dB", peakDB))
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 54, alignment: .trailing)
        }
    }
}
