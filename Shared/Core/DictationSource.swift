nonisolated enum DictationSource {
    static func name(_ source: String) -> String {
        switch source {
        case "wisprclone", "emileberhard.WisprClone", "emileberhard.WisprClone.ios": "Mumla"
        case "dev.tuist.agentty.iOS", "dev.tuist.agentty.iOS.dev", "dev.tuist.agentty.iOS.exp": "AgenTTY"
        case "remotecoder": "RemoteCoder"
        default: source
        }
    }
}
