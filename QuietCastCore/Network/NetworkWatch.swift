#if canImport(Network)
import Foundation
import Network

/// Tells `ServerStore` when the network changes, so a server with a home
/// address and another for everywhere else is asked again which one answers
/// (1.4, `ServerRoute`).
///
/// **It says only that something changed, and whether there is anything but
/// mobile data.** Which network the phone has joined is not read: its name
/// needs the location permission, and the question that matters, whether the
/// server answers at its home address, is one the server can be asked.
///
/// Apple platforms only. Android's shell calls `ServerStore.networkChanged()`
/// from its own connectivity callback.
@MainActor
public final class NetworkWatch {
    private let monitor = NWPathMonitor()
    private let servers: ServerStore
    private var isRunning = false
    private var hasHeardFirst = false

    public init(servers: ServerStore) {
        self.servers = servers
    }

    /// Whether a path could reach an address on the listener's own network:
    /// by Wi-Fi, by a cable, or by anything that is not mobile data, which is
    /// how a VPN home shows itself.
    nonisolated static func reachesLocalNetwork(_ path: NWPath) -> Bool {
        path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet) || path.usesInterfaceType(.other)
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        // The first update arrives at once and describes the network as it
        // is: it sets what is in reach, and connecting, which is already
        // under way, asks the home address for itself.
        monitor.pathUpdateHandler = { [weak self] path in
            let inReach = Self.reachesLocalNetwork(path)
            let isUsable = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.servers.localNetworkInReach = inReach
                defer { self.hasHeardFirst = true }
                guard self.hasHeardFirst, isUsable else { return }
                self.servers.networkChanged()
            }
        }
        monitor.start(queue: .global(qos: .utility))
    }

    deinit {
        monitor.cancel()
    }
}
#endif
