import Foundation

/// Compares a presented certificate's fingerprint with a pin, without an
/// early exit on the first mismatch.
///
/// The timing signal here is small, but a fingerprint comparison is exactly
/// the place where constant time costs nothing and is simply correct.
enum CertificatePin {
    static func matches(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.uppercased().utf8)
        let right = Array(rhs.uppercased().utf8)
        guard left.count == right.count else { return false }
        var difference: UInt8 = 0
        for index in left.indices {
            difference |= left[index] ^ right[index]
        }
        return difference == 0
    }
}

/// Where a certificate pin applies: one host, in lower case, on one port.
///
/// **A pin used to be filed under the host alone**, and two servers on one
/// machine is the ordinary self-hosted layout: Navidrome on `nas.local:4533`,
/// Audiobookshelf on `nas.local:13378`, each with a self-signed certificate of
/// its own. `PinnedHosts` kept one of the two fingerprints and dropped the
/// other, so the second server's covers failed their pin. A certificate
/// belongs to whatever answers on a port, so that is the scope.
public struct PinScope: Hashable, Sendable {
    public let host: String
    public let port: Int

    public init(host: String, port: Int) {
        // An IPv6 literal arrives with its brackets from some APIs and
        // without them from others.
        self.host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        self.port = port
    }

    /// The scope of an address: its host, and its port or the scheme's default.
    public init?(url: URL) {
        guard let host = url.host(), !host.isEmpty, let port = ServerOrigin.effectivePort(url) else { return nil }
        self.init(host: host, port: port)
    }

    /// The scope a TLS challenge names. A protection space with no port is
    /// the scheme's default, which for a TLS challenge is HTTPS.
    init(protectionSpace: URLProtectionSpace) {
        let port = protectionSpace.port > 0 ? protectionSpace.port : 443
        self.init(host: protectionSpace.host, port: port)
    }
}

/// What is wrong with the transport an address asks for.
///
/// A bare host name is coerced to `https` (`ServerStore.parseBaseURL`), so the
/// only way to reach plaintext is to type `http://` — but typing it was silently
/// honoured, and Audiobookshelf sign-in **posts the password in the request
/// body**. Anyone on the same network reads it. A self-hosted app cannot refuse
/// plaintext outright, because a LAN server with no certificate is the ordinary
/// case; what it must not do is take the downgrade without saying so.
public enum TransportWarning: Equatable, Sendable {
    /// `http://` to an address that leaves the building.
    case plaintextOverTheInternet(host: String)
    /// `http://` to `.local`, `localhost`, a home suffix, a single-label name
    /// or a private IP range.
    case plaintextOnLocalNetwork(host: String)
    /// `http://` to an address App Transport Security will not let the app
    /// reach in plain text, so connecting cannot work at all. See
    /// `PlaintextPolicy`: measured, iOS allows plain HTTP only to private IP
    /// addresses, `.local`, `localhost` and single-label names, and refuses
    /// Tailscale's range, `.lan`, `.home.arpa`, `.internal` and anything public.
    case plaintextRefused(host: String)
    /// `http://` to a Tailscale address: `100.64.0.0/10` or a `.ts.net` name.
    ///
    /// Its own case because both of the others would be wrong about it. Over
    /// a tailnet the traffic is encrypted end to end by WireGuard, so telling
    /// a listener their password crosses the internet in the clear was false,
    /// and said in red to the people most likely to know it was false. But the
    /// same range is the shared address space carrier-grade NAT uses, where
    /// nothing is encrypted, so it is not simply "fine" either.
    case plaintextOverTailnet(host: String)

    /// Through Core's catalogue: these were plain Swift strings, so the
    /// warning was English in every language the app ships in.
    public var title: String {
        switch self {
        case .plaintextOverTheInternet, .plaintextOnLocalNetwork:
            CoreStrings.text("This connection isn't encrypted")
        case .plaintextOverTailnet:
            CoreStrings.text("Encrypted only if this is Tailscale")
        case .plaintextRefused:
            CoreStrings.text("iOS won't connect to this over http://")
        }
    }

