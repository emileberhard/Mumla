import AVFoundation
import Testing

@MainActor
struct KeyboardScreenAwakeTests {
    @Test func recordingKeepsOneVideoOnlyLayerThroughKeyboardReplacementAndReleasesItOnStop() throws {
        let first = CALayer()
        let replacement = CALayer()
        let awake = KeyboardScreenAwake()

        awake.hold(in: first)
        let display = try #require(first.sublayers?.first as? AVSampleBufferDisplayLayer)
        #expect(display.preventsDisplaySleepDuringVideoPlayback)

        awake.hold(in: replacement)
        awake.hold(in: replacement)
        #expect(first.sublayers?.isEmpty != false)
        #expect(replacement.sublayers == [display])

        awake.release()
        #expect(display.superlayer == nil)
        #expect(!display.preventsDisplaySleepDuringVideoPlayback)
    }
}
