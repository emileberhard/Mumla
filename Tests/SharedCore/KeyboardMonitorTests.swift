import CoreGraphics
import Dispatch
import Testing

@MainActor
struct KeyboardMonitorTests {
    @Test(arguments: [false, true])
    func spacePinsOnlyAnActiveHold(escapeFirst: Bool) async {
        let monitor = KeyboardMonitor()
        monitor.onEscapePressed = { [weak monitor] in monitor?.resetToggleMode() }

        #expect(monitor.consumeEvent(type: .flagsChanged, keyCode: 63, fnPressed: true))
        await drainShortcutActions()

        if escapeFirst {
            #expect(!monitor.consumeEvent(type: .keyDown, keyCode: 53, fnPressed: false))
        }
        #expect(monitor.consumeEvent(type: .keyDown, keyCode: 49, fnPressed: false))
        #expect(monitor.consumeEvent(type: .flagsChanged, keyCode: 63, fnPressed: false))
        await drainShortcutActions()

        #expect(monitor.inToggleMode == !escapeFirst)
        #expect(!monitor.consumeEvent(type: .keyDown, keyCode: 49, fnPressed: false))
    }

    private func drainShortcutActions() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
