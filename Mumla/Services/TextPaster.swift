import AppKit

struct PasteTarget: Equatable {
    let process: pid_t
    let clicks: UInt32
    let keys: UInt32

    @MainActor static func current() -> Self? {
        guard let process = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        return Self(process: process,
                    clicks: CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown),
                    keys: CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown))
    }
}

@MainActor
enum TextPaster {
    static func paste(_ text: String, autoSend: Bool, target: PasteTarget) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        AppDiagnostics.info(
            "Clipboard paste requested",
            category: "clipboard",
            metadata: ["length": String(text.count), "auto_send": autoSend.description]
        )

        let source = CGEventSource(stateID: .privateState)
        let cmdDown = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: true)
        cmdDown?.flags = .maskCommand
        let vDown = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true)
        vDown?.flags = .maskCommand
        let vUp = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false)
        vUp?.flags = .maskCommand
        let cmdUp = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: false)

        cmdDown?.post(tap: .cghidEventTap)
        vDown?.post(tap: .cghidEventTap)
        vUp?.post(tap: .cghidEventTap)
        cmdUp?.post(tap: .cghidEventTap)

        if autoSend {
            Task {
                try? await Task.sleep(for: .milliseconds(500))
                guard PasteTarget.current() == target else { return }
                pressEnter()
            }
        }
    }

    private static func pressEnter() {
        let source = CGEventSource(stateID: .hidSystemState)
        let enterDown = CGEvent(keyboardEventSource: source, virtualKey: 0x24, keyDown: true)
        enterDown?.flags = []
        let enterUp = CGEvent(keyboardEventSource: source, virtualKey: 0x24, keyDown: false)
        enterUp?.flags = []
        enterDown?.post(tap: .cghidEventTap)
        enterUp?.post(tap: .cghidEventTap)
    }
}