    public var detail: String {
        switch self {
        case let .plaintextOverTheInternet(host):
            CoreStrings.text("\(host) was entered as http://, and it isn't a local address. Your password and everything you listen to would cross the internet in the clear. Use https:// if your server has a certificate.")
        case let .plaintextOnLocalNetwork(host):
            CoreStrings.text("\(host) was entered as http://, so nothing is encrypted between this device and your server. On your own network that is usually acceptable; anyone else on it can read your password.")
        case let .plaintextOverTailnet(host):
            CoreStrings.text("\(host) was entered as http://. If it's a Tailscale address, Tailscale encrypts everything between your devices. If it isn't, nothing is encrypted between this device and your server.")
        case let .plaintextRefused(host):
            PlaintextPolicy.refusalText(host: host)
        }
    }

    /// Whether this is the kind that should stop someone rather than inform them.
    public var isSevere: Bool {
        switch self {
        case .plaintextOverTheInternet, .plaintextRefused: true
        case .plaintextOnLocalNetwork, .plaintextOverTailnet: false
        }
    }
}

/// Classifies what an address is asking for, so the setup screen can say it.
///
/// Returns `nil` for anything over TLS, which is the case a user never needs to
/// be told about.
///
/// - Parameter policy: what App Transport Security allows, read from the app's
///   own `Info.plist` unless a test says otherwise. An address it refuses is
///   reported as refused before anything else: there is no point warning that
///   a connection is unencrypted when it cannot be made at all.
public func transportWarning(for url: URL, policy: PlaintextPolicy = .app) -> TransportWarning? {
    guard url.scheme?.lowercased() == "http", let host = url.host() else { return nil }
    if !policy.allowsPlaintext(to: host) { return .plaintextRefused(host: host) }
    switch AddressScope(host: host) {
    case .local: return .plaintextOnLocalNetwork(host: host)
    case .tailnet: return .plaintextOverTailnet(host: host)
    case .internet: return .plaintextOverTheInternet(host: host)
    }
}

/// What App Transport Security lets the app reach over plain HTTP, read from
/// the app's own `Info.plist` so it stays true whatever is chosen there.
///
/// **Measured, not assumed** (pre-submission hardening R3, `TransportSecurityTests`,
/// iOS 27 Simulator, 2026-10-05). With `NSAllowsLocalNetworking` and nothing
/// else, which is what the app ships, both `URLSession` and `AVPlayer` allow
/// plain HTTP to private IPv4 (10/8, 172.16/12, 192.168/16), link-local
/// 169.254/16, loopback, IPv6 unique-local, link-local and loopback, an IPv4
/// private address written as IPv6, `localhost`, single-label names and
/// `.local`; they refuse everything else, which includes Tailscale's
/// 100.64.0.0/10 and `.ts.net` names, `.lan`, `.home.arpa`, `.internal` and
/// `.localdomain`. So a home name that is local to the listener can still be
/// one iOS will not reach in the clear, and the setup screen says so.
///
/// Apple's rule on combining keys is followed too: `NSAllowsArbitraryLoads` is
/// ignored when `NSAllowsLocalNetworking` (or either of the other two
/// fine-grained keys) is present.
public struct PlaintextPolicy: Sendable {
    let allowsArbitraryLoads: Bool
    let allowsLocalNetworking: Bool
    /// Exception domains that allow insecure loads, with whether each covers
    /// its subdomains.
    let insecureDomains: [String: Bool]
    /// Exception "domains" that are an address or a range of them
    /// (`100.64.0.0/10`), which iOS has taken since 17: the address's bytes
    /// and how many leading bits must match.
    let insecureRanges: [(bytes: [UInt8], prefix: Int)]

    /// The app's own policy.
    public static var app: PlaintextPolicy { PlatformHTTP.plaintextPolicy }

