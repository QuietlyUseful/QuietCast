import Foundation

/// The public demo instances the two server projects already publish.
///
/// **Nothing here is hosted by this app or for this app.** These are the
/// demonstration servers Navidrome and Audiobookshelf themselves advertise, with
/// the credentials those projects advertise, and they are already the answer
/// this project settled on for App Review's Guideline 4.2 question — see
/// `docs/quietcast-review-notes.md`. This type only puts the same addresses in
/// front of the person holding the phone.
///
/// ### Why the app offers them at all
///
/// First launch is four explanatory pages, a "Connect a server" button and a
/// form demanding an address, a username and a password. There is no way to see
/// a single pixel of the app before producing credentials for software you may
/// not run. That is the correct answer for the reviewer and the wrong one for
/// everybody else: someone who has heard of Navidrome and not set it up,
/// someone weighing a migration, someone who wants to know whether the CarPlay
/// support is any good before spending a weekend on a server — all of them meet
/// a login form and leave. For an app whose entire growth is word of mouth in a
/// few communities, that form is the funnel.
///
/// ### Why these are only ever a prefill
///
/// The connect form fills its own fields in and the listener presses Connect,
/// so a demo server is signed in to exactly like any other: the same
/// `ServerStore.test`, the same Keychain entry, the same certificate handling,
/// the same row in Settings, removable the same way. There is no separate demo
/// *mode*, no bundled content, and no code path that behaves differently for
/// these addresses — which is the whole point. What the app demonstrates is
/// itself, against a real server.
public struct DemoServer: Hashable, Sendable {

    public let kind: ServerKind
    /// What goes in the address field. A bare host, as a listener would type it
    /// — `ServerStore.parseBaseURL` coerces it to `https`.
    public let host: String
    public let username: String
    public let password: String
    /// What the listener is about to connect to, in one line, so the button is
    /// not a mystery.
    public let summary: String

    /// Navidrome's own demo. Advertised at `demo.navidrome.org` with
    /// `demo`/`demo`.
    public static let navidrome = DemoServer(
        kind: .navidrome,
        host: "demo.navidrome.org",
        username: "demo",
        password: "demo",
        summary: CoreStrings.text("Navidrome's public demo library, run by the Navidrome project.")
    )

    /// **Not `demo.audiobookshelf.org`.** That host had no DNS record at all
    /// when it was checked on 2026-08-29 — not a 404, no host — and this
    /// project's review notes were wrong about it for a fortnight as a result.
    /// `audiobooks.dev` is the community instance that replaced it, carrying
    /// public-domain material only.
    public static let audiobookshelf = DemoServer(
        kind: .audiobookshelf,
        host: "audiobooks.dev",
        username: "demo",
        password: "demo",
        summary: CoreStrings.text("A public Audiobookshelf demo carrying public-domain books.")
    )

    public static func forKind(_ kind: ServerKind) -> DemoServer {
        switch kind {
        case .navidrome: navidrome
        case .audiobookshelf: audiobookshelf
        }
    }

    /// These are somebody else's servers and they go down.
    ///
    /// Stated on the button rather than discovered as a failure: a demo that is
    /// offline should read as the demo being offline, not as this app being
    /// broken on the first screen anyone sees.
    public var caveat: String {
        CoreStrings.text("\(summary) It isn't run by QuietCast and may be unavailable.")
    }
}
