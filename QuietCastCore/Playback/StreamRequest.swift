import Foundation

/// What a streamed file's request carries, whichever player sends it.
///
/// iOS's `PinnedStream` sets the same on `AVURLAsset` and on its pinned
/// loader; Android's ExoPlayer asks for it here through the bridge, so the
/// two cannot drift.
public enum StreamRequest {
    /// The request for `url`: named in the server's logs as QuietCast rather
    /// than as the platform's media stack (C5).
    public static func make(for url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue(ServerHTTPClient.userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    /// The listener's pinned certificate for `url`'s server, if they pinned
    /// one: consulted only for a certificate the system refuses.
    public static func pin(for url: URL, pins: PinnedHosts = .shared) -> String? {
        PinScope(url: url).flatMap { pins.fingerprint(for: $0) }
    }
}