    init(infoDictionary: [String: Any]) {
        let settings = infoDictionary["NSAppTransportSecurity"] as? [String: Any] ?? [:]
        let fineGrained = ["NSAllowsLocalNetworking", "NSAllowsArbitraryLoadsForMedia", "NSAllowsArbitraryLoadsInWebContent"]
            .contains { settings[$0] as? Bool == true }
        allowsLocalNetworking = settings["NSAllowsLocalNetworking"] as? Bool ?? false
        allowsArbitraryLoads = (settings["NSAllowsArbitraryLoads"] as? Bool ?? false) && !fineGrained
        var domains: [String: Bool] = [:]
        var ranges: [(bytes: [UInt8], prefix: Int)] = []
        for (name, value) in settings["NSExceptionDomains"] as? [String: [String: Any]] ?? [:]
        where value["NSExceptionAllowsInsecureHTTPLoads"] as? Bool == true {
            if let range = Self.range(name) {
                ranges.append(range)
            } else {
                domains[name.lowercased()] = value["NSIncludesSubdomains"] as? Bool ?? false
            }
        }
        insecureDomains = domains
        insecureRanges = ranges
    }

    /// An exception written as an address (`192.0.2.7`) or a range of them
    /// (`100.64.0.0/10`), or nil for a name.
    static func range(_ key: String) -> (bytes: [UInt8], prefix: Int)? {
        let parts = key.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count <= 2, let bytes = PlatformHTTP.addressBytes(String(parts[0])) else { return nil }
        guard parts.count == 2 else { return (bytes, bytes.count * 8) }
        guard let prefix = Int(parts[1]), (0...bytes.count * 8).contains(prefix) else { return nil }
        return (bytes, prefix)
    }

    /// Whether `address` is inside one of the excepted ranges: same family,
    /// and the range's leading bits.
    private func isInAnExceptedRange(_ address: [UInt8]) -> Bool {
        insecureRanges.contains { range in
            guard range.bytes.count == address.count else { return false }
            let whole = range.prefix / 8, rest = range.prefix % 8
            guard address[..<whole].elementsEqual(range.bytes[..<whole]) else { return false }
            guard rest > 0 else { return true }
            let mask = UInt8(truncatingIfNeeded: 0xFF << (8 - rest))
            return address[whole] & mask == range.bytes[whole] & mask
        }
    }

    /// Whether plain HTTP to `host` would be let through.
    public func allowsPlaintext(to host: String) -> Bool {
        if allowsArbitraryLoads { return true }
        var name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if name.hasSuffix(".") { name.removeLast() }
        if let address = PlatformHTTP.addressBytes(name), isInAnExceptedRange(address) { return true }
        for (domain, subdomains) in insecureDomains where name == domain || (subdomains && name.hasSuffix(".\(domain)")) {
            return true
        }
        return allowsLocalNetworking && Self.isLocalToTransportSecurity(name)
    }

    /// What `NSAllowsLocalNetworking` counts as local, as measured.
    static func isLocalToTransportSecurity(_ name: String) -> Bool {
        if let bytes = PlatformHTTP.addressBytes(name), bytes.count == 4 {
            return isPrivateIPv4(bytes[0], bytes[1])
        }
        if let bytes = PlatformHTTP.addressBytes(name), bytes.count == 16 {
            if bytes[0..<15].allSatisfy({ $0 == 0 }), bytes[15] == 1 { return true }             // ::1
            if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF {     // ::ffff:a.b.c.d
                return isPrivateIPv4(bytes[12], bytes[13])
            }
            return bytes[0] & 0xFE == 0xFC || (bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80)     // fc00::/7, fe80::/10
        }
        return name == "localhost" || name.hasSuffix(".local") || (!name.isEmpty && !name.contains("."))
    }

    private static func isPrivateIPv4(_ first: UInt8, _ second: UInt8) -> Bool {
        switch first {
        case 10, 127: true
        case 172: (16...31).contains(second)
        case 192: second == 168
        case 169: second == 254
        default: false
        }
    }

