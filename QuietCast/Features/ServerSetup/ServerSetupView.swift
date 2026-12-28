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
    @Environment(\.scenePhase) private var scenePhase

    private static func colour(for tone: ServerConnectionSummary.Tone) -> Color {
        switch tone {
        case .success: QuietColours.success
        case .failure: QuietColours.destructive
        case .neutral: QuietColours.textSecondary
        }
    }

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
                            let connection = servers.connection(kind: kind)
                            ServerRow(kind: kind, connection: connection, status: servers.summary(of: connection))
                        }
                        .buttonStyle(.plain)
                    }
                } footer: {
                    Text("QuietCast plays music from Navidrome, and audiobooks and podcasts from Audiobookshelf. You can connect either on its own.")
                }
                if let speakers {
                    Section {
                        Button { editing = .musicAssistant } label: {
                            // Core's (`SpeakerStore.connectionSummary`): what
                            // the last answer was, not whether one is saved.
                            let summary = speakers.connectionSummary
                            ConnectionRow(
                                name: "Music Assistant",
                                symbol: "hifispeaker",
                                accent: QuietColours.accent,
                                status: summary.text,
                                statusColour: Self.colour(for: summary.tone)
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
            // And again on coming back to the app with this list open. The
            // two servers are asked by the app itself as it returns
            // (`retryUnreachableServersNow`); nothing asked Music Assistant,
            // so its row kept whatever it said before the phone was put away.
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                Task { await speakers?.refresh() }
            }
            .sheet(item: $editing) { page in
                switch page {
                case let .server(kind):
                    ServerConnectionView(kind: kind, in: servers)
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
    /// What the row says: Core's, which Android's list says too.
    let status: String

    var body: some View {
        ConnectionRow(
            name: kind.displayName,
            symbol: kind == .navidrome ? "music.note" : "books.vertical",
            accent: kind == .navidrome ? QuietAccent.music.colour : QuietAccent.audiobook.colour,
            status: status,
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
                .accessibilityHidden(true)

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
                .accessibilityHidden(true)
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
            // Which of its two addresses, for a server that has two: the
            // answer to "is it using my home network or going round".
            if connection.descriptor.homeURL != nil, connection.status.isConnected {
                LabeledContent("Reached by") {
                    if servers.routes[connection.id]?.isAtHome == true {
                        Text("Home address")
                    } else {
                        Text("Main address")
                    }
                }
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
            if case let .failed(error) = connection.status {
                Text(ServerErrorText.message(for: error, signedInByKey: servers.signsInByAPIKey(connection.id)))
            }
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

/// A saved server's second address, on the listener's own network (1.4).
///
/// The rules are Core's (`HomeAddressForm`, `HomeAddressAdvice`), shared
/// with Android: what is kept, what is refused, what is said, and what can
/// be worked out before anything is typed. This is the field and its words.
///
/// **A page of its own, behind a row that states its value.** It was a field
/// on the server's page, empty with an example in it, between the sign-in
/// and Remove: an option most listeners never need, shown to all of them as
/// something not yet filled in (the fresh-install finding FI2).
private struct HomeAddressPage: View {
    @Environment(ServerStore.self) private var servers
    let connection: ServerStore.Connection
    /// What can be said before anything is typed; `nil` while it is asked.
    let advice: HomeAddressAdvice?

    @State private var form: HomeAddressForm
    @State private var outcome: HomeAddressForm.Outcome?
    /// What the field held when `outcome` was said. Saving rewrites the
    /// field as the server holds it (`192.168.1.10:4533` comes back with its
    /// scheme), and that is not the listener changing their mind: the first
    /// build took "Saved…" away the instant it appeared.
    @State private var saidAbout = ""
    @State private var isSaving = false
    /// The listener asked for the field on a server that does not need one:
    /// a local main address and a second one over Tailscale, say.
    @State private var wantsField = false
    @FocusState private var isTyping: Bool

    init(connection: ServerStore.Connection, advice: HomeAddressAdvice?) {
        self.connection = connection
        self.advice = advice
        _form = State(initialValue: HomeAddressForm(server: connection.descriptor))
    }

    private var hasHome: Bool { connection.descriptor.homeURL != nil }

    /// The field, unless the server is already reached on this network and
    /// nothing is saved, typed or asked for.
    private var showsField: Bool {
        hasHome || wantsField || !form.address.isEmpty || advice?.isReachedDirectly != true
    }

    /// An address worth trying, while there is none and none is being typed.
    private var suggestion: URL? {
        guard !hasHome, form.address.isEmpty else { return nil }
        return advice?.suggestion
    }

    var body: some View {
        Form {
            if showsField {
                field
                if let suggestion { offer(of: suggestion) }
            } else {
                Section {
                    Text(HomeAddressAdvice.notNeeded)
                        .font(QuietTypography.itemSubtitle)
                        .foregroundStyle(QuietColours.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("home-not-needed")
                    Button("Add an address") {
                        wantsField = true
                        isTyping = true
                    }
                    .accessibilityIdentifier("home-add")
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("At home")
        .navigationBarTitleDisplayMode(.inline)
        // In the bar, as on the page of request headers: it does not move
        // under the keyboard, and what the server made of the address is
        // then the last thing on the page.
        .toolbar {
            if form.hasChanged || isSaving {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        isTyping = false
                        save()
                    } label: {
                        if isSaving { ProgressView() } else { Text("Save") }
                    }
                    .disabled(isSaving)
                    .accessibilityLabel(isSaving ? Text("Checking…") : Text("Save"))
                    .accessibilityIdentifier("save-home")
                }
            }
        }
    }

    private var field: some View {
        Section {
            TextField("Address at home", text: $form.address, prompt: Text(verbatim: form.placeholder))
                .textContentType(.URL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused($isTyping)
                .onSubmit { save() }
                .onChange(of: form.address) { _, address in
                    // What was said was about the address as it was.
                    if !isSaving, address != saidAbout { outcome = nil }
                }
                .accessibilityIdentifier("home-address")

            if let warning = form.transportWarning, form.hasChanged {
                VStack(alignment: .leading, spacing: 6) {
                    Label(warning.title, systemImage: "lock.open.trianglebadge.exclamationmark.fill")
                        .font(QuietTypography.itemSubtitle.weight(.semibold))
                        .foregroundStyle(warning.isSevere ? QuietColours.destructive : QuietColours.warning)
                    Text(warning.detail)
                        .font(QuietTypography.caption)
                        .foregroundStyle(QuietColours.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)
            }

            if let note = outcome.flatMap(HomeAddressForm.note(for:)) {
                Text(note)
                    .font(QuietTypography.itemSubtitle)
                    .foregroundStyle(QuietColours.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("home-said")
            }

            if case let .failed(message) = outcome {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(QuietTypography.itemSubtitle)
                    .foregroundStyle(QuietColours.destructive)
                    .accessibilityIdentifier("home-failed")
            }

            if case let .untrusted(info) = outcome {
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

                    Button("Trust this certificate") {
                        save(pinning: info.fingerprintSHA256)
                    }
                    .buttonStyle(.glassProminent)
                    .padding(.top, 2)
                }
                .padding(.vertical, 4)
            }
        } footer: {
            Text("For a server with a second address on your own network. QuietCast uses it whenever the server answers there, and the main address everywhere else. Start it with http:// if your server has no certificate at home.")
        }
    }

    /// The other server's address at home with this server's port: offered,
    /// and saved only if the server answers there when it is tried.
    private func offer(of suggestion: URL) -> some View {
        Section {
            LabeledContent {
                Button("Use this") { save(using: suggestion) }
                    .disabled(isSaving)
                    .accessibilityIdentifier("home-use-suggestion")
            } label: {
                Text(HomeAddressAdvice.offer(of: suggestion))
                    .accessibilityIdentifier("home-suggestion")
            }
        } footer: {
            Text("From the address at home of your other server. It is saved only if this server answers there.")
        }
    }

    /// - Parameter suggestion: the offered address, in place of the field.
    private func save(pinning fingerprint: String? = nil, using suggestion: URL? = nil) {
        guard !isSaving else { return }
        isSaving = true
        let id = connection.id
        let kind = connection.descriptor.kind
        let submitted = form
        Task {
            let result: HomeAddressForm.Outcome
            if let suggestion {
                result = await HomeAddressForm.use(suggestion, on: servers, for: id, kind: kind)
            } else {
                result = await submitted.save(to: servers, for: id, pinning: fingerprint)
            }
            var settled = form
            switch result {
            case .inUse, .kept, .removed:
                // The field now shows what is saved, as the server holds it.
                if let saved = servers.connections.first(where: { $0.id == id })?.descriptor {
                    settled = HomeAddressForm(server: saved)
                }
            case .untrusted, .failed:
                break
            }
            saidAbout = settled.address
            form = settled
            outcome = result
            isSaving = false
        }
    }
}

/// The headers a server is sent, on a page of their own (1.4, F12). The
/// rules are Core's (`RequestHeaderForm`); this is the fields and its words.
///
/// For a server not signed in to yet they go with Connect. For one already
/// saved there is a Save here, and no password is asked again.
private struct RequestHeadersPage: View {
    @Environment(ServerStore.self) private var servers
    @Binding var headers: RequestHeaderForm
    let connection: ServerStore.Connection?

    @State private var outcome: RequestHeaderForm.Outcome?
    /// What the page held when `outcome` was said: what is said is about
    /// those, and goes when they are changed.
    @State private var saidAbout: [RequestHeader] = []
    @State private var isSaving = false
    /// Any of the page's fields. Given up as Save is pressed, so the keyboard
    /// is not over what the server made of them.
    @FocusState private var isTyping: Bool

    /// Where what the page says is drawn: its first row.
    private static let outcomeAnchor = "headers-outcome"

    /// A saved server's headers, changed, complete and well formed: the only
    /// time there is something to save.
    private var savable: ServerStore.Connection? {
        guard let connection, !headers.isIncomplete, headers.problem == nil,
              headers.hasChanged || isSaving
        else { return nil }
        return connection
    }

    var body: some View {
        ScrollViewReader { scroll in
            form
                // **Save is in the bar.** It was the last row of the form,
                // under every header and the keyboard: typing the second
                // value scrolled the first header up under the title, and
                // what said "Saved" appeared below the fold, where the Save
                // row had just been (seen in the tour's pictures of it,
                // 2026-12-27). The bar is where an edited page is saved, and
                // it does not move.
                .toolbar {
                    if let connection = savable {
                        ToolbarItem(placement: .confirmationAction) {
                            Button {
                                isTyping = false
                                save(for: connection.id)
                            } label: {
                                if isSaving { ProgressView() } else { Text("Save") }
                            }
                            .disabled(isSaving)
                            .accessibilityLabel(isSaving ? Text("Checking…") : Text("Save"))
                            .accessibilityIdentifier("save-headers")
                        }
                    }
                }
                .onChange(of: outcome) { _, said in
                    guard said != nil else { return }
                    withAnimation { scroll.scrollTo(Self.outcomeAnchor, anchor: .top) }
                }
        }
    }

    private var form: some View {
        Form {
            // First, where it is seen without scrolling: what the server
            // made of the headers just saved.
            switch outcome {
            case let .said(message):
                Section {
                    Label {
                        Text(message)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("headers-said")
                    } icon: {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(QuietColours.success)
                    }
                    .font(QuietTypography.itemSubtitle)
                    .foregroundStyle(QuietColours.textPrimary)
                }
                .id(Self.outcomeAnchor)
            case let .failed(message):
                Section {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(QuietTypography.itemSubtitle)
                        .foregroundStyle(QuietColours.destructive)
                }
                .id(Self.outcomeAnchor)
            case nil:
                EmptyView()
            }

            ForEach($headers.rows) { $row in
                Section {
                    TextField("Name", text: $row.name, prompt: Text(verbatim: "CF-Access-Client-Id"))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))
                        .focused($isTyping)
                    // Hidden: a service token's secret is as good as a
                    // password. **But not one to iOS**: left to itself, the
                    // system read a name over a secure field as a sign-in,
                    // put Passwords on the keyboard and asked "Save
                    // Password?" on the way out. A one-time code is the
                    // content type that is offered neither.
                    SecureField("Value", text: $row.value)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textContentType(.oneTimeCode)
                        .focused($isTyping)
                    Button("Remove header", role: .destructive) {
                        headers.remove(row.id)
                    }
                    .accessibilityIdentifier("remove-header")
                }
            }
            .onChange(of: headers.rows) { _, _ in
                // What was said was about the headers as they were.
                if !isSaving, headers.headers != saidAbout { outcome = nil }
            }

            Section {
                if headers.offersCloudflareAccess {
                    Button {
                        headers.addCloudflareAccess()
                    } label: {
                        Label("Add Cloudflare Access headers", systemImage: "cloud")
                    }
                    .accessibilityIdentifier("add-cloudflare-headers")
                }
                if headers.canAdd {
                    Button {
                        headers.add()
                    } label: {
                        Label("Add a header", systemImage: "plus")
                    }
                }
            } footer: {
                Text("Sent with every request to this server's main address: sign-in, covers, streams and downloads. Never to its address at home. The values are kept in this device's keychain.")
            }

            if headers.isIncomplete {
                // Still being typed: the first build said "needs a value"
                // in red the instant the Cloudflare names were added.
                EmptyView()
            } else if let problem = headers.problem {
                Section {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(QuietTypography.itemSubtitle)
                        .foregroundStyle(QuietColours.destructive)
                }
            } else if connection == nil, !headers.headers.isEmpty {
                Section {
                    Text("These are sent when you press Connect.")
                        .font(QuietTypography.itemSubtitle)
                        .foregroundStyle(QuietColours.textSecondary)
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Request headers")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func save(for id: UUID) {
        guard !isSaving else { return }
        isSaving = true
        let submitted = headers
        Task {
            let result = await submitted.save(to: servers, for: id)
            // What is saved is now what the page compares against, so Save
            // goes until something is changed again.
            saidAbout = submitted.headers
            // Only if the page still holds what was sent: something typed
            // while it was being saved is still to be saved.
            if headers.headers == submitted.headers {
                headers.settle(as: servers.requestHeaders(for: id))
            }
            outcome = result
            isSaving = false
        }
    }
}

/// One server's page: the form that connects one not yet saved, and the page
/// that manages one that is.
///
/// **A saved server's page is not a sign-in form** (1.4, FI6). It was titled
/// "Connect" over a server that was connected, with a greyed Connect in the
/// bar and every option the app has on one page. It is titled with the
/// server's name; the bar says Done until something about the sign-in is
/// changed, and then Cancel and Save; and under the status and the sign-in
/// is Advanced, two rows that each state their value.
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

    /// The saved server this page was opened on, if it was. Kept from then:
    /// a server connected for the first time on this page is still being
    /// connected until the page closes.
    @State private var managedID: UUID?
    /// What can be said of an address at home before one is typed.
    @State private var homeAdvice: HomeAddressAdvice?
    @State private var hasAppeared = false

    /// Either server takes a password or an API key (`ServerSetupForm`).
    ///
    /// **Filled in here, once.** It was filled in as the form appeared, and
    /// a form appears again each time a page pushed from it is popped: back
    /// from Request headers, an address half corrected was put back as it
    /// was saved (audit C2).
    init(kind: ServerKind, in servers: ServerStore) {
        self.kind = kind
        var form = ServerSetupForm(kind: kind)
        if let descriptor = servers.connection(kind: kind)?.descriptor {
            // With what it is sent now, so signing in again keeps it.
            form = ServerSetupForm(
                kind: kind, existing: descriptor, headers: servers.requestHeaders(for: descriptor.id),
                signedInByKey: servers.signsInByAPIKey(descriptor.id)
            )
            form.isOnSavedPage = true
            _managedID = State(initialValue: descriptor.id)
        }
        _form = State(initialValue: form)
    }

    private var isManaging: Bool { managedID != nil }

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
                        .onSubmit { focus = form.needsUsername ? .username : .password }

                    // An Audiobookshelf API key says whose it is.
                    if form.needsUsername {
                        TextField("Username", text: $form.username)
                            .textContentType(.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($focus, equals: .username)
                            .submitLabel(.next)
                            .onSubmit { focus = .password }
                    }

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
                        // `nil` was not enough: an address over a secure
                        // field is a sign-in to iOS whatever is said here, and
                        // a one-time code is the type offered neither the
                        // Passwords bar nor "Save Password?" (§3.115).
                        .textContentType(form.usesAPIKey ? .oneTimeCode : .password)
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
                        // Whole sentences, Core's: this was "Show " and the
                        // field's name in lower case, which VoiceOver read as
                        // "Show api key", in English in every language.
                        .accessibilityLabel(
                            Text(verbatim: form.revealLabel(isRevealed: revealPassword))
                        )
                    }
                } header: {
                    if isManaging { Text("Connection details") } else { Text(kind.displayName) }
                } footer: {
                    // On a saved server: what Save will mean, before it is
                    // pressed (`ServerSetupForm.savedFooter`).
                    Text(isManaging ? form.savedFooter : form.footer)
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

                if isManaging, let existingConnection {
                    // What most listeners never open, each row saying what
                    // it is set to: a page of options is read as a list of
                    // things not yet done.
                    Section {
                        requestHeadersRow
                        NavigationLink {
                            HomeAddressPage(connection: existingConnection, advice: homeAdvice)
                        } label: {
                            LabeledContent("At home") {
                                Text(HomeAddressAdvice.summary(
                                    saved: existingConnection.descriptor.homeURL,
                                    isReachedDirectly: homeAdvice?.isReachedDirectly ?? false
                                ))
                            }
                        }
                        .accessibilityIdentifier("at-home")
                    } header: {
                        Text("Advanced")
                    } footer: {
                        Text("Request headers are for a server behind an access gateway such as Cloudflare Access. At home is for a second address on your own network.")
                    }
                } else {
                    // For a server behind an access gateway. One row here,
                    // and its own page: most listeners never need it, and
                    // those who do need it before the first sign-in can work.
                    Section {
                        requestHeadersRow
                    } footer: {
                        Text("For a server behind an access gateway such as Cloudflare Access.")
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
            .navigationTitle(isManaging ? Text(verbatim: kind.displayName) : Text("Connect"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // A saved server with nothing changed has nothing to cancel
                // and nothing to save: Done. Once the sign-in differs from
                // what is saved, the two that an edited page has.
                if !isManaging || isEditingSaved {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            connecting?.cancel()
                            dismiss()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if state == .testing {
                        ProgressView()
                    } else if !isManaging {
                        Button("Connect") { startConnecting() }
                            .disabled(!form.canSubmit)
                    } else if isEditingSaved {
                        Button("Save") { startConnecting() }
                            .disabled(!form.canSubmit)
                            .accessibilityIdentifier("save-server")
                    } else {
                        Button("Done") { dismiss() }
                            .accessibilityIdentifier("server-done")
                    }
                }
            }
            .onAppear(perform: focusOnce)
            .task(id: existingConnection?.descriptor.baseURL) {
                guard isManaging, let descriptor = existingConnection?.descriptor else { return }
                homeAdvice = await HomeAddressAdvice.advice(
                    for: descriptor, among: servers.connections.map(\.descriptor)
                )
            }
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

    /// Something about a saved server's sign-in differs from what is saved,
    /// or a save is on its way or has just been made.
    private var isEditingSaved: Bool {
        guard isManaging else { return false }
        if form.hasChanged { return true }
        switch state {
        case .editing: return false
        case .testing, .failed, .untrusted, .succeeded: return true
        }
    }

    /// One row to the headers' own page, saying whether any are sent.
    private var requestHeadersRow: some View {
        NavigationLink {
            RequestHeadersPage(headers: $form.headers, connection: isManaging ? existingConnection : nil)
        } label: {
            LabeledContent("Request headers") {
                Text(RequestHeaderForm.summary(of: form.headers.headers))
            }
        }
        .accessibilityIdentifier("request-headers")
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

    /// The keyboard, the first time only: a form appears again each time a
    /// page pushed from it is popped.
    private func focusOnce() {
        guard !hasAppeared else { return }
        hasAppeared = true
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
