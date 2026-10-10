import SwiftUI
import QuietCastCore

/// Connect and manage the Navidrome and Audiobookshelf servers.
///
/// One screen listing both server kinds, each either connected or not. This is
/// deliberately not a wizard: the design's four-step onboarding is right for a
/// first run, but a user returning to fix a password wants the one row they came
/// for, not three screens of Continue.
struct ServerSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(ServerStore.self) private var servers

    /// Opens straight onto one server's own page.
    ///
    /// A caller that already knows which server it means should not land the
    /// user on a list to pick it again. "Navidrome isn't connected — Sign in"
    /// names the server in the sentence and then asked which one, which is a
    /// tap that exists only because the screen was built list-first.
    var initialKind: ServerKind?

    @State private var editing: ServerKind?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(ServerKind.allCases, id: \.self) { kind in
                        Button {
                            editing = kind
                        } label: {
                            ServerRow(kind: kind, connection: servers.connection(kind: kind))
                        }
                        .buttonStyle(.plain)
                    }
                } footer: {
                    Text("QuietCast plays music from Navidrome, and audiobooks and podcasts from Audiobookshelf. You can connect either on its own.")
                }
            }
            .navigationTitle("Servers")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(item: $editing) { kind in
                ServerConnectionView(kind: kind)
                    .environment(servers)
            }
            // `onAppear` rather than an initial `@State` value, because the
            // sheet has to be presented *after* this view exists — setting it
            // up front presents nothing.
            .onAppear {
                guard let initialKind, editing == nil else { return }
                editing = initialKind
            }
        }
    }
}

extension ServerKind: @retroactive Identifiable {
    public var id: String { rawValue }
}

private struct ServerRow: View {
    let kind: ServerKind
    let connection: ServerStore.Connection?

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: kind == .navidrome ? "music.note" : "books.vertical")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(accent)
                .frame(width: 34, height: 34)
                .background(accent.opacity(0.15), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(kind.displayName)
                    .font(QuietTypography.itemTitle)
                    .foregroundStyle(QuietColours.textPrimary)
                Text(statusText)
                    .font(QuietTypography.itemSubtitle)
                    .foregroundStyle(statusColour)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(QuietColours.textSecondary)
        }
        .padding(.vertical, 4)
        .quietTappableRow()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(kind.displayName). \(statusText)")
        .accessibilityHint("Opens connection settings.")
    }

    private var accent: Color {
        kind == .navidrome ? QuietAccent.music.colour : QuietAccent.audiobook.colour
    }

    private var statusText: String {
        guard let connection else { return String(localized: "Not connected") }
        switch connection.status {
        case .idle: return connection.descriptor.baseURL.host() ?? String(localized: "Saved")
        case .connecting: return String(localized: "Connecting…")
        case .connected:
            let host = connection.descriptor.baseURL.host() ?? String(localized: "Connected")
            let count = connection.libraries.count
            // A plain key with plural variations in the catalogue, not
            // `^[…](inflect: true)`: automatic grammar agreement is an English
            // rule, and eight other languages each want their own forms.
            return count > 0 ? "\(host) · \(String(localized: "\(count) libraries"))" : host
        case let .failed(error): return ServerErrorText.message(for: error)
        }
    }

    private var statusColour: Color {
        switch connection?.status {
        case .connected: QuietColours.success
        case .failed: QuietColours.destructive
        default: QuietColours.textSecondary
        }
    }
}

