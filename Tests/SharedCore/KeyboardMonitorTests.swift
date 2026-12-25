import CoreGraphics
import Dispatch
import Testing

@MainActor
struct KeyboardMonitorTests {
    @Test func switchingConversationsInTheSameAppInvalidatesThePaste() {
        let target = PasteTarget(process: 1, clicks: 2, keys: 3)
        #expect(target == PasteTarget(process: 1, clicks: 2, keys: 3))
        #expect(target != PasteTarget(process: 1, clicks: 3, keys: 3))
        #expect(target != PasteTarget(process: 1, clicks: 2, keys: 4))
    }

    @Test func escapeRemainsAvailableUntilTextArrives() async throws {
        let monitor = KeyboardMonitor()
        var canceled = false
        monitor.onEscapePressed = { canceled = true }
        monitor.update(for: .recording)
        monitor.update(for: .processing)

        let keyDown: CGEventMask = 1 << CGEventType.keyDown.rawValue
        try #require(monitor.eventMask & keyDown != 0)
        _ = monitor.consumeEvent(type: .keyDown, keyCode: 53, fnPressed: false)
        await drainShortcutActions()
        #expect(canceled)
        monitor.update(for: .idle)
        #expect(monitor.eventMask & keyDown == 0)
    }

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
