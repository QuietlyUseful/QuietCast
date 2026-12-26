import Foundation

/// The server setup form's rules, for both apps' setup screens: what is sent,
/// when Connect may be pressed, what the form says, and what connecting
/// came to. Moved from iOS's `ServerSetupView` so Android's screen cannot
/// drift from it; each screen keeps only its own controls and words.
public struct ServerSetupForm: Equatable, Sendable {
    public let kind: ServerKind
    public var address = ""
    public var username = ""
    /// The password, or the API key when `usesAPIKey`.
    public var secret = ""
    public private(set) var usesAPIKey = false

    /// Filled from the server already saved for `kind`, if any: its address
    /// and username, never its secret.
    public init(kind: ServerKind, existing: ServerDescriptor? = nil) {
        self.kind = kind
        if let existing {
            address = existing.baseURL.absoluteString
            username = existing.username
        }
    }

    /// Navidrome can take an API key instead of a password, and every layer
    /// below the form has always supported it.
    public var offersAuthChoice: Bool { kind == .navidrome }

    /// Switching between password and API key empties the secret: it means
    /// something different now, and keeping the old one would submit a
    /// password as a key.
    public mutating func setUsesAPIKey(_ usesKey: Bool) {
        guard offersAuthChoice, usesKey != usesAPIKey else { return }
        usesAPIKey = usesKey
        secret = ""
    }

    public var credential: ServerCredential {
        offersAuthChoice && usesAPIKey
            ? .apiKey(secret.trimmingCharacters(in: .whitespacesAndNewlines))
            : .password(secret)
    }

    public var canSubmit: Bool {
        !address.trimmingCharacters(in: .whitespaces).isEmpty
            && !username.trimmingCharacters(in: .whitespaces).isEmpty
            && !secret.isEmpty
    }

    public var placeholderAddress: String {
        kind == .navidrome ? "music.example.com" : "books.example.com"
    }

    /// Shown while typing, not after connecting: the downgrade is visible
    /// *before* a password goes into a field that will post it in the clear.
    @MainActor public var transportWarning: TransportWarning? {
        ServerStore.parseBaseURL(address).flatMap { QuietCastCore.transportWarning(for: $0) }
    }

    /// Whether the address is on the listener's own network, as
    /// `AddressScope` judges it: Android 17 keeps an app off such an address
    /// until the local-network permission is granted, and the connection then
    /// simply times out, so the Android screen asks before connecting. iOS
    /// asks for its own permission by itself.
    @MainActor public var reachesLocalNetwork: Bool {
        guard let host = ServerStore.parseBaseURL(address)?.host else { return false }
        return AddressScope(host: host) == .local
    }

    public var secretLabel: String {
        usesAPIKey && offersAuthChoice ? CoreStrings.text("API key") : CoreStrings.text("Password")
    }

    public var footer: String {
        switch kind {
        case .navidrome:
            usesAPIKey
                // Says where to get one, because "API key" is a Navidrome
                // feature a listener may never have looked at, and a field
                // with no way to fill it is worse than no field.
                ? CoreStrings.text("Your Navidrome address, with the port if it isn't the default. Create a key in Navidrome under Settings → Personal → API Keys. A key can be revoked without changing your password, and your password never leaves your server.")
                : CoreStrings.text("Your Navidrome address, with the port if it isn't the default. Plain host names are treated as https.")
        case .audiobookshelf:
            CoreStrings.text("Your Audiobookshelf address. QuietCast exchanges your password for a token and stores only the token.")
        }
    }

    /// The demo is offered only when nothing is connected for this kind:
    /// someone fixing their own password does not need it, and "fill this in
    /// with something else" under a working server invites a mistake.
    @MainActor public static func offersDemo(for kind: ServerKind, in servers: ServerStore) -> Bool {
        servers.connection(kind: kind) == nil
    }

    /// A **prefill**, not a demo mode: the listener still presses Connect, so
    /// the server is signed in to exactly like any other. Password, whatever
    /// was chosen: neither demo issues API keys.
    public mutating func useDemo() {
        let demo = DemoServer.forKind(kind)
        usesAPIKey = false
        address = demo.host
        username = demo.username
        secret = demo.password
    }