/// The connect form for one server.
private struct ServerConnectionView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(ServerStore.self) private var servers

    let kind: ServerKind

    @State private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var authMode: AuthMode = .password
    @State private var state: ConnectionState = .editing
    @State private var confirmingRemove = false
    /// The sign-in in progress, so Cancel can stop it (AR5): a server that
    /// answered after Cancel was added anyway.
    @State private var connecting: Task<Void, Never>?

    /// Which secret is being offered.
    ///
    /// **Navidrome only.** Audiobookshelf signs in with a password and exchanges
    /// it for a token, and `AudiobookshelfServer.authenticate` refuses
    /// `.apiKey` outright — so offering the choice there would be a control
    /// whose only outcome is an error.
    private enum AuthMode: String, CaseIterable, Identifiable {
        case password
        case apiKey

        var id: String { rawValue }

        var title: String {
            switch self {
            case .password: String(localized: "Password")
            case .apiKey: String(localized: "API key")
            }
        }

        /// What the secret field is called.
        var fieldLabel: String {
            switch self {
            case .password: String(localized: "Password")
            case .apiKey: String(localized: "API key")
            }
        }
    }

    /// Whether this server has more than one way to sign in.
    private var offersAuthChoice: Bool { kind == .navidrome }

    /// The credential the form is describing.
    /// An API key is pasted, and a paste brings a stray space or newline with
    /// it; no key contains one. A password is taken exactly as typed.
    private var credential: ServerCredential {
        offersAuthChoice && authMode == .apiKey
            ? .apiKey(password.trimmingCharacters(in: .whitespacesAndNewlines))
            : .password(password)
    }
    /// Self-hosted passwords tend to be long and generated. Typing one blind
    /// into a field that only ever reports "rejected" is a miserable loop.
    @State private var revealPassword = false
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var focus: Field?

    private enum Field: Hashable {
        case address, username, password
    }

    private enum ConnectionState: Equatable {
        case editing
        case testing
        case failed(String)
        /// TLS failed and we have read back what the server is presenting, so the
        /// user can pin it deliberately.
        case untrusted(UntrustedCertificateInfo)
        case succeeded(libraries: [RemoteLibrary])
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Address", text: $address, prompt: Text(placeholderAddress))
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focus, equals: .address)
                        .submitLabel(.next)
                        .onSubmit { focus = .username }

                    TextField("Username", text: $username)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focus, equals: .username)
                        .submitLabel(.next)
                        .onSubmit { focus = .password }

                    // Navidrome can take an API key instead of a password, and
                    // every layer below this form has always supported it — the
                    // form was the missing half, so every listener was on the
                    // salted-MD5 scheme whether or not their server offered
                    // better. See `ServerStore.test(kind:baseURL:username:credential:…)`.
                    if offersAuthChoice {
                        Picker("Sign in with", selection: $authMode) {
                            ForEach(AuthMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                        // The secret means something different now; keeping the
                        // old one would submit a password as a key.
                        .onChange(of: authMode) { _, _ in
                            password = ""
                            state = .editing
                            focus = .password
                        }
                    }

                    HStack {
                        Group {
                            if revealPassword {
                                TextField(secretLabel, text: $password)
                            } else {
                                SecureField(secretLabel, text: $password)
                            }
                        }
                        // On both, stated rather than left to UIKit's handling
                        // of secure fields: a secret is never capitalised or
                        // corrected, revealed or not.
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        // An API key is not a password and must not be offered
                        // to the password autofill heuristics, or Keychain
                        // suggests the wrong secret and offers to save a key
                        // under the server's password entry.
                        .textContentType(authMode == .apiKey ? nil : .password)
                        .focused($focus, equals: .password)
                        .submitLabel(.go)
                        .onSubmit { startConnecting() }

                        Button {
                            revealPassword.toggle()
                        } label: {
                            Image(systemName: revealPassword ? "eye.slash" : "eye")
                                .foregroundStyle(QuietColours.textSecondary)
                                .frame(width: 30, height: QuietGlass.minimumHitTarget)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(
                            revealPassword ? "Hide \(secretLabel.lowercased())" : "Show \(secretLabel.lowercased())"
                        )
                    }
                } header: {
                    Text(kind.displayName)
                } footer: {
                    Text(footerText)
                }

                // Shown while typing, not after connecting. The point is that
                // the downgrade is visible *before* a password is entered into
                // a field that will post it in the clear.
                if let warning = transportWarning {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(warning.title, systemImage: "lock.open.trianglebadge.exclamationmark.fill")
                                .font(QuietTypography.itemTitle)
                                .foregroundStyle(warning.isSevere ? QuietColours.destructive : QuietColours.warning)

                            Text(warning.detail)
                                .font(QuietTypography.itemSubtitle)
                                .foregroundStyle(QuietColours.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 4)
                        .accessibilityElement(children: .combine)
                    }
                }

                if case let .failed(message) = state {
                    Section {
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .font(QuietTypography.itemSubtitle)
                            .foregroundStyle(QuietColours.destructive)
                    }
                }

                if case let .untrusted(info) = state {
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("Certificate not trusted", systemImage: "lock.trianglebadge.exclamationmark.fill")
                                .font(QuietTypography.itemTitle)
                                .foregroundStyle(QuietColours.warning)

                            Text("\(info.host) presented a certificate iOS doesn't recognise. That's expected for a self-signed home server.")
                                .font(QuietTypography.itemSubtitle)
                                .foregroundStyle(QuietColours.textSecondary)

                            Text("SHA-256 fingerprint")
                                .font(QuietTypography.caption.weight(.semibold))
                                .foregroundStyle(QuietColours.textSecondary)

                            Text(info.fingerprintSHA256)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(QuietColours.textPrimary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)

                            Text("Check this matches your server before continuing. On the server: openssl x509 -in cert.pem -noout -fingerprint -sha256")
                                .font(QuietTypography.caption)
                                .foregroundStyle(QuietColours.textSecondary)

                            Button("Trust this certificate and connect") {
                                startConnecting(pinning: info.fingerprintSHA256)
                            }
                            .buttonStyle(.glassProminent)
                            .padding(.top, 2)
                        }
                        .padding(.vertical, 4)
                    }
                }

                if case let .succeeded(libraries) = state {
                    Section("Found") {
                        ForEach(libraries) { library in
                            HStack {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(QuietColours.success)
                                Text(library.name)
                                Spacer()
                                Text(library.kind.rawValue.capitalized)
                                    .font(QuietTypography.caption)
                                    .foregroundStyle(QuietColours.textSecondary)
                            }
                        }
                    }
                }

                // **A way in for somebody who has not built a server yet.**
                //
                // First launch is four explanatory pages and then this form,
                // which demands an address, a username and a password for
                // software the person may not run — so a curious install ends
                // here, at a login screen, having seen nothing of the app. That
                // is the funnel for something whose entire growth is word of
                // mouth in a few communities.
                //
                // It is a **prefill**, not a demo mode: the fields fill in and
                // the listener presses Connect, so the server is signed in to
                // exactly like any other. And it is not a server this project
                // hosts — these are the public instances Navidrome and
                // Audiobookshelf already advertise, and already the answer this
                // repo settled on for App Review. See `DemoServer`.
                //
                // Only when nothing is connected for this kind: someone fixing
                // their own password does not need it, and a destructive-looking
                // "fill this in with something else" under a working server is
                // an invitation to a mistake.
                if existingConnection == nil {
                    Section {
                        Button {
                            useDemoServer()
                        } label: {
                            Label("Try the \(kind.displayName) demo", systemImage: "sparkles")
                                .quietTappableRow()
                        }
                        .buttonStyle(.plain)
                    } footer: {
                        Text(demo.caveat)
                    }
                }

                if existingConnection != nil {
                    Section {
                        // Was immediate. One mis-tap dropped the server, its
                        // credential and every library behind it, with no undo
                        // and a re-typed password to get back.
                        Button("Remove server", role: .destructive) {
                            confirmingRemove = true
                        }
                    }
                }
            }
            .confirmationDialog(
                "Remove this server?",
                isPresented: $confirmingRemove,
                titleVisibility: .visible
            ) {
                Button("Remove server", role: .destructive) {
                    if let id = existingConnection?.id {
                        QuietHaptics.removal.play()
                        servers.remove(id: id)
                    }
                    dismiss()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("QuietCast forgets the address and sign-in for \(kind.displayName). Downloads already on this device are kept, and nothing on the server changes.")
            }
            .navigationTitle("Connect")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        connecting?.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if state == .testing {
                        ProgressView()
                    } else {
                        Button("Connect") { startConnecting() }
                        .disabled(!canSubmit)
                    }
                }
            }
            .onAppear(perform: prefill)
            // Swiped away counts as Cancel.
            .onDisappear { connecting?.cancel() }
            // A revealed secret is hidden again the moment the app leaves the
            // foreground, before iOS photographs the screen for the app
            // switcher (pre-submission hardening CR3).
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { revealPassword = false }
            }
        }
    }

    private var existingConnection: ServerStore.Connection? {
        servers.connection(kind: kind)
    }

    private var canSubmit: Bool {
        !address.trimmingCharacters(in: .whitespaces).isEmpty
            && !username.trimmingCharacters(in: .whitespaces).isEmpty
            && !password.isEmpty
    }

    private var placeholderAddress: String {
        kind == .navidrome ? "music.example.com" : "books.example.com"
    }

    /// `nil` for everything over TLS — which is every address that does not
    /// spell out `http://`, because a bare host is coerced to `https`.
    private var transportWarning: TransportWarning? {
        ServerStore.parseBaseURL(address).flatMap { QuietCastCore.transportWarning(for: $0) }
    }

    /// What the secret field is called, so the label, the placeholder and the
    /// show/hide button cannot come to disagree about which one is being asked
    /// for.
    private var secretLabel: String {
        offersAuthChoice ? authMode.fieldLabel : String(localized: "Password")
    }

    private var footerText: String {
        switch kind {
        case .navidrome:
            authMode == .apiKey
                // Says where to get one, because "API key" is a Navidrome
                // feature a listener may never have looked at, and a field with
                // no way to fill it is worse than no field.
                ? String(localized: "Your Navidrome address, with the port if it isn't the default. Create a key in Navidrome under Settings → Personal → API Keys. A key can be revoked without changing your password, and your password never leaves your server.")
                : String(localized: "Your Navidrome address, with the port if it isn't the default. Plain host names are treated as https.")
        case .audiobookshelf:
            String(localized: "Your Audiobookshelf address. QuietCast exchanges your password for a token and stores only the token.")
        }
    }

    private var demo: DemoServer { DemoServer.forKind(kind) }

    /// Fills the form in with the project's own public demo, and stops there.
    ///
    /// Deliberately does **not** connect. The listener presses Connect like
    /// anybody else, which is what keeps this a prefill rather than a second,
    /// differently-behaved sign-in path — and it leaves them looking at exactly
    /// what they would have had to type, which is the more useful lesson if
    /// they go on to build a server of their own.
    private func useDemoServer() {
        // Password, whatever the picker was on: neither demo issues API keys.
        authMode = .password
        address = demo.host
        username = demo.username
        password = demo.password
        state = .editing
        focus = nil
        QuietHaptics.selection.play()
    }

    private func prefill() {
        if let descriptor = existingConnection?.descriptor {
            address = descriptor.baseURL.absoluteString
            username = descriptor.username
        }
        focus = address.isEmpty ? .address : .password
    }

    private func startConnecting(pinning fingerprint: String? = nil) {
        connecting?.cancel()
        connecting = Task { await connect(pinning: fingerprint) }
    }

    /// - Parameter pinning: a fingerprint the user has explicitly accepted after
    ///   being shown it. Never set automatically.
    private func connect(pinning fingerprint: String? = nil) async {
        guard canSubmit else { return }
        // Said plainly, rather than "not a valid address": a password typed
        // into the address is sent as HTTP Basic and saved as plain text with
        // it, so the address is refused (`ServerStore.addressCarriesCredentials`).
        if ServerStore.addressCarriesCredentials(address) {
            state = .failed(String(localized: "Leave the username and password out of the address and enter them in the fields below, where QuietCast keeps them in the Keychain."))
            return
        }
        guard let baseURL = ServerStore.parseBaseURL(address) else {
            state = .failed(String(localized: "That doesn't look like a valid address."))
            return
        }

        focus = nil
        state = .testing

        do {
            let pending = try await servers.testAndCommit(
                kind: kind,
                baseURL: baseURL,
                // Sent even for an API key, which does not authenticate with
                // it: it is what `ServerStore.existingIdentity` matches on, and
                // that is what keeps a server's `id` — and therefore every
                // download, position and saved queue filed under it — when
                // someone signs in again or switches auth mode.
                username: username.trimmingCharacters(in: .whitespaces),
                credential: credential,
                pinnedCertificateSHA256: fingerprint
            )
            // Connecting a server is the single moment this app has to feel like
            // it worked. It was silent.
            QuietHaptics.success.play()
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                state = .succeeded(libraries: pending.libraries)
            }
            try? await Task.sleep(for: .milliseconds(700))
            dismiss()
        } catch ServerError.untrustedCertificate where fingerprint == nil {
            // Read back what is being offered so the user can decide with the
            // fingerprint in front of them, rather than blind.
            if let info = await servers.inspectCertificate(at: baseURL) {
                state = .untrusted(info)
            } else {
                state = .failed(ServerErrorText.message(for: .untrustedCertificate(host: baseURL.host() ?? String(localized: "That server"))))
            }
        } catch ServerError.cancelled {
            // The listener's own Cancel: the sheet is already closing.
            return
        } catch let error as ServerError {
            QuietHaptics.failure.play()
            state = .failed(ServerErrorText.message(for: error))
        } catch {
            QuietHaptics.failure.play()
            state = .failed(error.localizedDescription)
        }
    }
}

