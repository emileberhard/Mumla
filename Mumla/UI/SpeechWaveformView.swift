import SwiftUI

struct SpeechWaveformView: View {
    var body: some View {
        TimelineView(.animation) { context in
            ScrollingWaveformCanvas(date: context.date)
        }
    }
}

private struct ScrollingWaveformCanvas: View {
    let date: Date

    @State private var samples: [CGFloat] = Array(repeating: 0, count: 120)
    @State private var lastUpdateTime: Date = .distantPast

    // Config
    private let barWidth: CGFloat = 1.5
    private let barSpacing: CGFloat = 1.0
    private let updateInterval: TimeInterval = 0.025  // 40 updates per second

    var body: some View {
        Canvas { context, size in
            let totalBarWidth = barWidth + barSpacing
            let midY = size.height / 2
            let height = size.height

            // Draw bars from right (newest) to left (oldest)
            for (reverseIndex, level) in samples.reversed().enumerated() {
                let xPos = size.width - (CGFloat(reverseIndex) * totalBarWidth)

                // Optimization: stop drawing if off-screen
                if xPos < -totalBarWidth { break }

                let barHeight = max(4, level * height * 0.8)
                let rect = CGRect(
                    x: xPos,
                    y: midY - (barHeight / 2),
                    width: barWidth,
                    height: barHeight
                )

                context.fill(
                    Path(roundedRect: rect, cornerRadius: 0.75),
                    with: .color(.white.opacity(0.9))
                )
            }
        }
        .onChange(of: date) {
            guard date.timeIntervalSince(lastUpdateTime) >= updateInterval else { return }

            DispatchQueue.main.async {
                lastUpdateTime = date
                updateSamples()
            }
        }
    }

    private func updateSamples() {
        let rawLevel = CGFloat(AudioAnalyzer.currentLevel)
        let last = samples[samples.count - 1]

        // Smooth interpolation to prevent jitter
        samples.removeFirst()
        samples.append(last + (rawLevel - last) * 0.5)
    }
}