    /// What to say when iOS will not, or did not, connect in plain text: the
    /// one sentence for the setup screen's warning and for the error.
    static func refusalText(host: String) -> String {
        CoreStrings.text("\(host) isn't on your own network as far as iOS is concerned, so iOS won't connect to it over plain http://. Use https://, for example through a reverse proxy or Tailscale's own HTTPS certificates, or your server's local IP address, such as 192.168.1.10.")
    }
}

/// Where an address leads: the local network, a Tailscale network, or the
/// internet.
///
/// Deliberately conservative: anything not *recognisably* local is treated as
/// the internet, because being warned about a home server is a smaller cost than
/// not being warned about a public one.
enum AddressScope: Equatable {
    case local
    case tailnet
    case internet

    /// Suffixes that resolve only on a local network: mDNS (`.local`), the
    /// names routers hand out (`.lan`, `.home`, `.localdomain`), RFC 8375's
    /// `.home.arpa`, and `.internal`, which ICANN reserved for private use.
    static let localSuffixes = ["local", "localhost", "lan", "home", "home.arpa", "internal", "localdomain"]

    init(host: String) {
        var name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        // A fully qualified name may end in a dot.
        if name.hasSuffix(".") { name.removeLast() }

        if let literal = Self.literal(name) {
            self = literal
        } else if name == "localhost" || Self.localSuffixes.contains(where: { name.hasSuffix(".\($0)") }) {
            self = .local
        } else if name.hasSuffix(".ts.net") {
            self = .tailnet
        } else if !name.isEmpty, !name.contains("."), !name.contains(":") {
            // A single label (`nas`, `navidrome`) is resolved by the local
            // network's own DNS or a search domain, never on the internet.
            self = .local
        } else {
            self = .internet
        }
    }

    /// The scope of an IP literal, or `nil` for a name
    /// (`PlatformHTTP.addressBytes`).
    private static func literal(_ host: String) -> AddressScope? {
        guard let bytes = PlatformHTTP.addressBytes(host) else { return nil }
        if bytes.count == 4 { return ipv4(bytes[0], bytes[1]) }
        if bytes[0..<15].allSatisfy({ $0 == 0 }), bytes[15] == 1 { return .local }            // ::1
        if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF {      // ::ffff:a.b.c.d
            return ipv4(bytes[12], bytes[13])
        }
        if bytes[0..<6] == [0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0] { return .tailnet }           // Tailscale's fd7a:115c:a1e0::/48
        if bytes[0] & 0xFE == 0xFC { return .local }                                            // fc00::/7, unique local
        if bytes[0] == 0xFE, bytes[1] & 0xC0 == 0x80 { return .local }                          // fe80::/10, link local
        return .internet
    }

    private static func ipv4(_ first: UInt8, _ second: UInt8) -> AddressScope {
        switch first {
        case 10, 127: .local
        case 192: second == 168 ? .local : .internet
        case 172: (16...31).contains(second) ? .local : .internet
        case 169: second == 254 ? .local : .internet                                            // link local
        case 100: (64...127).contains(second) ? .tailnet : .internet                            // 100.64.0.0/10
        default: .internet
        }
    }
}

/// Result of probing a server whose certificate does not validate.
///
/// The setup flow uses this to show the user what they would be trusting, rather
/// than offering a bare "trust anyway" switch.
public struct UntrustedCertificateInfo: Equatable, Sendable {
    public let host: String
    public let fingerprintSHA256: String

    public init(host: String, fingerprintSHA256: String) {
        self.host = host
        self.fingerprintSHA256 = fingerprintSHA256
    }
}

