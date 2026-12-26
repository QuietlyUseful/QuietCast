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

    /// Optional: the list works without it, as a preview or a test has it.
    @Environment(SpeakerStore.self) private var speakers: SpeakerStore?

    @State private var editing: Page?

    /// One sheet, over an enum: two `.sheet`s on one view keep only one.
    private enum Page: Identifiable {
        case server(ServerKind), musicAssistant

        var id: String {
            switch self {
            case let .server(kind): kind.rawValue
            case .musicAssistant: "musicAssistant"
            }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(ServerKind.allCases, id: \.self) { kind in
                        Button {
                            editing = .server(kind)
                        } label: {
                            ServerRow(kind: kind, connection: servers.connection(kind: kind))
                        }
                        .buttonStyle(.plain)
                    }
                } footer: {
                    Text("QuietCast plays music from Navidrome, and audiobooks and podcasts from Audiobookshelf. You can connect either on its own.")
                }
                if let speakers {
                    Section {
                        Button { editing = .musicAssistant } label: {
                            let isRefused = speakers.problem == .tokenRefused
                            ConnectionRow(
                                name: "Music Assistant",
                                symbol: "hifispeaker",
                                accent: QuietColours.accent,
                                status: isRefused ? String(localized: "Sign in again")
                                    : speakers.isConnected ? String(localized: "Connected") : String(localized: "Not connected"),
                                statusColour: isRefused ? QuietColours.destructive
                                    : speakers.isConnected ? QuietColours.success : QuietColours.textSecondary
                            )
                        }
                        .buttonStyle(.plain)
                    } header: {
                        Text("Speakers")
                    } footer: {
                        Text("Optional. Carry on listening on a speaker around your home, through your own Music Assistant.")
                    }
                }
            }
            .navigationTitle("Servers")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task { await speakers?.refresh() }
            .sheet(item: $editing) { page in
                switch page {
                case let .server(kind):
                    ServerConnectionView(kind: kind)
                        .environment(servers)
                case .musicAssistant:
                    MusicAssistantView()
                }
            }
            // `onAppear` rather than an initial `@State` value, because the
            // sheet has to be presented *after* this view exists — setting it
            // up front presents nothing.
            .onAppear {
                guard let initialKind, editing == nil else { return }
                editing = .server(initialKind)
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
        ConnectionRow(
            name: kind.displayName,
            symbol: kind == .navidrome ? "music.note" : "books.vertical",
            accent: kind == .navidrome ? QuietAccent.music.colour : QuietAccent.audiobook.colour,
            // What the row says: Core's, which Android's list says too.
            status: ServerConnectionSummary.text(for: connection),
            statusColour: statusColour
        )
    }

    private var statusColour: Color {
        switch ServerConnectionSummary.tone(for: connection) {
        case .success: QuietColours.success
        case .failure: QuietColours.destructive
        case .neutral: QuietColours.textSecondary
        }
    }
}

private struct ConnectionRow: View {
    let name: String
    let symbol: String
    let accent: Color
    let status: String
    let statusColour: Color

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(accent)
                .frame(width: 34, height: 34)
                .background(accent.opacity(0.15), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(QuietTypography.itemTitle)
                    .foregroundStyle(QuietColours.textPrimary)
                Text(status)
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
        .accessibilityLabel("\(name). \(status)")
        .accessibilityHint("Opens connection settings.")
    }
}

/// Whether a server is answering, when places were last synced, and a way to
/// ask again now (§3.104).
private struct ServerStatusSection: View {
    @Environment(ServerStore.self) private var servers
    @Environment(ProgressCoordinator.self) private var progress: ProgressCoordinator?
    let connection: ServerStore.Connection
    @State private var isChecking = false
    @State private var waiting = 0

    private var syncs: Bool { connection.descriptor.kind == .audiobookshelf }

    var body: some View {
        Section {
            LabeledContent("Connection") {
                Text(ServerConnectionSummary.state(of: connection))
                    .foregroundStyle(statusColour)
            }
            if let version = connection.capabilities?.serverVersion {
                LabeledContent("Version", value: version)
            }
            if syncs, let progress {
                LabeledContent("Last synced") {
                    if let date = progress.lastSync {
                        // Not counted in seconds, which would stand still.
                        if date.timeIntervalSinceNow > -60 {
                            Text("Just now")
                        } else {
                            Text(date.relativeDescription)
                        }
                    } else {
                        Text("Not yet")
                    }
                }
                if waiting > 0 { LabeledContent("Places waiting to be sent", value: waiting.formatted()) }
            }
            Button {
                Task { await check() }
            } label: {
                if isChecking {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Checking…")
                    }
                } else {
                    Text("Check now")
                }
            }
            .disabled(isChecking)
        } header: {
            Text("Status")
        } footer: {
            if case let .failed(error) = connection.status { Text(ServerErrorText.message(for: error)) }
        }
        .task {
            // What is playing always has a place on its way. Sent first, so
            // what is left to count is what will not go.
            guard syncs, let progress else { return }
            if !connection.status.isConnected { waiting = await progress.waitingToSend() }
            await progress.flush()
            waiting = await progress.waitingToSend()
        }
    }

    private var statusColour: Color {
        switch ServerConnectionSummary.tone(for: connection) {
        case .success: QuietColours.success
        case .failure: QuietColours.destructive
        case .neutral: QuietColours.textSecondary
        }
    }

    private func check() async {
        isChecking = true
        defer { isChecking = false }
        await servers.reconnect(id: connection.id)
        if syncs { await progress?.refreshAll(force: true) }
        waiting = await progress?.waitingToSend() ?? 0
    }
}

