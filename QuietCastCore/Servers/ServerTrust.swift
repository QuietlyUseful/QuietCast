import CryptoKit
import Foundation

/// TLS trust evaluation for self-hosted servers.
///
/// Home servers very often present a self-signed certificate, and the naive fix
/// — returning `.useCredential` for every challenge — disables certificate
/// validation for the whole app, including any request that later goes to the
/// public internet. That is not done here at any point.
///
/// Instead: standard evaluation runs first. If it passes, we are done. If it
/// fails and the user has explicitly pinned this server's certificate
/// fingerprint, the leaf is compared against that pin and accepted only on an
/// exact match. A server with no pin that fails evaluation is rejected, and the
/// setup flow shows the fingerprint so the user can decide deliberately.
final class ServerTrustEvaluator: NSObject, URLSessionDelegate, Sendable {
    /// The pin to apply to a given host and port, or `nil` for "none recorded:
    /// use default validation".
    ///
    /// A closure rather than a fixed host/fingerprint pair so the same
    /// evaluation logic can serve two callers with different questions:
    /// `ServerHTTPClient`, which knows exactly one server and must never apply
    /// its pin to any other host, and `PinnedURLSession`, which fetches cover
    /// art from **whichever** of the user's servers owns it and has to look the
    /// pin up per request. Duplicating the constant-time comparison and the
    /// leaf-fingerprint extraction for the second caller is how one of them
    /// eventually drifts from the other.
    private let pinForScope: @Sendable (PinScope) -> String?
    /// Whether a redirect may leave the host it started on. See
    /// `RedirectPolicy`.
    let allowsCrossHostRedirects: Bool

    init(
        allowsCrossHostRedirects: Bool = true,
        pinForScope: @escaping @Sendable (PinScope) -> String?
    ) {
        self.allowsCrossHostRedirects = allowsCrossHostRedirects
        self.pinForScope = pinForScope
    }

    /// The single-server case: a pin that applies to exactly one host and
    /// port, and redirects that may not leave it, because this client carries
    /// the listener's credentials.
    convenience init(pinnedFingerprint: String?, expectedScope: PinScope?) {
        self.init(allowsCrossHostRedirects: false) { scope in
            // Never apply a pin to an address it was not recorded for. `PinScope`
            // compares the host in lower case: a host is not case sensitive,
            // and the one typed into the address field need not match the one
            // the challenge names.
            scope == expectedScope ? pinnedFingerprint : nil
        }
    }

    /// The pin that would be applied to `scope`. For the tests.
    func pin(for scope: PinScope) -> String? { pinForScope(scope) }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let (disposition, credential) = Self.disposition(for: challenge, pin: pinForScope)
        completionHandler(disposition, credential)
    }

    /// How to answer a TLS challenge: the one rule every session in the app
    /// follows, the background download session and the pinned stream loader
    /// included, so no copy of it can drift from the others.
    ///
    /// **A certificate that is not accepted goes back to the system's own
    /// handling, which refuses it; it is never cancelled.** This answered
    /// `.cancelAuthenticationChallenge`, and a cancelled challenge fails its
    /// task with `NSURLErrorCancelled` (-999), not a certificate error
    /// (measured, 2026-10-04: -999 for a cancel, -1202
    /// `serverCertificateUntrusted` for default handling, against a
    /// self-signed server on this Mac and in the Simulator). So a self-signed
    /// server reached the setup screen as "Cancelled.": the
    /// `.untrustedCertificate` the screen waits for, to show the fingerprint
    /// and offer to trust it, never arrived, and the pinning flow this file
    /// exists for could not be reached. A pinned certificate that had changed
    /// (renewed, or someone in the middle) was a silent "cancelled" too, which
    /// half the app treats as nothing to report. Default handling evaluates
    /// the same trust the line above just refused, so it cannot accept
    /// anything this did not.
    static func disposition(
        for challenge: URLAuthenticationChallenge,
        pin: (PinScope) -> String?
    ) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust
        else { return (.performDefaultHandling, nil) }

        // Standard evaluation first, always. A pin is only ever consulted for a
        // certificate the system has already refused.
        if SecTrustEvaluateWithError(trust, nil) {
            return (.useCredential, URLCredential(trust: trust))
        }

        guard let pinnedFingerprint = pin(PinScope(protectionSpace: challenge.protectionSpace)),
              let presented = Self.leafFingerprint(of: trust),
              Self.constantTimeEquals(presented, pinnedFingerprint)
        else { return (.performDefaultHandling, nil) }

        return (.useCredential, URLCredential(trust: trust))
    }

    /// SHA-256 of the leaf certificate, formatted as colon-separated uppercase
    /// hex — the same shape `openssl x509 -fingerprint -sha256` prints, so a
    /// user can compare it against their server by eye.
    static func leafFingerprint(of trust: SecTrust) -> String? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first
        else { return nil }
        return fingerprint(of: leaf)
    }

    static func fingerprint(of certificate: SecCertificate) -> String {
        let data = SecCertificateCopyData(certificate) as Data
        let digest = SHA256.hash(data: data)
        return digest
            .map { String(format: "%02X", $0) }
            .joined(separator: ":")
    }

    /// Compares without an early exit on first mismatch.
    ///
    /// The timing signal here is small, but a fingerprint comparison is exactly
    /// the place where constant time costs nothing and is simply correct.
    static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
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

    /// The app's own policy.
    public static let app = PlaintextPolicy(infoDictionary: Bundle.main.infoDictionary ?? [:])

    init(infoDictionary: [String: Any]) {
        let settings = infoDictionary["NSAppTransportSecurity"] as? [String: Any] ?? [:]
        let fineGrained = ["NSAllowsLocalNetworking", "NSAllowsArbitraryLoadsForMedia", "NSAllowsArbitraryLoadsInWebContent"]
            .contains { settings[$0] as? Bool == true }
        allowsLocalNetworking = settings["NSAllowsLocalNetworking"] as? Bool ?? false
        allowsArbitraryLoads = (settings["NSAllowsArbitraryLoads"] as? Bool ?? false) && !fineGrained
        var domains: [String: Bool] = [:]
        for (name, value) in settings["NSExceptionDomains"] as? [String: [String: Any]] ?? [:]
        where value["NSExceptionAllowsInsecureHTTPLoads"] as? Bool == true {
            domains[name.lowercased()] = value["NSIncludesSubdomains"] as? Bool ?? false
        }
        insecureDomains = domains
    }

    /// Whether plain HTTP to `host` would be let through.
    public func allowsPlaintext(to host: String) -> Bool {
        if allowsArbitraryLoads { return true }
        var name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if name.hasSuffix(".") { name.removeLast() }
        for (domain, subdomains) in insecureDomains where name == domain || (subdomains && name.hasSuffix(".\(domain)")) {
            return true
        }
        return allowsLocalNetworking && Self.isLocalToTransportSecurity(name)
    }

    /// What `NSAllowsLocalNetworking` counts as local, as measured.
    static func isLocalToTransportSecurity(_ name: String) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, name, &v4) == 1 {
            let bytes = withUnsafeBytes(of: v4.s_addr) { Array($0) }
            return isPrivateIPv4(bytes[0], bytes[1])
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, name, &v6) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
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

    /// The scope of an IP literal, or `nil` for a name. Parsed by
    /// `inet_pton`, not by matching text, so `::ffff:192.168.1.2` and every
    /// spelling of an IPv6 address are read for what they are.
    private static func literal(_ host: String) -> AddressScope? {
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            let bytes = withUnsafeBytes(of: v4.s_addr) { Array($0) }
            return ipv4(bytes[0], bytes[1])
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, host, &v6) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: v6) { Array($0) }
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
}