/// Turns a `ServerError` into something that tells the user what to do next.
enum ServerErrorText {
    static func message(for error: ServerError) -> String {
        // `detail`, `message` and the `unsupportedServer` case are passed
        // through untranslated on purpose: they are the *server's* own words,
        // and putting them through a catalogue would either lose them or
        // pretend to translate a sentence nobody here wrote.
        switch error {
        case let .invalidURL(value):
            String(localized: "\(value) isn't a valid address.")
        case .notAuthenticated:
            String(localized: "Not signed in.")
        case .credentialsRejected:
            String(localized: "That username or password was rejected.")
        case let .unsupportedServer(detail):
            detail
        case let .untrustedCertificate(host):
            String(localized: "\(host) uses a certificate iOS doesn't trust. That's normal for a self-signed home server.")
        case let .certificateChanged(host):
            String(localized: "The certificate \(host) presents has changed since you trusted it. If you renewed it, sign in again to check the new fingerprint. If you didn't, someone may be intercepting the connection.")
        case let .network(detail):
            detail
        case let .httpStatus(code, detail):
            detail.map { String(localized: "The server returned \(code): \($0)") }
                ?? String(localized: "The server returned \(code).")
        case let .decoding(detail):
            String(localized: "The server's response couldn't be read. \(detail)")
        case let .remote(_, message):
            message
        case .notFound:
            String(localized: "That item is no longer on the server.")
        case let .notSupported(capability):
            String(localized: "Not available yet: \(capability).")
        case .cancelled:
            String(localized: "Cancelled.")
        case .gatewayRefused(.passwordPrompt):
            String(localized: "Something in front of your server, such as a reverse proxy, asked for a password of its own. QuietCast can't answer that prompt: let QuietCast's paths through without it (/rest for Navidrome; /api, /login and /auth for Audiobookshelf), or connect by an address that skips it.")
        case .gatewayRefused(.signInPage):
            String(localized: "Your server's address answered with a web page instead of the server: usually the sign-in page of an access gateway such as Authelia, Authentik or Cloudflare Access, or a Wi-Fi network's own sign-in. QuietCast can't sign in there: let QuietCast's paths through, or connect by an address that skips it.")
        case let .gatewayRefused(.refused(status)):
            String(localized: "Something in front of your server refused QuietCast (HTTP \(status)): a reverse proxy, a firewall or an access gateway, not the server's own sign-in. Check that its rules let this device through.")
        }
    }
}
