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
    /// What is sent with every request to the address, for a server behind
    /// an access gateway (1.4, F12).
    public var headers: RequestHeaderForm

    /// The saved server this form was filled from, and what it held then.
    ///
    /// Its id goes with `connect`, so an edit made here keeps the library's
    /// identity whatever was changed (`ServerStore.test(…replacing:)`): the
    /// form a listener opened on a server is the clearest statement there is
    /// that what they save from it is that server.
    private let saved: Saved?

    private struct Saved: Equatable, Sendable {
        let id: UUID
        let address: String
        let username: String
        let usesAPIKey: Bool
    }

    /// The page this form is on says Save and not Connect: the iPhone's page
    /// for a server already saved. Only what the form says changes with it;
    /// Android's page for a saved server still has a Connect button.
    public var isOnSavedPage = false

    /// Filled from the server already saved for `kind`, if any: its address
    /// and username, never its secret. `headers`: what that server is sent
    /// now (`ServerStore.requestHeaders(for:)`), so signing in again keeps
    /// them.
    /// `signedInByKey` is for a saved server: its page opens on what it was
    /// signed in with, so someone who used a key is not shown a password
    /// field and a sentence about passwords.
    public init(
        kind: ServerKind, existing: ServerDescriptor? = nil, headers: [RequestHeader] = [],
        signedInByKey: Bool = false
    ) {
        self.kind = kind
        self.headers = RequestHeaderForm(kind: kind, headers: headers)
        if let existing {
            address = existing.baseURL.absoluteString
            username = existing.username
            usesAPIKey = signedInByKey
            saved = Saved(id: existing.id, address: address, username: username, usesAPIKey: signedInByKey)
        } else {
            saved = nil
        }
    }

    /// Whether anything about the sign-in differs from what is saved: the
    /// address, the account, how it signs in, or a secret typed. A form for
    /// a server not yet saved has always changed. The headers are not part
    /// of it: for a saved server their page saves them itself.
    public var hasChanged: Bool {
        guard let saved else { return true }
        return changesWhereItIs
            || usesAPIKey != saved.usesAPIKey
            || !secret.isEmpty
    }

    /// The address or the account differs from what is saved: the library
    /// has moved, or the listener says it has.
    public var changesWhereItIs: Bool {
        guard let saved else { return false }
        let typedAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let typedName = username.trimmingCharacters(in: .whitespaces)
        return typedAddress != saved.address || (needsUsername && typedName != saved.username)
    }

    /// Under the sign-in fields of a saved server's page (1.4).
    ///
    /// **Says what Save will mean before it is pressed.** Changing the
    /// address or the account keeps everything filed under the server, so
    /// someone pointing it at a different server altogether would find the
    /// old library's downloads and places under the new one.
    public var savedFooter: String {
        if changesWhereItIs {
            return CoreStrings.text("Change these only if your library has moved or your account was renamed. Downloads, places and the address at home stay with it. For a different server, remove this one and add it again.")
        }
        return usesAPIKey
            ? CoreStrings.text("Your API key is asked for only when you change something here.")
            : CoreStrings.text("Your password is asked for only when you change something here.")
    }

    /// Either server can take an API key instead of a password. Navidrome's
    /// came first; Audiobookshelf's are made by an admin for a user, and are
    /// what someone signs in with when the server's own sign-in is switched
    /// off or sits behind single sign-on (1.4, §3.114).
    public var offersAuthChoice: Bool { true }

    /// An Audiobookshelf key says whose it is, so the listener is not asked:
    /// `ServerStore.test` takes the name from the server. A Navidrome key is
    /// sent beside the username.
    public var needsUsername: Bool { !(kind == .audiobookshelf && usesAPIKey) }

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
            && (!needsUsername || !username.trimmingCharacters(in: .whitespaces).isEmpty)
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

    /// What the eye beside the secret is called, for VoiceOver.
    public func revealLabel(isRevealed: Bool) -> String {
        switch (usesAPIKey && offersAuthChoice, isRevealed) {
        case (true, false): CoreStrings.text("Show API key")
        case (true, true): CoreStrings.text("Hide API key")
        case (false, false): CoreStrings.text("Show password")
        case (false, true): CoreStrings.text("Hide password")
        }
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
            usesAPIKey
                ? CoreStrings.text("Your Audiobookshelf address. An admin makes a key in Audiobookshelf under Settings → API Keys and chooses whose it is. QuietCast signs in as that user, and the key can be switched off without changing a password.")
                : CoreStrings.text("Your Audiobookshelf address. QuietCast exchanges your password for a token and stores only the token.")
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
        // A demo stands behind nothing.
        headers = RequestHeaderForm(kind: kind)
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
            return .failed(isOnSavedPage ? Self.spaceInAddressSaving : Self.spaceInAddress)
        }
        guard let baseURL = ServerStore.parseBaseURL(address) else {
            return .failed(CoreStrings.text("That doesn't look like a valid address."))
        }
        if let problem = headers.problem { return .failed(problem) }
        do {
            let pending = try await servers.testAndCommit(
                kind: kind,
                baseURL: baseURL,
                // Sent even for an API key, which does not authenticate with
                // it: it is what `ServerStore.existingIdentity` matches on, and
                // that is what keeps a server's `id`, and so every download,
                // position and saved queue filed under it, when someone signs
                // in again or switches auth mode.
                //
                // Empty for an Audiobookshelf key: the server says whose it
                // is, and the store matches on that (`needsUsername`).
                username: needsUsername ? username.trimmingCharacters(in: .whitespaces) : "",
                credential: credential,
                pinnedCertificateSHA256: fingerprint,
                // `nil` when there are none and none were taken away: a form
                // made without being told what is saved must not empty it.
                requestHeaders: headers.hasChanged || !headers.headers.isEmpty ? headers.headers : nil,
                // An edit of a saved server is that server, whatever changed.
                replacing: saved?.id
            )
            return .connected(libraries: pending.libraries)
        } catch ServerError.untrustedCertificate where fingerprint == nil {
            if let info = await servers.inspectCertificate(at: baseURL) {
                return .untrusted(info)
            }
            return .failed(ServerErrorText.message(for: .untrustedCertificate(host: baseURL.host ?? CoreStrings.text("That server"))))
        } catch ServerError.cancelled {
            return .cancelled
        } catch ServerError.credentialsRejected where usesAPIKey {
            // Not "that username or password": neither was typed.
            return .failed(ServerErrorText.rejectedKey)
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

    /// The same, where the button is Save (`isOnSavedPage`).
    static var spaceInAddressSaving: String {
        CoreStrings.text("There's a space in the address. Take it out, then press Save again.")
    }

    static var credentialsInAddress: String {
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

    public static func text(for connection: ServerStore.Connection?, signedInByKey: Bool) -> String {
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
            return ServerErrorText.message(for: error, signedInByKey: signedInByKey)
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
    /// For a saved server, where it is known what the listener signed in
    /// with: a key that was refused is not "that username or password".
    public static func message(for error: ServerError, signedInByKey: Bool) -> String {
        if signedInByKey, error == .credentialsRejected { return rejectedKey }
        return message(for: error)
    }

    public static var rejectedKey: String {
        CoreStrings.text("That API key was rejected. Check that it has not expired or been switched off.")
    }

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
            CoreStrings.text("Your server's address answered with a web page instead of the server: usually the sign-in page of an access gateway such as Authelia, Authentik or Cloudflare Access, or a Wi-Fi network's own sign-in. QuietCast can't sign in there. If the gateway takes a service token, add its headers under Request headers; otherwise let QuietCast's paths through, or connect by an address that skips it.")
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