    public enum Outcome: Equatable, Sendable {
        case connected(libraries: [RemoteLibrary])
        /// Self-signed, and not yet pinned: the fingerprint to show, so the
        /// listener decides with it in front of them, rather than blind.
        case untrusted(UntrustedCertificateInfo)
        case failed(String)
        /// The listener's own Cancel.
        case cancelled
        /// Connect pressed with a field empty.
        case incomplete
    }

    /// Signs in and saves the server, or says why not.
    ///
    /// - Parameter fingerprint: the certificate the listener chose to trust,
    ///   from an earlier `.untrusted`.
    @MainActor
    public func connect(to servers: ServerStore, pinning fingerprint: String? = nil) async -> Outcome {
        guard canSubmit else { return .incomplete }
        // Said plainly, rather than "not a valid address": a password typed
        // into the address is sent as HTTP Basic and saved as plain text with
        // it, so the address is refused (`ServerStore.addressCarriesCredentials`).
        if ServerStore.addressCarriesCredentials(address) {
            return .failed(Self.credentialsInAddress)
        }
        // **Said plainly too: a space.** Android's keyboard types a word it
        // suggests followed by a space, so "music" taken from its bar gave
        // `https://music example.test`, refused as "not a valid address" to
        // a listener sure it was (2026-10-21). A host never holds one.
        if Self.hasSpaceInside(address) {
            return .failed(Self.spaceInAddress)
        }
        guard let baseURL = ServerStore.parseBaseURL(address) else {
            return .failed(CoreStrings.text("That doesn't look like a valid address."))
        }
        do {
            let pending = try await servers.testAndCommit(
                kind: kind,
                baseURL: baseURL,
                // Sent even for an API key, which does not authenticate with
                // it: it is what `ServerStore.existingIdentity` matches on, and
                // that is what keeps a server's `id`, and so every download,
                // position and saved queue filed under it, when someone signs
                // in again or switches auth mode.
                username: username.trimmingCharacters(in: .whitespaces),
                credential: credential,
                pinnedCertificateSHA256: fingerprint
            )
            return .connected(libraries: pending.libraries)
        } catch ServerError.untrustedCertificate where fingerprint == nil {
            if let info = await servers.inspectCertificate(at: baseURL) {
                return .untrusted(info)
            }
            return .failed(ServerErrorText.message(for: .untrustedCertificate(host: baseURL.host ?? CoreStrings.text("That server"))))
        } catch ServerError.cancelled {
            return .cancelled
        } catch let error as ServerError {
            return .failed(ServerErrorText.message(for: error))
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// What an address field keeps of what was typed into it: everything
    /// but spaces, which no address holds. **Android's keyboard types a word
    /// it suggests and then a space**, and says nothing of it: Gboard showed
    /// its bar in the address field with suggestions turned off, so "music"
    /// taken from it made `https://music example.test` (2026-10-21). With
    /// the space dropped as it arrives, the "." typed next follows the word.
    /// iOS binds its field to `address` directly and is told by `connect`.
    public static func addressAsTyped(_ text: String) -> String {
        text.filter { !$0.isWhitespace }
    }

    static func hasSpaceInside(_ address: String) -> Bool {
        address.trimmingCharacters(in: .whitespacesAndNewlines).contains(where: \.isWhitespace)
    }

    static var spaceInAddress: String {
        CoreStrings.text("There's a space in the address. Take it out, then press Connect again.")
    }

    private static var credentialsInAddress: String {
        #if os(Android)
        CoreStrings.text("Leave the username and password out of the address and enter them in the fields below, where QuietCast keeps them encrypted on this device.")
        #else
        CoreStrings.text("Leave the username and password out of the address and enter them in the fields below, where QuietCast keeps them in the Keychain.")
        #endif
    }
}

/// What a server's row in the list of servers says about it, and in what tone.
public enum ServerConnectionSummary {
    public enum Tone: Sendable {
        case neutral, success, failure
    }

    public static func text(for connection: ServerStore.Connection?) -> String {
        guard let connection else { return CoreStrings.text("Not connected") }
        switch connection.status {
        case .idle:
            return connection.descriptor.baseURL.host ?? CoreStrings.text("Saved")
        case .connecting:
            return CoreStrings.text("Connecting…")
        case .connected:
            let host = connection.descriptor.baseURL.host ?? CoreStrings.text("Connected")
            let count = connection.libraries.count
            // A plain key with plural variations in the catalogue, not
            // `^[…](inflect: true)`: automatic grammar agreement is an English
            // rule, and eight other languages each want their own forms.
            return count > 0 ? "\(host) · \(CoreStrings.text("\(count) libraries"))" : host
        case let .failed(error):
            return ServerErrorText.message(for: error)
        }
    }

    /// One word for a server's own page, which already names its address.
    public static func state(of connection: ServerStore.Connection) -> String {
        switch connection.status {
        case .idle: CoreStrings.text("Not checked yet")
        case .connecting: CoreStrings.text("Connecting…")
        case .connected: CoreStrings.text("Connected")
        case let .failed(error):
            error.isAuthenticationFailure ? CoreStrings.text("Sign in again") : CoreStrings.text("Not answering")
        }
    }

    public static func tone(for connection: ServerStore.Connection?) -> Tone {
        switch connection?.status {
        case .connected: .success
        case .failed: .failure
        default: .neutral
        }
    }
}

/// A `ServerError` as a listener reads it.
public enum ServerErrorText {
    public static func message(for error: ServerError) -> String {
        // `detail`, `message` and the `unsupportedServer` case are passed
        // through untranslated on purpose: they are the *server's* own words,
        // and putting them through a catalogue would either lose them or
        // pretend to translate a sentence nobody here wrote.
        switch error {
        case let .invalidURL(value):
            CoreStrings.text("\(value) isn't a valid address.")
        case .notAuthenticated:
            CoreStrings.text("Not signed in.")
        case .credentialsRejected:
            CoreStrings.text("That username or password was rejected.")
        case let .unsupportedServer(detail):
            detail
        case let .untrustedCertificate(host):
            untrusted(host)
        case let .certificateChanged(host):
            CoreStrings.text("The certificate \(host) presents has changed since you trusted it. If you renewed it, sign in again to check the new fingerprint. If you didn't, someone may be intercepting the connection.")
        case let .network(detail):
            detail
        case let .httpStatus(code, detail):
            detail.map { CoreStrings.text("The server returned \(code): \($0)") }
                ?? CoreStrings.text("The server returned \(code).")
        case let .decoding(detail):
            CoreStrings.text("The server's response couldn't be read. \(detail)")
        case let .remote(_, message):
            message
        case .notFound:
            CoreStrings.text("That item is no longer on the server.")
        case let .notSupported(capability):
            CoreStrings.text("Not available yet: \(capability).")
        case .cancelled:
            CoreStrings.text("Cancelled.")
        case .gatewayRefused(.passwordPrompt):
            CoreStrings.text("Something in front of your server, such as a reverse proxy, asked for a password of its own. QuietCast can't answer that prompt: let QuietCast's paths through without it (/rest for Navidrome; /api, /login and /auth for Audiobookshelf), or connect by an address that skips it.")
        case .gatewayRefused(.signInPage):
            CoreStrings.text("Your server's address answered with a web page instead of the server: usually the sign-in page of an access gateway such as Authelia, Authentik or Cloudflare Access, or a Wi-Fi network's own sign-in. QuietCast can't sign in there: let QuietCast's paths through, or connect by an address that skips it.")
        case let .gatewayRefused(.refused(status)):
            CoreStrings.text("Something in front of your server refused QuietCast (HTTP \(status)): a reverse proxy, a firewall or an access gateway, not the server's own sign-in. Check that its rules let this device through.")
        }
    }

    private static func untrusted(_ host: String) -> String {
        #if os(Android)
        CoreStrings.text("\(host) uses a certificate Android doesn't trust. That's normal for a self-signed home server.")
        #else
        CoreStrings.text("\(host) uses a certificate iOS doesn't trust. That's normal for a self-signed home server.")
        #endif
    }
}
