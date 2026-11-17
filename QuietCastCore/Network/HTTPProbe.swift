#if DEBUG
import Foundation

/// The transport, tried against a real address, as a server's client would
/// try it, with what a listener would be told. Debug builds only: `qa
/// transport-check` runs a list of these on the Android emulator, which is how
/// the OkHttp adapter is held to the contract iOS meets (pinning, TLS 1.2 and
/// up, refused redirects, plain HTTP on the local network only, the size cap).
public enum HTTPProbe {
    /// One request through the platform's transport.
    ///
    /// - Parameters:
    ///   - pin: the fingerprint to pin for the address's host and port.
    ///   - asServer: a server's client (no redirect off the host), or the
    ///     covers' (redirects elsewhere allowed).
    public static func fetch(_ address: String, pin: String? = nil, asServer: Bool = true, limit: Int = 1_000_000) async -> String {
        guard let url = URL(string: address) else { return "bad address" }
        let scope = PinScope(url: url)
        let policy = HTTPTransportPolicy(
            pin: { pin != nil && $0 == scope ? pin : nil },
            allowsCrossHostRedirects: !asServer,
            requestTimeout: 15,
            resourceTimeout: 30
        )
        let transport = PlatformHTTP.makeTransport(policy)
        do {
            let (data, response) = try await transport.data(for: URLRequest(url: url), limit: limit)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return "status \(status), \(data.count) bytes, at \(response.url?.path() ?? "?")"
        } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
            return "refused: too large"
        } catch {
            let translated = ServerHTTPClient.translate(error, host: url.host() ?? "", pinned: pin != nil)
            return "refused: \(LogSafe.describe(translated)) (\((error as? URLError)?.code.rawValue ?? 0))"
        }
    }

    /// The certificate an address presents, as the setup screen would read it.
    public static func inspect(_ address: String) async -> String {
        guard let url = URL(string: address) else { return "" }
        return await PlatformHTTP.inspectCertificate(url: url)?.fingerprintSHA256 ?? ""
    }
}
#endif
