import CryptoKit
import Foundation

/// Query-parameter authentication for Subsonic / OpenSubsonic.
///
/// Two modes, in preference order:
///
/// 1. **API key** (`apiKey`), where the server advertises the OpenSubsonic
///    `apiKeyAuthentication` extension. The user's password never leaves their
///    server, and a key can be revoked without changing it.
/// 2. **Salted token** (`u` + `t` + `s`), the classic scheme. `t` is
///    `md5(password + salt)` with a fresh random salt per request.
///
/// MD5 is not a choice — the Subsonic protocol specifies it. It is used here
/// only as the protocol's challenge construction, never to store anything, and
/// the password is not recoverable from a single observed token without a
/// brute-force over the salt. It is still a weak scheme, which is exactly why
/// API-key auth is preferred whenever the server offers it.
///
/// Auth is in the query string rather than headers on purpose: `AVURLAsset` has
/// no supported way to send headers, so any URL the player must fetch has to
/// carry its own credentials. Keeping API calls and stream URLs on one scheme
/// avoids two auth paths that can disagree.
public enum SubsonicAuth: Sendable {

    /// Protocol version we claim. 1.16.1 covers everything the adapter uses and
    /// is old enough that every current Navidrome accepts it.
    public static let protocolVersion = "1.16.1"

    /// Client identifier, sent as `c`. Servers show this in session lists.
    public static let clientName = "QuietCast"

    public enum Mode: Hashable, Sendable {
        case apiKey(String)
        case saltedToken(username: String, password: String)
    }

    /// The query items every Subsonic request needs.
    ///
    /// - Parameter salt: injectable so tests can assert an exact token. Leave it
    ///   `nil` in production to get a fresh random salt per request, which is
    ///   what makes the scheme replay-resistant.
    public static func queryItems(for mode: Mode, salt: String? = nil) -> [URLQueryItem] {
        var items = [
            URLQueryItem(name: "v", value: protocolVersion),
            URLQueryItem(name: "c", value: clientName),
            URLQueryItem(name: "f", value: "json")
        ]

        switch mode {
        case let .apiKey(key):
            items.append(URLQueryItem(name: "apiKey", value: key))
        case let .saltedToken(username, password):
            let usedSalt = salt ?? randomSalt()
            items.append(URLQueryItem(name: "u", value: username))
            items.append(URLQueryItem(name: "t", value: token(password: password, salt: usedSalt)))
            items.append(URLQueryItem(name: "s", value: usedSalt))
        }

        return items
    }

    /// `md5(password + salt)`, lowercase hex, as the protocol specifies.
    public static func token(password: String, salt: String) -> String {
        let digest = Insecure.MD5.hash(data: Data((password + salt).utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// The spec asks for at least six characters; this uses more.
    public static func randomSalt(length: Int = 12) -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<length).map { _ in alphabet.randomElement()! })
    }
}

/// What a Subsonic protocol version supports.
///
/// **The adapter used to answer this by being called `NavidromeServer`.**
/// `authenticate()` carried a comment saying *"Navidrome identifies itself in
/// `type`. Anything else means the URL points at a different Subsonic server
/// — which will mostly work, so this is not fatal, but capabilities may be
/// wrong"* — and then never read `type`, so Gonic, Ampache, Astiga, LMS,
/// Supysonic and Subsonic itself all received `ServerCapabilities.navidrome()`
/// verbatim, `supportsPlaylistEditing: true` included. That is the failure the
/// capability system exists to prevent, and the same one that already sent a
/// `star` to a server with no favourites.
///
/// The honest discriminator is the protocol version the server states, not its
/// name: `updatePlaylist` with `songIdToAdd` and `songIndexToRemove` — the two
/// this app actually calls — arrived in **1.8.0**.
public enum SubsonicVersion {

    /// The version playlist editing became part of the protocol.
    public static let playlistEditing = (major: 1, minor: 8)