/// The connect form for one server.
private struct ServerConnectionView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(ServerStore.self) private var servers

    let kind: ServerKind

    /// The form's rules are Core's (`ServerSetupForm`), shared with Android.
    @State private var form: ServerSetupForm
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
    init(kind: ServerKind) {
        self.kind = kind
        _form = State(initialValue: ServerSetupForm(kind: kind))
    }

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
                // First: whoever opens a server they already have is asking
                // whether it works.
                if let existingConnection {
                    ServerStatusSection(connection: existingConnection)
                }
                Section {
                    TextField("Address", text: $form.address, prompt: Text(form.placeholderAddress))
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focus, equals: .address)
                        .submitLabel(.next)
                        .onSubmit { focus = .username }

                    TextField("Username", text: $form.username)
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
                    if form.offersAuthChoice {
                        Picker("Sign in with", selection: usesAPIKey) {
                            Text("Password").tag(false)
                            Text("API key").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                        // The secret means something different now; keeping the
                        // old one would submit a password as a key.
                        .onChange(of: form.usesAPIKey) { _, _ in
                            state = .editing
                            focus = .password
                        }
                    }

                    HStack {
                        Group {
                            if revealPassword {
                                TextField(form.secretLabel, text: $form.secret)
                            } else {
                                SecureField(form.secretLabel, text: $form.secret)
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
                        .textContentType(form.usesAPIKey ? nil : .password)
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
                            revealPassword ? "Hide \(form.secretLabel.lowercased())" : "Show \(form.secretLabel.lowercased())"
                        )
                    }
                } header: {
                    Text(kind.displayName)
                } footer: {
                    Text(form.footer)
                }

                // Shown while typing, not after connecting. The point is that
                // the downgrade is visible *before* a password is entered into
                // a field that will post it in the clear.
                if let warning = form.transportWarning {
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
                if ServerSetupForm.offersDemo(for: kind, in: servers) {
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
                        .disabled(!form.canSubmit)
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

    /// The picker's side of `ServerSetupForm.setUsesAPIKey`, which empties
    /// the secret when the choice changes.
    private var usesAPIKey: Binding<Bool> {
        Binding(get: { form.usesAPIKey }, set: { form.setUsesAPIKey($0) })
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
        form.useDemo()
        state = .editing
        focus = nil
        QuietHaptics.selection.play()
    }

    private func prefill() {
        if let descriptor = existingConnection?.descriptor {
            form = ServerSetupForm(kind: kind, existing: descriptor)
        }
        // Not over a server that is working: the keyboard would cover it.
        guard existingConnection?.status.isConnected != true else { return }
        focus = form.address.isEmpty ? .address : .password
    }

    private func startConnecting(pinning fingerprint: String? = nil) {
        connecting?.cancel()
        connecting = Task { await connect(pinning: fingerprint) }
    }

    /// - Parameter pinning: a fingerprint the user has explicitly accepted after
    ///   being shown it. Never set automatically.
    private func connect(pinning fingerprint: String? = nil) async {
        guard form.canSubmit else { return }
        focus = nil
        state = .testing
        // The rules (what is refused before a request, what a failure says,
        // when the certificate is read back for the listener) are Core's:
        // `ServerSetupForm.connect`, which Android's setup screen runs too.
        switch await form.connect(to: servers, pinning: fingerprint) {
        case let .connected(libraries):
            // Connecting a server is the single moment this app has to feel
            // like it worked. It was silent.
            QuietHaptics.success.play()
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                state = .succeeded(libraries: libraries)
            }
            try? await Task.sleep(for: .milliseconds(700))
            dismiss()
        case let .untrusted(info):
            state = .untrusted(info)
        case let .failed(message):
            QuietHaptics.failure.play()
            state = .failed(message)
        case .cancelled, .incomplete:
            // The listener's own Cancel: the sheet is already closing.
            return
        }
    }
}
