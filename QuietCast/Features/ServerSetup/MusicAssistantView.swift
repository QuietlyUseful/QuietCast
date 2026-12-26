import QuietCastCore
import SwiftUI

/// Connecting to Music Assistant, from the list of servers.
///
/// Laid out as the two media servers' form is. What differs is that its address
/// is usually found for the listener, and that someone who signs in to it with
/// Home Assistant has no password there and needs a token.
struct MusicAssistantView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(SpeakerStore.self) private var speakers
    @State private var finder = MusicAssistantFinder()
    @State private var address = ""
    @State private var usesToken = false
    @State private var username = ""
    @State private var secret = ""
    @State private var failure: String?
    @State private var connecting: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            Form {
                if speakers.isConnected { connected } else { setup }
            }
            // "Connect", as the media servers' form has it: between Cancel and
            // Connect there is no room for the name in German.
            .navigationTitle(speakers.isConnected ? "Music Assistant" : "Connect")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if speakers.isConnected {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                } else {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        if connecting != nil {
                            ProgressView()
                        } else {
                            Button("Connect", action: connect).disabled(!canConnect)
                        }
                    }
                }
            }
            .task { await speakers.refresh() }
            .onAppear { if !speakers.isConnected { finder.start() } }
            .onDisappear {
                finder.stop()
                connecting?.cancel()
            }
            .onChange(of: finder.found) { _, found in
                // One, and nothing typed: there is nothing to choose.
                if address.isEmpty, found.count == 1 { address = found[0].absoluteString }
            }
        }
    }

    private var canConnect: Bool {
        !address.isEmpty && !secret.isEmpty && (usesToken || !username.isEmpty)
    }

    @ViewBuilder
    private var setup: some View {
        Section {
            Text("Carry on listening on a speaker. Music Assistant is a free, self-hosted server that plays to speakers around your home. Connect it, and the player can send what you are listening to there, from the same place.")
                .font(QuietTypography.itemSubtitle)
                .foregroundStyle(QuietColours.textSecondary)
        }
        if !finder.found.isEmpty {
            Section("Found on your network") {
                ForEach(finder.found, id: \.self) { url in
                    Button {
                        QuietHaptics.selection.play()
                        address = url.absoluteString
                    } label: {
                        HStack {
                            Label(url.absoluteString, systemImage: "hifispeaker")
                                .foregroundStyle(QuietColours.textPrimary)
                            Spacer()
                            if address == url.absoluteString {
                                Image(systemName: "checkmark").foregroundStyle(QuietColours.accent)
                            }
                        }
                        .quietTappableRow()
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(address == url.absoluteString ? .isSelected : [])
                }
            }
        }
        Section {
            TextField("Address", text: $address, prompt: Text(verbatim: "192.168.1.10:8095"))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .textContentType(.URL)
            Picker("Sign in with", selection: $usesToken) {
                Text("Password").tag(false)
                Text("Access token").tag(true)
            }
            .pickerStyle(.segmented)
            .onChange(of: usesToken) { secret = ""; failure = nil }
            if !usesToken {
                TextField("Username", text: $username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textContentType(.username)
            }
            SecureField(usesToken ? "Access token" : "Password", text: $secret)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textContentType(usesToken ? nil : .password)
                .submitLabel(.go)
                .onSubmit { if canConnect { connect() } }
        } footer: {
            Text(usesToken
                ? "For anyone who signs in to Music Assistant with Home Assistant. In Music Assistant, open Settings, then Profile, then Security, and create a long-lived access token."
                : "The username and password you use for Music Assistant. QuietCast exchanges the password for a token and stores only the token.")
        }
        if let warning = ServerStore.parseBaseURL(address).flatMap({ transportWarning(for: $0) }) {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Label(warning.title, systemImage: "lock.open.trianglebadge.exclamationmark.fill")
                        .font(QuietTypography.itemTitle)
                        .foregroundStyle(warning.isSevere ? QuietColours.destructive : QuietColours.warning)
                    Text(warning.detail)
                        .font(QuietTypography.itemSubtitle)
                        .foregroundStyle(QuietColours.textSecondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
        if let failure {
            Section {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .font(QuietTypography.itemSubtitle)
                    .foregroundStyle(QuietColours.destructive)
            }
        }
        Section {} footer: {
            Text("Music Assistant plays from your servers itself, so it needs them too. In its Settings, under Music sources, add OpenSubsonic for Navidrome, and Audiobookshelf.")
        }
    }

    @ViewBuilder
    private var connected: some View {
        Section {
            LabeledContent("Address", value: speakers.address?.absoluteString ?? "")
        } footer: {
            Text("While something is playing, open the player and tap the speaker button to choose where it carries on.")
        }
        if let problem = speakers.problem {
            Section {
                Label(problem.message, systemImage: "exclamationmark.triangle.fill")
                    .font(QuietTypography.itemSubtitle)
                Button("Try again") { Task { await speakers.refresh() } }
            }
        }
        if !speakers.speakers.isEmpty {
            Section("Speakers") {
                ForEach(speakers.available + speakers.offline) { speaker in
                    LabeledContent {
                        if !speaker.isAvailable { Text("Offline") }
                    } label: {
                        Text(speaker.name)
                    }
                }
            }
        }
        Section {
            Button("Disconnect", role: .destructive) {
                QuietHaptics.removal.play()
                speakers.disconnect()
                finder.start()
            }
            .accessibilityIdentifier("Disconnect")
        }
    }

    private func connect() {
        failure = nil
        let signIn: SpeakerStore.SignIn = usesToken ? .token(secret) : .password(username: username, password: secret)
        connecting = Task {
            defer { connecting = nil }
            do {
                try await speakers.connect(to: address, using: signIn)
                secret = ""
                finder.stop()
                QuietHaptics.success.play()
            } catch {
                guard !Task.isCancelled else { return }
                QuietHaptics.failure.play()
                failure = (error as? SpeakerError ?? .unreachable).message
            }
        }
    }
}
