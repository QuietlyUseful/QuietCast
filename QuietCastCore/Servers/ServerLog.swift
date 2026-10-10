import Foundation
import os

/// Logging for the server layer.
///
/// Added because the first real connection attempt produced console output with
/// nothing from QuietCast in it — a failure would have been invisible beyond
/// whatever the setup screen happened to show. Talking to someone else's server
/// over their own network is exactly the code that cannot be debugged by reading
/// it, so it says what it is doing.
///
/// Privacy is explicit on every interpolation. Server addresses and usernames
/// are private, because a hostname identifies a person's home network. Anything
/// marked `.public` is either a constant, a count, or an error shape — never a
/// credential, and never a URL that carries one in its query string.
public enum ServerLog {
    private static let subsystem = "uk.co.quietlyuseful.quietcast"

    /// Connecting, authenticating, capability discovery.
    public static let connection = Logger(subsystem: subsystem, category: "server.connection")

    /// Requests and responses.
    public static let http = Logger(subsystem: subsystem, category: "server.http")

    /// Browse, search and library reads.
    public static let library = Logger(subsystem: subsystem, category: "server.library")
}

/// What a public log line may say about an error: its kind and its code,
/// never its words.
///
/// **`String(describing:)` and `localizedDescription` both carry the words.**
/// A `URLError`'s description is its whole failing URL, query and all
/// (state-of-the-app §3.73); a certificate error's localized description names
/// the host ("…pretending to be “music.example.com”…"); a file error carries
/// its path; a `DecodingError` carries the server's own text in its debug
/// description. About forty lines logged one of those as `.public`, readable by
/// anything a device log reaches, from a sysdiagnose to a support email, while
/// this file promises a public line is only ever "a constant, a count, or an
/// error shape". `ServerError` already describes itself by shape; this gives
/// every other error the same treatment. `PublicLogLintTests` refuses a new
/// line that goes back to the old way.
public enum LogSafe {
    public static func describe(_ error: any Error) -> String {
        switch error {
        case let error as ServerError:
            return error.description
        case is CancellationError:
            return "cancelled"
        case let error as URLError:
            return "URLError \(error.code.rawValue)"
        case let error as DecodingError:
            return describe(decoding: error)
        default:
            let bridged = error as NSError
            return "\(bridged.domain) \(bridged.code)"
        }
    }

    /// A decoding failure by its case and where in the document it was, which
    /// is what makes one diagnosable against someone else's server version,
    /// and none of the values it found there.
    static func describe(decoding error: DecodingError) -> String {
        switch error {
        case let .typeMismatch(_, context): "typeMismatch at \(path(context))"
        case let .valueNotFound(_, context): "valueNotFound at \(path(context))"
        case let .keyNotFound(key, context): "keyNotFound \(key.stringValue) at \(path(context))"
        case let .dataCorrupted(context): "dataCorrupted at \(path(context))"
        @unknown default: "DecodingError"
        }
    }

    private static func path(_ context: DecodingError.Context) -> String {
        let keys = context.codingPath.map { key in key.intValue.map { "[\($0)]" } ?? key.stringValue }
        return keys.isEmpty ? "the top" : keys.joined(separator: ".")
    }
}