    /// Whether a server stating `version` can be asked to edit a playlist.
    ///
    /// **A version that cannot be read is assumed capable.** Refusing on a
    /// parse failure would remove a working feature from anyone whose server
    /// formats the field unexpectedly, which is a worse trade than offering an
    /// action to the handful of servers old enough to refuse it — those answer
    /// with a Subsonic error the app already surfaces.
    public static func supportsPlaylistEditing(_ version: String?) -> Bool {
        guard let parsed = components(of: version) else { return true }
        if parsed.major != playlistEditing.major { return parsed.major > playlistEditing.major }
        return parsed.minor >= playlistEditing.minor
    }

    /// `"1.16.1"` → `(1, 16)`. `nil` for anything that is not two or more
    /// dot-separated numbers.
    static func components(of version: String?) -> (major: Int, minor: Int)? {
        guard let version else { return nil }
        let parts = version.split(separator: ".")
        guard parts.count >= 2, let major = Int(parts[0]), let minor = Int(parts[1]) else {
            return nil
        }
        return (major, minor)
    }
}

/// The envelope every Subsonic response is wrapped in, under the awkward
/// top-level key `subsonic-response`.
///
/// Only the fields common to every response are modelled here; Phase 2's browse
/// types decode their own payloads alongside these.
public struct SubsonicEnvelope: Decodable, Sendable {
    public let status: String
    public let version: String
    /// Server implementation name, e.g. `navidrome`.
    public let type: String?
    public let serverVersion: String?
    /// Present and `true` when the server implements OpenSubsonic.
    public let openSubsonic: Bool?
    public let error: SubsonicRemoteError?

    public var isOK: Bool { status == "ok" }

    private enum RootKeys: String, CodingKey {
        case response = "subsonic-response"
    }

    private enum CodingKeys: String, CodingKey {
        case status, version, type, serverVersion, openSubsonic, error
    }

    public init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: RootKeys.self)
        let body = try root.nestedContainer(keyedBy: CodingKeys.self, forKey: .response)
        status = try body.decode(String.self, forKey: .status)
        version = try body.decodeIfPresent(String.self, forKey: .version) ?? ""
        type = try body.decodeIfPresent(String.self, forKey: .type)
        serverVersion = try body.decodeIfPresent(String.self, forKey: .serverVersion)
        openSubsonic = try body.decodeIfPresent(Bool.self, forKey: .openSubsonic)
        error = try body.decodeIfPresent(SubsonicRemoteError.self, forKey: .error)
    }

    /// Throws if the server reported a failure, otherwise returns.
    public func check() throws {
        guard isOK else {
            throw error?.serverError ?? ServerError.remote(code: -1, message: "The server rejected the request.")
        }
    }
}

/// `getOpenSubsonicExtensions` — tells us whether API-key auth is available.
public struct SubsonicExtensionsResponse: Decodable, Sendable {
    public let names: Set<String>

    private enum RootKeys: String, CodingKey {
        case response = "subsonic-response"
    }

    private enum BodyKeys: String, CodingKey {
        case openSubsonicExtensions
    }

    private struct Extension: Decodable {
        let name: String
    }

    public init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: RootKeys.self)
        let body = try root.nestedContainer(keyedBy: BodyKeys.self, forKey: .response)
        let entries = try body.decodeIfPresent([Extension].self, forKey: .openSubsonicExtensions) ?? []
        names = Set(entries.map(\.name))
    }
}

public struct SubsonicRemoteError: Decodable, Sendable, Equatable {
    public let code: Int
    public let message: String?

    /// Codes the protocol defines that mean "your credentials are wrong",
    /// as opposed to "that request was malformed".
    public var isAuthenticationFailure: Bool {
        // 40 wrong username/password · 41 token auth not supported for LDAP
        // 42 provided auth mechanism not supported · 43 multiple conflicting
        // mechanisms · 44 invalid API key
        [40, 41, 42, 43, 44].contains(code)
    }

    public var serverError: ServerError {
        isAuthenticationFailure
            ? .credentialsRejected
            : .remote(code: code, message: message ?? "The server rejected the request.")
    }
}