/// Which redirects a session may follow.
///
/// **Every redirect used to be followed**, because nothing implemented
/// `willPerformHTTPRedirection`. Measured with a staged server
/// (`HostileServerTests`): a 302 from the listener's server to another host was
/// followed with the request's headers, Audiobookshelf's bearer token among
/// them, and a 301 from HTTPS to HTTP was followed in the clear. A misconfigured
/// reverse proxy is enough to cause either; nothing about it needs a malicious
/// server.
public enum RedirectPolicy {
    /// - Parameters:
    ///   - original: where the request was first sent. Compared against rather
    ///     than the previous hop, so a chain cannot launder a change of host
    ///     one step at a time.
    ///   - crossHost: whether another host is acceptable at all. False for a
    ///     client that carries credentials; true for cover art and downloads,
    ///     which may be served from elsewhere. What they carry is taken off by
    ///     `stripped(_:leaving:)` before the request goes anywhere else.
    public static func allows(from original: URL?, to next: URL?, crossHost: Bool) -> Bool {
        guard let original, let next,
              let fromScheme = original.scheme?.lowercased(),
              let toScheme = next.scheme?.lowercased()
        else { return false }
        // Never down to plain text, whoever the host is.
        if fromScheme == "https", toScheme != "https" { return false }
        guard ["http", "https"].contains(toScheme) else { return false }
        if crossHost { return true }
        return original.host()?.lowercased() == next.host()?.lowercased()
            && effectivePort(original) == effectivePort(next)
    }

    private static func effectivePort(_ url: URL) -> Int? {
        ServerOrigin.effectivePort(url)
    }

    /// The request to follow a redirect with, or `nil` to refuse it: the one
    /// answer every session gives, so no copy of it can drift.
    public static func follow(_ next: URLRequest, from original: URLRequest?, crossHost: Bool) -> URLRequest? {
        guard allows(from: original?.url, to: next.url, crossHost: crossHost) else {
            // The host only, and hashed: it is somewhere the listener's own
            // server pointed at, and that is theirs.
            ServerLog.http.error(
                "Refused a redirect to \(next.url?.host() ?? "?", privacy: .private(mask: .hash))"
            )
            return nil
        }
        return stripped(next, leaving: original)
    }

    /// A redirect that is allowed, with nothing of the listener's left on it
    /// once it leaves the server it started on.
    ///
    /// **Allowing another host was only safe while nothing secret travelled in
    /// a header.** `RedirectPolicy.allows` lets cover art and downloads follow
    /// a redirect elsewhere, because their credential was in the URL and a
    /// redirect does not copy a query. Android's Foundation *does* copy the
    /// headers, `Authorization` included, to any host (measured against a real
    /// server, `HTTPTransportTests`, 2026-10-17; Apple's drops that one header
    /// on every redirect but copies the others it was given), and an
    /// Audiobookshelf cover is now signed with an `Authorization` header rather
    /// than a token in its URL, so that header has to come off here or it goes
    /// to the other host. And a query does
    /// travel when the server itself puts it in `Location`, which a proxy
    /// rewriting `$request_uri` to another host does: so the credentials the
    /// original request sent are taken back out of the new URL too. Only those:
    /// a CDN's own `token` on its own URL is its business.
    public static func stripped(_ next: URLRequest, leaving original: URLRequest?) -> URLRequest {
        guard ServerOrigin.origin(of: next.url) != ServerOrigin.origin(of: original?.url) else { return next }
        // The listener's own headers too (1.4, F12): a gateway's service
        // token is as much theirs as the sign-in, and Foundation copies it.
        var request = RequestHeaders.shared.removed(from: next, sentTo: original?.url)
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        request.setValue(nil, forHTTPHeaderField: "Cookie")
        guard let url = request.url,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.percentEncodedQueryItems,
              let sentURL = original?.url
        else { return request }
        let sent = Set(
            (URLComponents(url: sentURL, resolvingAgainstBaseURL: false)?.percentEncodedQueryItems ?? [])
                .filter { CredentialRedaction.queryNames.contains($0.name) }
        )
        let kept = items.filter { !sent.contains($0) }
        guard kept.count != items.count else { return request }
        components.percentEncodedQueryItems = kept.isEmpty ? nil : kept
        request.url = components.url ?? url
        return request
    }
}
