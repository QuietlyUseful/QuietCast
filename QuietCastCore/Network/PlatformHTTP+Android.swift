#if os(Android)
import Foundation
import FoundationNetworking
import Android
import Synchronization

/// The HTTP transport port's Android half, over swift-corelibs-foundation's
/// `URLSession` (libcurl underneath).
///
/// **No certificate pinning yet.** Corelibs Foundation never hands a delegate
/// a server-trust challenge ("does not support methods of authentication that
/// rely on the Darwin Security framework"), so a self-signed server fails its
/// handshake as untrusted, pinned or not, and the setup screen has no
/// fingerprint to offer. That fails closed, never open. Pinning is phase 3
/// (docs/android/shared-code.md §8).
///
/// Nor are there `tlsMinimumSupportedProtocolVersion` or a writable
/// `waitsForConnectivity` here: libcurl's own floor applies, and a request on
/// a network that is still settling fails rather than waits.
public enum PlatformHTTP {
    static let systemName = "Android"

    static func configure(_ configuration: URLSessionConfiguration, for policy: HTTPTransportPolicy) {}

    /// The app's own transport and certificate inspector, installed by the
    /// bridge at startup (phase 3): OkHttp, which can pin, refuse TLS below
    /// 1.2 and say a certificate is untrusted, none of which corelibs
    /// Foundation can. Until it is installed, and in the shared tests, which
    /// run with no JVM, requests go through `URLSessionTransport`.
    public static func install(
        transport: @escaping @Sendable (HTTPTransportPolicy) -> any HTTPTransport,
        inspector: @escaping @Sendable (URL) async -> UntrustedCertificateInfo?
    ) {
        installed.withLock { $0 = (transport, inspector) }
    }

    private static let installed = Mutex<(
        transport: (@Sendable (HTTPTransportPolicy) -> any HTTPTransport)?,
        inspector: (@Sendable (URL) async -> UntrustedCertificateInfo?)?
    )>((nil, nil))

    /// A transport over test stand-ins (`protocolClasses`) is always the
    /// built-in one: the stand-ins are `URLProtocol`s.
    static func makeTransport(_ policy: HTTPTransportPolicy) -> any HTTPTransport {
        guard policy.protocolClasses == nil, let make = installed.withLock({ $0.transport }) else {
            return URLSessionTransport(policy)
        }
        return make(policy)
    }

    static func inspectCertificate(url: URL) async -> UntrustedCertificateInfo? {
        guard let inspector = installed.withLock({ $0.inspector }) else { return nil }
        return await inspector(url)
    }

    /// The rule iOS ships (`NSAllowsLocalNetworking` and nothing else): plain
    /// HTTP to a local address only, enforced by the installed transport as
    /// App Transport Security enforces it on iOS. Android has no `Info.plist`
    /// to read it from.
    static let plaintextPolicy = PlaintextPolicy(infoDictionary: [
        "NSAppTransportSecurity": ["NSAllowsLocalNetworking": true]
    ])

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

    /// Unknown on Android: nothing there asks (`HomeAddressAdvice` is the
    /// iPhone's page), and "unknown" is never read as "reached directly".
    static func resolvedAddresses(of host: String) -> [String]? { nil }
}
#endif
