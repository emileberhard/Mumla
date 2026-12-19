import BackgroundTasks

enum KeyboardRefresh {
    static let identifier = "emileberhard.WisprClone.keyboard-captures"

    static func schedule() {
        do {
            try BGTaskScheduler.shared.submit(BGAppRefreshTaskRequest(identifier: identifier))
        } catch {
            CrashReporting.breadcrumb("Keyboard capture refresh not scheduled", category: "keyboard_capture",
                                      metadata: DiagnosticError(error).metadata)
        }
    }
}
