#if canImport(Darwin)
import Foundation
import Security

/// The HTTP transport port's Apple half: TLS trust through `SecTrust`, and the
/// connection settings only Apple's `URLSession` has.
enum PlatformHTTP {
    /// For the `User-Agent`, so a server's administrator knows what asked.
    static let systemName = "iOS"

    static func configure(_ configuration: URLSessionConfiguration, for policy: HTTPTransportPolicy) {
        // Already the floor on iOS 27, and said here rather than relied on:
        // `NSAllowsLocalNetworking` lifts App Transport Security's own TLS
        // requirements for a LAN address, which is most home servers.
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        configuration.waitsForConnectivity = policy.waitsForConnectivity
    }

    /// The transport every request goes through (`HTTPTransport`).
    static func makeTransport(_ policy: HTTPTransportPolicy) -> any HTTPTransport {
        URLSessionTransport(policy)
    }

    /// What App Transport Security lets through in plain text, from the app's
    /// own `Info.plist`.
    static var plaintextPolicy: PlaintextPolicy {
        PlaintextPolicy(infoDictionary: Bundle.main.infoDictionary ?? [:])
    }

    /// The certificate a server presents, read without trusting it.
    static func inspectCertificate(url: URL) async -> UntrustedCertificateInfo? {
        await CertificateInspector().inspect(url: url)
    }

    /// An IP literal's bytes, 4 or 16, or `nil` for a name. Parsed by
    /// `inet_pton`, not by matching text, so `::ffff:192.168.1.2` and every
    /// spelling of an IPv6 address are read for what they are.
    static func addressBytes(_ host: String) -> [UInt8]? {
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 { return withUnsafeBytes(of: v4.s_addr) { Array($0) } }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 { return withUnsafeBytes(of: v6) { Array($0) } }
        return nil
    }

    /// The addresses a name resolves to from where the phone is now, as
    /// text, or `nil` when it does not resolve (1.4, `HostResolver`).
    ///
    /// **Blocks**: `getaddrinfo` waits on the network. Never called on the
    /// main actor, and always under a time limit (`HostResolver.system`).
    /// It asks the resolver the phone already uses for the listener's own
    /// server's name, which is the question every request to it asks.
    static func resolvedAddresses(of host: String) -> [String]? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return nil }
        defer { freeaddrinfo(first) }
        var found: [String] = []
        var next: UnsafeMutablePointer<addrinfo>? = first
        while let info = next {
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(
                info.pointee.ai_addr, info.pointee.ai_addrlen, &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST
            ) == 0 {
                // A link-local address comes back as `fe80::1%en0`.
                let numeric = String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                let address = numeric.split(separator: "%").first.map(String.init) ?? ""
                if !address.isEmpty, !found.contains(address) { found.append(address) }
            }
            next = info.pointee.ai_next
        }
        return found.isEmpty ? nil : found
    }
}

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
///
/// The pin comes from `HTTPTransportPolicy.pin`, a closure rather than a fixed
/// host and fingerprint, so one rule serves `ServerHTTPClient`, which knows
/// exactly one server and must never apply its pin to any other host, and
/// `PinnedURLSession`, which fetches covers from **whichever** of the user's
/// servers owns them and looks the pin up per request.
enum ServerTrustEvaluator {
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
              CertificatePin.matches(presented, pinnedFingerprint)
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
        return Hashing.hex(Hashing.sha256(data), uppercase: true, separator: ":")
    }
}

extension TransportDelegate {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let (disposition, credential) = ServerTrustEvaluator.disposition(for: challenge, pin: policy.pin)
        completionHandler(disposition, credential)
    }

    /// The same answer, for the challenges a session hands to the task.
    ///
    /// **A task can be sent its server-trust challenge here and never at the
    /// session level.** Measured on this Mac: `bytes(for:)` called only this
    /// one, and with nothing here it fell back to default handling, so every
    /// pin was ignored and a pinned server could not be reached at all. Both
    /// are answered alike, so which one a session calls does not matter.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let (disposition, credential) = ServerTrustEvaluator.disposition(for: challenge, pin: policy.pin)
        completionHandler(disposition, credential)
    }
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
#endif
