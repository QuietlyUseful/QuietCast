import Foundation

/// Asks an address whether the listener's server is there, without saying who
/// is asking.
///
/// A server with a home address and another for everywhere else (1.4) is
/// reached by the home one whenever it answers. **The question carries no
/// sign-in**: a private address such as `192.168.1.10` is somebody else's
/// machine on somebody else's network, a hotel's or an office's, and a
/// request signed for the listener's server would hand its sign-in to
/// whatever is there. So the address is asked something any server of its
/// kind answers to anyone, and only an answer **of that kind** counts: a
/// router's own page at the same address does not.
///
/// This is recognition, not proof. Over plain HTTP nothing can prove who
/// answered, with one address or with two, which is what the setup screen's
/// warning about plain HTTP is for; over HTTPS the certificate does, pinned or
/// public, exactly as for any other request.
public enum AddressProbe {
    public enum Answer: Equatable, Sendable {
        /// A server of the right kind answered.
        case server
        /// It presented a certificate neither the system nor a pin trusts.
        case untrustedCertificate
        /// Something answered, and it is not that kind of server.
        case somethingElse
        /// Nothing, in the time allowed.
        case nothing
    }

    /// How long a home address has to answer. One on the same network
    /// answers in a few hundredths of a second; one that is not there never
    /// does, and everything waits behind this, so it is short.
    public static let patience: Duration = .seconds(2)

    /// What is asked: each kind's own "are you there", which needs no sign-in.
    static func request(to address: URL, as kind: ServerKind) -> URLRequest? {
        let url: URL?
        switch kind {
        case .navidrome:
            // Answered 200 with a `failed` envelope naming the missing
            // parameters: a Subsonic server, saying so.
            var components = URLComponents(url: address.appending(path: "rest/ping.view"), resolvingAgainstBaseURL: false)
            components?.queryItems = [
                URLQueryItem(name: "f", value: "json"),
                URLQueryItem(name: "v", value: "1.16.1"),
                URLQueryItem(name: "c", value: "QuietCast"),
            ]
            url = components?.url
        case .audiobookshelf:
            url = address.appending(path: "status")
        }
        return url.map { URLRequest(url: $0, cachePolicy: .reloadIgnoringLocalCacheData) }
    }

    /// Whether a body is that kind of server's answer.
    static func isAnswer(_ body: Data, status: Int, from kind: ServerKind) -> Bool {
        guard (200..<300).contains(status),
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { return false }
        switch kind {
        case .navidrome:
            return object["subsonic-response"] is [String: Any]
        case .audiobookshelf:
            // `app` since 2.x; `isInit` on every version that has `/status`.
            return (object["app"] as? String) == "audiobookshelf" || object["isInit"] is Bool
        }
    }

    /// Asks `address`. Never throws and never waits longer than `patience`.
    ///
    /// - Parameter pin: the certificate the listener trusts for this address,
    ///   if they recorded one.
    public static func ask(
        _ address: URL,
        as kind: ServerKind,
        pin: String? = nil,
        patience: Duration = AddressProbe.patience,
        protocolClasses: [AnyClass]? = nil
    ) async -> Answer {
        guard let request = request(to: address, as: kind) else { return .nothing }
        let scope = PinScope(url: address)
        let seconds = TimeInterval(patience.components.seconds) + 0.5
        var policy = HTTPTransportPolicy(
            pin: { pin != nil && $0 == scope ? pin : nil },
            // It carries nothing, and still must not be led elsewhere: what
            // answers has to be at the address the listener typed.
            allowsCrossHostRedirects: false,
            requestTimeout: seconds,
            resourceTimeout: seconds + 1,
            waitsForConnectivity: false
        )
        policy.protocolClasses = protocolClasses
        let transport = HTTPTransports.make(policy)
        defer { transport.invalidate() }
        let isPinned = pin != nil
        let answer = await AppServices.answer(within: patience) { () -> Answer in
            do {
                let (body, response) = try await transport.data(for: request, limit: 64 * 1024)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                return isAnswer(body, status: status, from: kind) ? .server : .somethingElse
            } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
                return .somethingElse
            } catch {
                switch ServerHTTPClient.translate(error, host: address.host() ?? "", pinned: isPinned) {
                case .untrustedCertificate, .certificateChanged: return .untrustedCertificate
                default: return .nothing
                }
            }
        }
        return answer ?? .nothing
    }
}
