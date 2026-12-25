import Foundation
import os

nonisolated enum AudioAnalyzer {
    private struct Meter {
        static let minimumPeak: Float = 0.015
        var peakRMS = minimumPeak
        var level: Float = 0
    }

    private static let meter = OSAllocatedUnfairLock(initialState: Meter())

    static var currentLevel: Float {
        meter.withLock { $0.level }
    }

    static func pushExternalRMS(_ rms: Float) {
        guard rms.isFinite else { return }
        let rms = max(0, rms)
        meter.withLock { state in
            // Fast attack, slow decay
            if rms > state.peakRMS {
                state.peakRMS = rms
            } else {
                state.peakRMS *= 0.995
            }

            // Clamp peak to reasonable range (higher floor = less sensitive)
            state.peakRMS = max(Meter.minimumPeak, min(0.5, state.peakRMS))

            // Normalize with soft compression and output scaling
            state.level = min(1.0, sqrt(rms / state.peakRMS) * 0.7)
        }
    }

    static func resetLevel() {
        meter.withLock { $0 = Meter() }
    }
}
