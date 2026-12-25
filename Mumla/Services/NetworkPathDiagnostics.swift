import Foundation
import Network

@MainActor
final class NetworkPathDiagnostics {
    static let shared = NetworkPathDiagnostics()

    private let monitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "emileberhard.WisprClone.network-path-monitor")

    private var snapshot: NetworkPathSnapshot?

    private init() {}

    func start() {
        guard snapshot == nil else { return }

        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                self?.handlePathUpdate(path)
            }
        }
        monitor.start(queue: monitorQueue)

        handlePathUpdate(monitor.currentPath)
    }

    func currentMetadata() -> [String: String] {
        (snapshot ?? .unknown).metadata
    }

    private func handlePathUpdate(_ path: NWPath) {
        let nextSnapshot = NetworkPathSnapshot(path: path)
        let previousSnapshot = snapshot
        snapshot = nextSnapshot

        guard nextSnapshot.fields != previousSnapshot?.fields else { return }

        var metadata = nextSnapshot.metadata
        let previous = (previousSnapshot ?? .unknown).fields
        for key in ["network_path_status", "network_path_active_interfaces"] {
            metadata["previous_" + key] = previous[key]
        }

        AppDiagnostics.info(
            previousSnapshot == nil ? "Network path monitor started" : "Network path changed",
            category: "network",
            metadata: metadata
        )
    }
}

private struct NetworkPathSnapshot {
    static let unknown = NetworkPathSnapshot(path: nil)

    let observedAt = Date()
    let fields: [String: String]

    init(path: NWPath?) {
        func field(_ value: (NWPath) -> String) -> String {
            path.map(value) ?? "unknown"
        }

        fields = [
            "network_path_active_interfaces": field { path in
                Self.interfaceTypes.filter { path.usesInterfaceType($0) }.map(Self.displayName(for:)).joinedOrNone
            },
            "network_path_available_interface_names": field { path in
                path.availableInterfaces.map { "\($0.name):\(Self.displayName(for: $0.type))" }.deduplicated().joinedOrNone
            },
            "network_path_available_interfaces": field { path in
                path.availableInterfaces.map { Self.displayName(for: $0.type) }.deduplicated().joinedOrNone
            },
            "network_path_constrained": field { String($0.isConstrained) },
            "network_path_debug": field { $0.debugDescription },
            "network_path_expensive": field { String($0.isExpensive) },
            "network_path_gateways_count": field { String($0.gateways.count) },
            "network_path_status": field { String(describing: $0.status) },
            "network_path_supports_dns": field { String($0.supportsDNS) },
            "network_path_supports_ipv4": field { String($0.supportsIPv4) },
            "network_path_supports_ipv6": field { String($0.supportsIPv6) },
            "network_path_unsatisfied_reason": field { String(describing: $0.unsatisfiedReason) },
        ]
    }

    var metadata: [String: String] {
        var metadata = fields
        metadata["network_path_age_ms"] = String(max(0, Int(Date().timeIntervalSince(observedAt) * 1_000)))
        return metadata
    }

    private static let interfaceTypes: [NWInterface.InterfaceType] = [
        .wifi,
        .wiredEthernet,
        .cellular,
        .loopback,
        .other,
    ]

    private static func displayName(for interfaceType: NWInterface.InterfaceType) -> String {
        switch interfaceType {
        case .wifi:
            return "wifi"
        case .cellular:
            return "cellular"
        case .wiredEthernet:
            return "wiredEthernet"
        case .loopback:
            return "loopback"
        case .other:
            return "other"
        @unknown default:
            return "unknown"
        }
    }
}

private extension [String] {
    var joinedOrNone: String {
        isEmpty ? "none" : joined(separator: ",")
    }

    func deduplicated() -> [String] {
        var seen = Set<String>()
        return filter { seen.insert($0).inserted }
    }
}
