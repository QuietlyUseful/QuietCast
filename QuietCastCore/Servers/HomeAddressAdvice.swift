import Foundation

/// How a name is turned into addresses, so a test can answer for the
/// network (1.4). The system's lookup is `HostResolver.system`.
public struct HostResolver: Sendable {
    /// The addresses `host` resolves to, as text, or `nil` for "unknown":
    /// it did not resolve, the lookup took too long, or nothing here can ask.
    public let addresses: @Sendable (String) async -> [String]?

    public init(addresses: @escaping @Sendable (String) async -> [String]?) {
        self.addresses = addresses
    }

    /// The phone's own resolver, off the main actor and not for ever: a
    /// lookup with no network waits, and this is advice on a settings page.
    public static let system = HostResolver { host in
        await AppServices.answer(within: .seconds(3)) {
            await Task.detached(priority: .userInitiated) {
                PlatformHTTP.resolvedAddresses(of: host)
            }.value
        } ?? nil
    }
}

/// What a saved server's page says about an address at home before the
/// listener has typed one (1.4, the fresh-install finding FI2).
///
/// The field arrived empty with an example in it, and said nothing about
/// whether it was needed. Two things can be worked out without asking the
/// listener anything, and neither saves or changes a setting by itself.
public struct HomeAddressAdvice: Equatable, Sendable {
    /// The server's main address is already one on the listener's own
    /// network, from where the phone is now: a second address would be the
    /// same door twice.
    public let isReachedDirectly: Bool
    /// An address worth trying, from what the other server was given.
    public let suggestion: URL?

    public init(isReachedDirectly: Bool, suggestion: URL?) {
        self.isReachedDirectly = isReachedDirectly
        self.suggestion = suggestion
    }

    /// What to say of `server`, one of `servers`.
    public static func advice(
        for server: ServerDescriptor,
        among servers: [ServerDescriptor],
        resolver: HostResolver = .system
    ) async -> HomeAddressAdvice {
        let direct = await isReachedDirectly(server.baseURL, resolver: resolver)
        return HomeAddressAdvice(
            isReachedDirectly: direct,
            suggestion: direct ? nil : suggestion(for: server, among: servers)
        )
    }

    /// Whether `main` is an address on the listener's own network: by how it
    /// is written, or by what its name resolves to from here.
    ///
    /// **A tailnet address does not count** (`100.64.0.0/10`, `ts.net`).
    /// That range is carrier NAT as well (§3.116), and a server reached over
    /// Tailscale is exactly the one a faster address at home is for.
    /// "Unknown" is never "directly": saying nothing costs a listener
    /// nothing, and saying "not needed" wrongly hides the field they need.
    static func isReachedDirectly(_ main: URL, resolver: HostResolver) async -> Bool {
        guard let host = main.host(), !host.isEmpty else { return false }
        switch AddressScope(host: host) {
        case .local: return true
        case .tailnet: return false
        case .internet: break
        }
        // An address written out is what it is; only a name is looked up.
        guard PlatformHTTP.addressBytes(host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))) == nil,
              let addresses = await resolver.addresses(host), !addresses.isEmpty
        else { return false }
        // Every one of them: a name with one address at home and one on the
        // internet may be reached by either.
        return addresses.allSatisfy { AddressScope(host: $0) == .local }
    }

    /// The other server's address at home, with this server's usual port.
    ///
    /// Two servers on one machine is the usual arrangement, and the listener
    /// has already said where that machine is. Only from an address that
    /// goes straight to the other server (plain HTTP, on its own usual port,
    /// on the listener's own network): behind a proxy with a name of its
    /// own, this server's name is not something to guess. And never when
    /// this server has an address at home already.
    static func suggestion(for server: ServerDescriptor, among servers: [ServerDescriptor]) -> URL? {
        guard server.homeURL == nil else { return nil }
        for other in servers where other.id != server.id && other.kind != server.kind {
            guard let home = other.homeURL,
                  home.scheme == "http",
                  home.port == other.kind.usualPort,
                  let host = home.host(), AddressScope(host: host) == .local,
                  // Written back as it was, brackets and all.
                  var parts = URLComponents(url: home, resolvingAgainstBaseURL: false)
            else { continue }
            parts.port = server.kind.usualPort
            parts.path = ""
            parts.query = nil
            parts.fragment = nil
            guard let url = parts.url, url != server.baseURL else { continue }
            return url
        }
        return nil
    }

    // MARK: - Words

    /// The value on the At home row of a server's page.
    public static func summary(saved: URL?, isReachedDirectly: Bool) -> String {
        if saved != nil { return CoreStrings.text("Saved") }
        return isReachedDirectly ? CoreStrings.text("Not needed here") : CoreStrings.text("Not set")
    }

    /// Said in place of the field while no address is wanted.
    public static var notNeeded: String {
        CoreStrings.text("On this network your server is already reached directly. You only need an address here if you use a different one at home.")
    }

    /// The offer of `suggestion`, as an address with no trailing slash.
    public static func offer(of suggestion: URL) -> String {
        CoreStrings.text("Try \(suggestion.absoluteString)")
    }

    /// Under the offer after Use this, when the server was not there.
    public static var nothingAnswered: String {
        CoreStrings.text("Nothing answered there just now.")
    }
}

extension HomeAddressForm {
    /// Use this, on a suggested address: **saved only when the server
    /// answers there**, since the listener did not type it. Anything else
    /// saves nothing and says so. A typed address with a scheme may still be
    /// kept unanswered (`save`); a guess may not.
    @MainActor
    public static func use(_ suggestion: URL, on servers: ServerStore, for id: UUID, kind: ServerKind) async -> Outcome {
        guard await servers.askHome(suggestion, kind, nil) == .server else {
            return .failed(HomeAddressAdvice.nothingAnswered)
        }
        do {
            let isInUse = try await servers.setHomeAddress(suggestion, for: id, answered: .server)
            return isInUse ? .inUse : .kept
        } catch {
            return .failed(HomeAddressAdvice.nothingAnswered)
        }
    }
}