/// Fetches a server's certificate fingerprint without trusting it.
///
/// Used only to *show* the user what is being presented. Nothing is trusted as a
/// result of this call.
final class CertificateInspector: NSObject, URLSessionDelegate, @unchecked Sendable {
    private var captured: UntrustedCertificateInfo?

    func inspect(url: URL, timeout: TimeInterval = 10) async -> UntrustedCertificateInfo? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        // The same floor as the connection that would use the pin, so a server
        // that cannot meet it is not offered a pin that could never be used.
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        _ = try? await session.data(for: request)
        return captured
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust,
           let fingerprint = ServerTrustEvaluator.leafFingerprint(of: trust) {
            captured = UntrustedCertificateInfo(
                host: challenge.protectionSpace.host,
                fingerprintSHA256: fingerprint
            )
        }
        // Still refuse the connection — this only reads what was offered.
        completionHandler(.cancelAuthenticationChallenge, nil)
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

    /// A redirect that is allowed, with nothing of the listener's left on it
    /// once it leaves the server it started on.
    ///
    /// **Allowing another host was only safe while nothing secret travelled in
    /// a header.** `RedirectPolicy.allows` lets cover art and downloads follow
    /// a redirect elsewhere, because their credential was in the URL and a
    /// redirect does not copy a query. Foundation *does* copy the headers
    /// (`HostileServerTests`), and an Audiobookshelf cover is now signed with
    /// an `Authorization` header rather than a token in its URL, so that header
    /// has to come off here or it goes to the other host. And a query does
    /// travel when the server itself puts it in `Location`, which a proxy
    /// rewriting `$request_uri` to another host does: so the credentials the
    /// original request sent are taken back out of the new URL too. Only those:
    /// a CDN's own `token` on its own URL is its business.
    public static func stripped(_ next: URLRequest, leaving original: URLRequest?) -> URLRequest {
        guard ServerOrigin.origin(of: next.url) != ServerOrigin.origin(of: original?.url) else { return next }
        var request = next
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

extension ServerTrustEvaluator: URLSessionTaskDelegate {
    /// The same answer, for the challenges a session hands to the task.
    ///
    /// **`URLSession.bytes(for:)` never calls the session-level method.** It
    /// sends a server-trust challenge to this one, and with nothing here it
    /// fell back to default handling: measured on this Mac, the session-level
    /// method was called once for `data(for:)` and for a plain data task, and
    /// not at all for `bytes(for:)`, which failed with -1202.
    /// `ServerHTTPClient` has read every response through `bytes(for:)` since
    /// responses were capped (forensic audit H3), so from then on every pin
    /// was ignored, and a server whose certificate the listener had pinned
    /// could not be reached at all.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let (disposition, credential) = Self.disposition(for: challenge, pin: pinForScope)
        completionHandler(disposition, credential)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let allowed = RedirectPolicy.allows(
            from: task.originalRequest?.url,
            to: request.url,
            crossHost: allowsCrossHostRedirects
        )
        if !allowed {
            // The host only, and hashed: it is somewhere the listener's own
            // server pointed at, and that is theirs.
            ServerLog.http.error(
                "Refused a redirect to \(request.url?.host() ?? "?", privacy: .private(mask: .hash))"
            )
        }
        // `nil` refuses it: the task completes with the 3xx itself, which
        // `ServerHTTPClient.data(for:)` reports as a refusal.
        completionHandler(allowed ? RedirectPolicy.stripped(request, leaving: task.originalRequest) : nil)
    }
}
