import Foundation
import Observation

/// A speaker Music Assistant can play on.
public struct Speaker: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let isAvailable: Bool
    /// What it is playing now, when it is playing something.
    public let nowPlaying: String?
    public let isPlaying: Bool

    public init(id: String, name: String, isAvailable: Bool = true, nowPlaying: String? = nil, isPlaying: Bool = false) {
        self.id = id
        self.name = name
        self.isAvailable = isAvailable
        self.nowPlaying = nowPlaying
        self.isPlaying = isPlaying
    }
}

/// Why something to do with Music Assistant did not work, in terms of what the
/// listener can do about it.
public enum SpeakerError: Error, Equatable, Sendable {
    case invalidAddress
    /// iOS will not send a token in the clear to this address.
    case needsHTTPS(host: String)
    case tokenRefused
    /// A token just typed on Music Assistant's own page was refused: nothing
    /// is saved, so there is nothing to "connect again" and nowhere to go.
    case typedTokenRefused
    case signInRefused
    case notMusicAssistant
    case unreachable
    /// It was asked to play and no answer came: it may have started.
    case noAnswer
    /// Music Assistant has no Navidrome, or no Audiobookshelf, of its own.
    case notLinked(ServerKind)
    /// It has one, and not this item: another server, or not scanned yet.
    case itemNotFound(title: String)
    case refused(String?)
    case nothingPlaying

    public var message: String {
        switch self {
        case .invalidAddress:
            CoreStrings.text("Enter Music Assistant's address, such as http://192.168.1.10:8095.")
        case let .needsHTTPS(host):
            PlaintextPolicy.refusalText(host: host)
        case .tokenRefused:
            CoreStrings.text("Music Assistant didn't accept the sign-in. Connect it again in Settings → Servers.")
        case .typedTokenRefused:
            CoreStrings.text("Music Assistant didn't accept that access token. Check that all of it was copied, and that it has not been removed in Music Assistant.")
        case .signInRefused:
            CoreStrings.text("That username or password wasn't accepted. If you sign in to Music Assistant with Home Assistant, use an access token instead.")
        case .notMusicAssistant:
            CoreStrings.text("That address answered, but not as Music Assistant. Check the address and the port, which is usually 8095.")
        case .unreachable:
            CoreStrings.text("Music Assistant can't be reached. Check that it is running and that you are on the same network.")
        case .noAnswer:
            CoreStrings.text("The speaker didn't answer in time. It may still start.")
        case let .notLinked(kind):
            CoreStrings.text("Music Assistant isn't connected to \(kind.displayName). Add it there as a music source first.")
        case let .itemNotFound(title):
            CoreStrings.text("Music Assistant can't find \(title). Check that it is connected to the same server as QuietCast.")
        case let .refused(detail):
            detail ?? CoreStrings.text("Music Assistant couldn't play this on that speaker.")
        case .nothingPlaying:
            CoreStrings.text("There is nothing playing to send.")
        }
    }
}

/// What a speaker took over from the phone, for bringing it back.
public struct Handover: Codable, Equatable, Sendable {
    public let speakerID: Speaker.ID
    public let speakerName: String
    public let kind: MediaKind
    /// What it is on now: the next track, by the time it is looked at again.
    public internal(set) var title: String
    public internal(set) var isPlaying: Bool
    /// Which of the items handed over it is on, for its cover. `nil` in a
    /// record kept by a build that did not write it.
    public internal(set) var itemID: MediaID?

    /// Music moves by track. A book or an episode moves by seconds only:
    /// "next" on a queue of one book is the end of the book, and a listener's
    /// place with it (§3.91).
    public var movesByTrack: Bool { !kind.isSpokenWord }
}

/// A move within what a speaker was handed.
public enum SpeakerMove: Equatable, Sendable {
    case next
    case previous
    /// Forward, or back when negative.
    case skip(seconds: Int)
}

/// Handing what is playing to a speaker, through the listener's own Music
/// Assistant (§3.101).
///
/// **It plays from the servers itself.** Nothing is streamed from the phone:
/// Music Assistant is told which item and from where, and fetches it from the
/// same Navidrome or Audiobookshelf. That works because it knows an item by the
/// id the server gave it, which is the id QuietCast has (`uri(for:instance:)`).
///
/// Not a `ServerKind`: it is the source of no library, and everything that
/// switches over one would have to learn a third answer that is always "no".
@MainActor
@Observable
public final class SpeakerStore {

    /// One request: where, with which token, and the JSON to post. The answer's
    /// status and body. A closure, so a test and the showcase need no network.
    public typealias Send = @Sendable (URL, String, Data) async throws -> (Int, Data)

    public private(set) var address: URL?
    public private(set) var speakers: [Speaker] = []
    public private(set) var isRefreshing = false
    /// Why the last refresh failed, or `nil`.
    public private(set) var problem: SpeakerError?
    /// The speaker being asked to play.
    public private(set) var sendingTo: Speaker.ID?

    /// What a speaker is playing for this phone, until it is brought back or
    /// the speaker goes on to something else.
    public private(set) var handover: Handover? {
        didSet {
            guard handover != oldValue else { return }
            // Another speaker's volume is not this one's.
            if handover?.speakerID != oldValue?.speakerID { forgetVolume() }
            if let handover, let data = try? JSONEncoder().encode(handover) {
                defaults.set(data, forKey: Self.handoverKey)
            } else {
                defaults.removeObject(forKey: Self.handoverKey)
            }
        }
    }
    /// Being brought back to the phone.
    public private(set) var isReturning = false
    /// The queue as it was handed over. In memory: after a relaunch the saved
    /// queue of that kind is the same one, unless another has replaced it.
    @ObservationIgnored private var handedOverQueue: PlaybackSnapshot?
    /// How many times running the speaker has not had this phone's item.
    @ObservationIgnored private var misses = 0
    /// One look at the speaker at a time: the bar and the sheet both ask, and
    /// two answers to one moment would count as two misses.
    @ObservationIgnored private var isLookingAtSpeaker = false
    /// Until when a speaker that holds nothing is only changing track.
    @ObservationIgnored private var settlingUntil: ContinuousClock.Instant?
    @ObservationIgnored var settlingTime: Duration = .seconds(6)

    /// How loud the speaker with this phone's audio is, 0 to 100. `nil` until
    /// it has answered, and for a speaker whose volume Music Assistant cannot
    /// set: there is then no slider, not a slider that does nothing.
    public private(set) var handoverVolume: Int?
    /// A group's volume is set as a whole, by a command of its own.
    @ObservationIgnored private var volumeIsTheGroups = false
    /// The last volume the speaker is known to have.
    @ObservationIgnored private var volumeConfirmed: Int?
    /// The newest the slider has asked for and not yet been sent.
    @ObservationIgnored private var volumeWanted: Int?
    @ObservationIgnored private var volumeSender: Task<Void, Never>?
    /// Counts the slider's moves, so an answer asked for before one is known
    /// to be older than the finger.
    @ObservationIgnored private var volumeEdits = 0

    public var isConnected: Bool { address != nil }

    /// What the Servers list says of Music Assistant, and in which colour.
    ///
    /// **`isConnected` means an address is saved, not that anything answers
    /// there.** The row read "Connected", in green, from that alone: with
    /// Music Assistant switched off, or the phone away from home, it went on
    /// saying so beside a Navidrome row that said the truth (2026-12-27).
    /// The last refresh's failure is known (`problem`), so the row says it.
    public var connectionSummary: (text: String, tone: ServerConnectionSummary.Tone) {
        guard isConnected else { return (CoreStrings.text("Not connected"), .neutral) }
        switch problem {
        case nil: return (CoreStrings.text("Connected"), .success)
        case .tokenRefused, .signInRefused: return (CoreStrings.text("Sign in again"), .failure)
        default: return (CoreStrings.text("Not answering"), .failure)
        }
    }
    public var available: [Speaker] { speakers.filter(\.isAvailable) }
    public var offline: [Speaker] { speakers.filter { !$0.isAvailable } }

    @ObservationIgnored private let defaults: any KeyValueStore
    @ObservationIgnored private let credentials: any CredentialStoring
    @ObservationIgnored private let send: Send
    /// The token, once it has been read. **It was read from the Keychain for
    /// every command, on the main actor**: twice every three seconds with a
    /// speaker's controls open (1.4, FI5). Forgotten wherever the saved one
    /// changes or goes, and when Music Assistant refuses it.
    @ObservationIgnored private var heldToken: String?
    @ObservationIgnored var commandLimit: Duration = .seconds(10)
    /// Starting a speaker is slower than asking about one: it wakes up, joins
    /// its group and buffers before the command returns.
    @ObservationIgnored var playLimit: Duration = .seconds(30)

    static let addressKey = "quietcast.musicAssistant.address"
    static let lastSpeakerKey = "quietcast.musicAssistant.lastSpeaker"
    static let handoverKey = "quietcast.musicAssistant.handover"
    /// Whether the token was made by signing in here, and so is ours to revoke.
    static let ownsTokenKey = "quietcast.musicAssistant.ownsToken"
    /// There is one Music Assistant, so its token has one place. Fixed, so a
    /// token left in the Keychain by a deleted app can be found and removed.
    static let tokenID = UUID(uuidString: "6D757369-6361-4173-A973-74616E740000")!
    /// The most of a queue to hand over.
    static let longestQueue = 200

    public init(
        defaults: any KeyValueStore = PlatformDefaults.standard,
        credentials: any CredentialStoring = PlatformCredentials.speakers(),
        send: Send? = nil
    ) {
        self.defaults = defaults
        self.credentials = credentials
        self.send = send ?? SpeakerTransport.live
        address = defaults.string(forKey: Self.addressKey).flatMap(URL.init(string:))
        handover = address == nil ? nil : defaults.data(forKey: Self.handoverKey).flatMap { try? JSONDecoder().decode(Handover.self, from: $0) }
    }

    /// Clears a token that outlived the address it was for: the Keychain is not
    /// emptied when an app is deleted.
    public func discardOrphanedToken() {
        guard address == nil else { return }
        heldToken = nil
        try? credentials.delete(for: Self.tokenID)
    }

    // MARK: - Connecting

    /// The addresses to try for what was typed. Without a scheme, a local name
    /// is tried on Music Assistant's own port in the clear, which is how it is
    /// installed, and anything else over HTTPS only.
    static func candidates(for input: String) -> [URL] {
        let typed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = ServerStore.parseBaseURL(typed), let host = parsed.host() else { return [] }
        if typed.contains("://") { return [parsed] }
        guard PlaintextPolicy.isLocalToTransportSecurity(host.lowercased()) else { return [parsed] }
        guard var plain = URLComponents(url: parsed, resolvingAgainstBaseURL: false) else { return [parsed] }
        plain.scheme = "http"
        if plain.port == nil { plain.port = 8095 }
        return [plain.url, parsed].compactMap { $0 }
    }

    /// How the listener signs in. A password is exchanged for a token and not
    /// kept. Someone who signs in to Music Assistant with Home Assistant has no
    /// password there, which is what the token is for: that sign-in returns only
    /// to a web address, never to an app (2.11.2 refuses the return address).
    public enum SignIn: Sendable {
        case password(username: String, password: String)
        case token(String)
    }

    /// Checks an address and a token by asking for the speakers, and keeps them
    /// only if that works.
    public func connect(to input: String, token: String) async throws {
        try await connect(to: input, using: .token(token))
    }

    public func connect(to input: String, using signIn: SignIn) async throws {
        let candidates = Self.candidates(for: input)
        guard !candidates.isEmpty else { throw SpeakerError.invalidAddress }
        var failure: SpeakerError?
        for url in candidates {
            if url.scheme == "http", let host = url.host(), !PlaintextPolicy.app.allowsPlaintext(to: host) {
                throw SpeakerError.needsHTTPS(host: host)
            }
            do {
                let token: String
                let isOurs: Bool
                switch signIn {
                case let .token(typed):
                    token = typed.trimmingCharacters(in: .whitespacesAndNewlines)
                    isOurs = false
                    guard !token.isEmpty else { throw SpeakerError.typedTokenRefused }
                case let .password(username, password):
                    token = try await self.token(at: url, username: username, password: password)
                    isOurs = true
                }
                let found: [Speaker]
                do {
                    found = try await Self.players(from: command("players/all", at: url, token: token))
                } catch SpeakerError.tokenRefused {
                    // Said for the page it is on. "Connect it again in
                    // Settings → Servers" is for a saved token that stopped
                    // working, read from somewhere else in the app; here the
                    // listener is in Settings → Servers, connecting it.
                    if case .token = signIn { throw SpeakerError.typedTokenRefused }
                    throw SpeakerError.tokenRefused
                }
                try credentials.save(.bearerToken(token), for: Self.tokenID)
                heldToken = token
                defaults.set(isOurs, forKey: Self.ownsTokenKey)
                defaults.set(url.absoluteString, forKey: Self.addressKey)
                address = url
                speakers = sorted(found)
                problem = nil
                ServerLog.connection.info("Connected to Music Assistant, \(found.count, privacy: .public) speaker(s)")
                return
            } catch let error as SpeakerError {
                // The first address to say something definite is the answer;
                // the second would only bury it under "can't be reached".
                if error != .unreachable { throw error }
                failure = error
            }
        }
        throw failure ?? .unreachable
    }

    /// Signs in, and swaps the session that gives for a token of the phone's
    /// own: a session ends after ninety days whatever is done with it, and a
    /// token lasts a year. An account not allowed to make one keeps the session.
    private func token(at address: URL, username: String, password: String) async throws -> String {
        struct Answer: Decodable { let access_token: String?; let token: String? }
        let body = try JSONSerialization.data(withJSONObject: [
            "provider_id": "builtin",
            "credentials": ["username": username.trimmingCharacters(in: .whitespacesAndNewlines), "password": password],
            "device_name": "QuietCast"
        ] as [String: Any])
        let send = send
        let url = address.appending(path: "auth/login")
        let answer = await AppServices.answer(within: commandLimit) { () -> (Int, Data)? in try? await send(url, "", body) }
        guard let (status, data) = answer ?? nil else { throw SpeakerError.unreachable }
        guard status != 401, status != 403 else { throw SpeakerError.signInRefused }
        guard let reply = try? JSONDecoder().decode(Answer.self, from: data) else { throw SpeakerError.notMusicAssistant }
        guard let session = reply.access_token ?? reply.token else { throw SpeakerError.signInRefused }
        guard let made = try? await command("auth/token/create", ["name": "QuietCast"], at: address, token: session),
              let lasting = try? JSONDecoder().decode(String.self, from: made), !lasting.isEmpty
        else { return session }
        _ = try? await command("auth/logout", at: address, token: session)
        return lasting
    }

    public func disconnect() {
        // A token made here is revoked there; one the listener made is theirs.
        if defaults.bool(forKey: Self.ownsTokenKey), let address, case let .bearerToken(token)? = try? credentials.credential(for: Self.tokenID) {
            Task { _ = try? await command("auth/logout", at: address, token: token) }
        }
        defaults.removeObject(forKey: Self.ownsTokenKey)
        handover = nil
        handedOverQueue = nil
        heldToken = nil
        try? credentials.delete(for: Self.tokenID)
        defaults.removeObject(forKey: Self.addressKey)
        defaults.removeObject(forKey: Self.lastSpeakerKey)
        address = nil
        speakers = []
        problem = nil
    }

    public func refresh() async {
        guard let address, !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            let found = try await Self.players(from: command("players/all"))
            guard self.address == address else { return }
            speakers = sorted(found)
            problem = nil
        } catch {
            guard self.address == address else { return }
            problem = error as? SpeakerError ?? .unreachable
        }
    }

    // MARK: - Playing

    /// Carries on, on `speaker`, with what `player` is playing.
    ///
    /// The phone pauses first, so its place is the place sent, and is put away
    /// only once the speaker has taken over. A stop, not a dismissal: Home keeps
    /// the card, and picking the book up again there asks the server how far the
    /// speaker got rather than going back to where the phone left off.
    public func play(on speaker: Speaker, from player: PlaybackController) async throws {
        guard sendingTo == nil else { return }
        guard let item = player.item else { throw SpeakerError.nothingPlaying }
        sendingTo = speaker.id
        defer { sendingTo = nil }

        let queue = player.snapshot
        let wasPlaying = player.isPlaying
        let isSpoken = item.kind.isSpokenWord
        let following = player.queue.upNext.prefix { $0.id.kind == item.id.kind }.prefix(Self.longestQueue - 1).map(\.id)
        do {
            // Before the phone is touched: most of what can go wrong goes wrong
            // here, and the listener should not lose their audio to find out.
            let instance = try await instance(holding: item)
            player.pause()
            let place = player.itemTime
            let start = player.duration > 0 && place >= player.duration - 1 ? 0 : place
            let first = Self.uri(for: item.id, instance: instance)
            let rest = following.map { Self.uri(for: $0, instance: instance) }

            if isSpoken {
                _ = try await command(
                    "player_queues/play_media",
                    ["queue_id": speaker.id, "media": first, "option": "replace", "start_position": start.rounded()],
                    limit: playLimit
                )
                // Neither is worth undoing a handover for.
                if player.speed != .x1 {
                    _ = try? await command("player_queues/set_playback_speed", ["queue_id": speaker.id, "speed": player.speed.rawValue])
                }
                if !rest.isEmpty {
                    _ = try? await command("player_queues/play_media", ["queue_id": speaker.id, "media": rest, "option": "add"])
                }
            } else {
                // In the order they are in here, which a shuffle has settled.
                _ = try await command(
                    "player_queues/play_media",
                    ["queue_id": speaker.id, "media": [first] + rest, "option": "replace", "shuffle": false],
                    limit: playLimit
                )
                // A start position is for books and episodes only.
                if start > 5 {
                    _ = try? await command("player_queues/seek", ["queue_id": speaker.id, "position": Int(start)])
                }
            }
        } catch {
            let reason = error as? SpeakerError ?? .unreachable
            // Not after silence: the speaker may be about to start.
            if wasPlaying, reason != .noAnswer, player.item?.id == item.id, !player.isPlaying { player.resume() }
            ServerLog.connection.error("Handing over to a speaker failed: \(Self.shape(of: reason), privacy: .public)")
            throw reason
        }
        defaults.set(speaker.id, forKey: Self.lastSpeakerKey)
        speakers = sorted(speakers)
        handedOverQueue = queue
        misses = 0
        handover = Handover(speakerID: speaker.id, speakerName: speaker.name, kind: item.kind, title: item.title, isPlaying: true, itemID: item.id)
        // Unless something else was started here meanwhile.
        if player.item?.id == item.id, !player.isPlaying { player.stop() }
        ServerLog.connection.info("Handed \(item.kind.rawValue, privacy: .public) over to a speaker")
    }

    // MARK: - Bringing it back

    /// Where a speaker has got to.
    private struct Place {
        /// The ids its item has on the listener's servers. More than one, for a
        /// track Music Assistant has matched with another copy of itself.
        let ids: Set<String>
        let title: String?
        let seconds: TimeInterval
        let isPlaying: Bool

        func holds(_ id: MediaID) -> Bool { ids.contains(SpeakerStore.remoteName(of: id)) }
    }

    nonisolated private static func remoteName(of id: MediaID) -> String {
        id.kind == .podcast ? "\(id.remoteID)\(id.subID.map { " \($0)" } ?? "")" : id.remoteID
    }

    /// `nil` when the speaker holds nothing.
    private func place(on speaker: Speaker.ID, limit: Duration? = nil) async throws -> Place? {
        struct Queue: Decodable {
            struct Mapping: Decodable { let item_id: String }
            struct Media: Decodable { let name: String?; let provider_mappings: [Lossy<Mapping>]? }
            struct Item: Decodable { let media_item: Media? }
            let state: String?
            let elapsed_time: Double?
            let current_item: Item?
        }
        let queue: Queue? = try Self.decode(await command("player_queues/get", ["queue_id": speaker], limit: limit))
        guard let queue, let media = queue.current_item?.media_item else { return nil }
        return Place(
            ids: Set((media.provider_mappings ?? []).compactMap(\.value?.item_id)),
            title: media.name, seconds: max(0, queue.elapsed_time ?? 0), isPlaying: queue.state == "playing"
        )
    }

    /// Brings the bar up to date, and takes it away once the speaker is on to
    /// something this phone did not give it. Silence is not that: the phone may
    /// only have left the house.
    public func refreshHandover(savedQueue: PlaybackSnapshot?) async {
        guard let was = handover, !isReturning, sendingTo == nil, !isLookingAtSpeaker else { return }
        isLookingAtSpeaker = true
        defer { isLookingAtSpeaker = false }
        guard let place = try? await place(on: was.speakerID) as Place?? else { return }
        guard handover?.speakerID == was.speakerID, !isReturning else { return }
        // Twice running, because Music Assistant can show an empty queue for a
        // moment while it starts a stream (seen on 2.11.2, 2026-12-25).
        guard let place, let entry = (handedOverQueue ?? savedQueue)?.entries.first(where: { place.holds($0.id) }) else {
            // And not at all just after it was told to change track here.
            if let settlingUntil, ContinuousClock.now < settlingUntil { return }
            misses += 1
            if misses > 1 { handover = nil }
            return
        }
        misses = 0
        handover?.title = place.title ?? was.title
        handover?.isPlaying = place.isPlaying
        handover?.itemID = entry.id
    }

    /// The item the speaker is on, as the phone knows it: its cover.
    public func handoverEntry(savedQueue: PlaybackSnapshot?) -> MediaEntry? {
        guard let id = handover?.itemID else { return nil }
        return (handedOverQueue ?? savedQueue)?.entries.first { $0.id == id }
    }

    /// Play or pause, on the speaker.
    public func toggleSpeaker() async {
        guard let was = handover else { return }
        handover?.isPlaying.toggle()
        if (try? await command(was.isPlaying ? "player_queues/pause" : "player_queues/play", ["queue_id": was.speakerID])) == nil {
            handover?.isPlaying = was.isPlaying
        }
    }

    /// Stops the speaker, and forgets it had anything of this phone's.
    public func stopSpeaker() async {
        guard let was = handover else { return }
        handover = nil
        _ = try? await command("player_queues/stop", ["queue_id": was.speakerID])
    }

    // MARK: - The speaker's own controls

    /// Moves the speaker within what it was handed: a track either way for
    /// music, seconds either way for anything.
    ///
    /// A book or an episode is never sent "next" or "previous", whoever asks:
    /// see `Handover.movesByTrack`.
    public func moveSpeaker(_ move: SpeakerMove) async {
        guard let was = handover, !isReturning else { return }
        let sent: Data?
        switch move {
        case .next, .previous:
            guard was.movesByTrack else { return }
            // Its queue reads as empty for a moment between two tracks.
            settlingUntil = ContinuousClock.now + settlingTime
            sent = try? await command(move == .next ? "player_queues/next" : "player_queues/previous", ["queue_id": was.speakerID])
        case let .skip(seconds):
            guard seconds != 0 else { return }
            sent = try? await command("player_queues/skip", ["queue_id": was.speakerID, "seconds": seconds])
        }
        if sent == nil { ServerLog.connection.info("A speaker did not take a move") }
    }

    /// Asks the speaker how loud it is.
    public func refreshVolume() async {
        // What is on its way there is newer than anything it can say.
        guard let was = handover, volumeSender == nil else { return }
        let edits = volumeEdits
        struct Player: Decodable {
            let type: String?
            let volume_level: Double?
            let group_volume: Double?
            let group_members: [String]?
        }
        guard let player: Player = try? Self.decode(await command("players/get", ["player_id": was.speakerID])) else { return }
        guard handover?.speakerID == was.speakerID, volumeEdits == edits, volumeSender == nil else { return }
        let isGroup = player.type == "group" || (player.group_members?.count ?? 0) > 1
        let groups = isGroup ? player.group_volume : nil
        volumeIsTheGroups = groups != nil
        volumeConfirmed = (groups ?? player.volume_level).map { min(100, max(0, Int($0.rounded()))) }
        handoverVolume = volumeConfirmed
    }

    /// Sets the speaker's volume, 0 to 100.
    ///
    /// Made for a slider: the number shown changes at once, one command is on
    /// its way at a time, and only the newest value waiting is sent after it,
    /// so a drag is a few commands and ends on the value the finger left.
    public func setSpeakerVolume(_ level: Int) {
        guard let was = handover, handoverVolume != nil else { return }
        let level = min(100, max(0, level))
        guard level != (volumeWanted ?? handoverVolume) else { return }
        handoverVolume = level
        volumeWanted = level
        volumeEdits += 1
        guard volumeSender == nil else { return }
        let name = volumeIsTheGroups ? "players/cmd/group_volume" : "players/cmd/volume_set"
        volumeSender = Task {
            var sent: Int?
            while let wanted = volumeWanted, wanted != sent, handover?.speakerID == was.speakerID {
                do {
                    _ = try await command(name, ["player_id": was.speakerID, "volume_level": wanted])
                    sent = wanted
                    if handover?.speakerID == was.speakerID { volumeConfirmed = wanted }
                } catch {
                    guard handover?.speakerID == was.speakerID else { break }
                    // Refused: this speaker's volume is not Music Assistant's
                    // to set. Out of reach: the slider goes back to the truth.
                    if case SpeakerError.refused = error { volumeConfirmed = nil }
                    handoverVolume = volumeConfirmed
                    break
                }
            }
            volumeWanted = nil
            volumeSender = nil
        }
    }

    /// For a test: until the slider's last value has been sent.
    func volumeSettled() async {
        await volumeSender?.value
    }

    private func forgetVolume() {
        handoverVolume = nil
        volumeConfirmed = nil
        volumeWanted = nil
        volumeIsTheGroups = false
        volumeEdits += 1
        settlingUntil = nil
    }

    /// Carries on here from where the speaker has got to, and stops it there.
    ///
    /// The speaker is stopped only once its place is known. When it cannot be
    /// asked, away from home or with Music Assistant off, the phone carries on
    /// from its own saved place: someone who asked for audio gets audio.
    public func carryOnHere(with player: PlaybackController, savedQueue: PlaybackSnapshot?) async {
        guard let was = handover, !isReturning, let queue = handedOverQueue ?? savedQueue else { return }
        isReturning = true
        defer { isReturning = false }
        let place = (try? await place(on: was.speakerID)) ?? nil
        // From where it was handed over, so of two the same it is the later.
        let slots = Array(queue.entries.indices)
        let slot = place.flatMap { place in
            slots.dropFirst(queue.index).first { place.holds(queue.entries[$0].id) } ?? slots.first { place.holds(queue.entries[$0].id) }
        }
        handover = nil
        handedOverQueue = nil
        guard let place, let slot else {
            ServerLog.connection.info("Carrying on here from the phone's own place")
            await player.play(queue, beginPaused: false)
            return
        }
        _ = try? await command("player_queues/stop", ["queue_id": was.speakerID])
        ServerLog.connection.info("Brought \(was.kind.rawValue, privacy: .public) back from a speaker")
        await player.play(queue.moved(to: slot), at: place.seconds)
    }

    /// Where a book or an episode started here some other way, from its page or
    /// the car, should begin: where the speaker has got to with it. The speaker
    /// stops, unless it is only being cued here.
    ///
    /// Asked on the way to making a sound, so it is not waited for long.
    func startPosition(for id: MediaID, isCue: Bool) async -> TimeInterval? {
        guard let was = handover, was.kind == id.kind, id.kind.isSpokenWord, !isReturning,
              let place = (try? await place(on: was.speakerID, limit: .seconds(3))) ?? nil, place.holds(id)
        else { return nil }
        if !isCue {
            handover = nil
            handedOverQueue = nil
            Task { _ = try? await command("player_queues/stop", ["queue_id": was.speakerID]) }
        }
        return place.seconds
    }

    /// How Music Assistant names an item: its provider, the type, and the id
    /// the server gave it. An episode's is the show's and its own, with a space
    /// between. Checked against 2.11.2, 2026-12-25.
    static func uri(for id: MediaID, instance: String) -> String {
        switch id.kind {
        case .music: "\(instance)://track/\(id.remoteID)"
        case .audiobook: "\(instance)://audiobook/\(id.remoteID)"
        case .podcast: "\(instance)://podcast_episode/\(id.remoteID)\(id.subID.map { " \($0)" } ?? "")"
        }
    }

    /// Which of Music Assistant's connections has this item. There can be two
    /// Navidromes there and only one of them is this one, so each is asked.
    private func instance(holding item: PlaybackItem) async throws -> String {
        let domain = item.kind == .music ? "opensubsonic" : "audiobookshelf"
        struct Provider: Decodable { let domain: String; let instance_id: String; let available: Bool? }
        let providers: [Lossy<Provider>] = try Self.decode(await command("providers"))
        let matching = providers.compactMap(\.value).filter { $0.domain == domain && $0.available != false }
        guard !matching.isEmpty else { throw SpeakerError.notLinked(item.kind == .music ? .navidrome : .audiobookshelf) }
        for provider in matching {
            do {
                _ = try await command("music/item_by_uri", ["uri": Self.uri(for: item.id, instance: provider.instance_id)])
                return provider.instance_id
            } catch SpeakerError.refused {
                continue
            }
        }
        throw SpeakerError.itemNotFound(title: item.title)
    }

    // MARK: - Asking

    private func command(_ name: String, _ arguments: [String: any Sendable] = [:], limit: Duration? = nil) async throws -> Data {
        guard let address else { throw SpeakerError.unreachable }
        guard let token = savedToken() else { throw SpeakerError.tokenRefused }
        do {
            return try await command(name, arguments, at: address, token: token, limit: limit)
        } catch SpeakerError.tokenRefused {
            // Read again next time: what is held is what was refused.
            heldToken = nil
            throw SpeakerError.tokenRefused
        }
    }

    private func savedToken() -> String? {
        if let heldToken { return heldToken }
        guard case let .bearerToken(token)? = try? credentials.credential(for: Self.tokenID) else { return nil }
        heldToken = token
        return token
    }

    /// Commands that ask, or that set a value outright: sent twice, they do
    /// what they do sent once.
    ///
    /// **Everything else is sent once, whatever happens to it.** A command
    /// that failed on a connection may still have been heard, and one that
    /// starts a speaker, stops it, skips or seeks, sent again, is a speaker
    /// playing beside the phone, or thirty seconds skipped twice.
    static let repeatable: Set<String> = [
        "players/all", "players/get", "player_queues/get", "providers", "music/item_by_uri",
        "players/cmd/volume_set", "players/cmd/group_volume"
    ]

    private func command(
        _ name: String,
        _ arguments: [String: any Sendable] = [:],
        at address: URL,
        token: String,
        limit: Duration? = nil
    ) async throws -> Data {
        let body = try JSONSerialization.data(withJSONObject: ["message_id": "1", "command": name, "args": arguments])
        let send = send
        let url = address.appending(path: "api")
        // Once more for a command that can be repeated, when the first
        // failed outright: the connection is kept between commands now
        // (`SpeakerTransport.Kept`), and one the far end has closed fails
        // where a new one would not. A failure drops it, so the second goes
        // on a connection of its own. Inside the one time limit, not a
        // second one.
        let attempts = Self.repeatable.contains(name) ? 2 : 1
        let answer = await AppServices.answer(within: limit ?? commandLimit) { () -> Result<(Int, Data), any Error> in
            var failure: any Error = SpeakerError.unreachable
            for _ in 0..<attempts {
                do { return .success(try await send(url, token, body)) } catch { failure = error }
                if Task.isCancelled { break }
            }
            return .failure(failure)
        }
        switch answer {
        case nil:
            // Only a play that may have been heard is left hanging.
            throw limit == nil ? SpeakerError.unreachable : .noAnswer
        case .failure:
            throw SpeakerError.unreachable
        case let .success((status, data)):
            if (200..<300).contains(status) { return data }
            // Its own refusals are JSON with a code; anything else at this
            // address is not Music Assistant.
            struct Refusal: Decodable { let error_code: Int; let details: String? }
            guard let refusal = try? JSONDecoder().decode(Refusal.self, from: data) else { throw SpeakerError.notMusicAssistant }
            if status == 401 || status == 403 { throw SpeakerError.tokenRefused }
            throw SpeakerError.refused(refusal.details)
        }
    }

    private static func decode<T: Decodable>(_ data: Data) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: data) } catch { throw SpeakerError.notMusicAssistant }
    }

    /// One unreadable entry must not cost the listener the rest of the list.
    private struct Lossy<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: any Decoder) { value = try? Value(from: decoder) }
    }

    static func players(from data: Data) throws -> [Speaker] {
        struct Player: Decodable {
            struct Media: Decodable { let title: String? }
            let player_id: String
            let name: String
            let type: String?
            let available: Bool?
            let enabled: Bool?
            let hide_in_ui: Bool?
            let synced_to: String?
            let playback_state: String?
            let current_media: Media?
        }
        // Displays, lights and the rest are "players" there and not speakers.
        let kinds: Set<String> = ["player", "group", "stereo_pair", "multi_channel"]
        let players: [Lossy<Player>] = try decode(data)
        return players.compactMap(\.value)
            .filter { kinds.contains($0.type ?? "player") && $0.enabled != false && $0.hide_in_ui != true && $0.synced_to == nil }
            .map {
                let isPlaying = $0.playback_state == "playing"
                return Speaker(
                    id: $0.player_id, name: $0.name, isAvailable: $0.available != false,
                    nowPlaying: isPlaying ? $0.current_media?.title : nil, isPlaying: isPlaying
                )
            }
    }

    /// The one used last first, then by name.
    private func sorted(_ speakers: [Speaker]) -> [Speaker] {
        let last = defaults.string(forKey: Self.lastSpeakerKey)
        return speakers.sorted {
            if ($0.id == last) != ($1.id == last) { return $0.id == last }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// For the log: the case, never a title or Music Assistant's own words.
    private static func shape(of error: SpeakerError) -> String {
        String(String(describing: error).prefix { $0 != "(" })
    }
}

/// Music Assistant's HTTP API: one address, a JSON command in, JSON out.
///
/// Not `ServerHTTPClient`, which reads a 401 with a `Bearer realm` challenge as
/// a gateway in front of a media server. Music Assistant's own refusal has one.
/// The transport is the same: no cache, no cookies kept, no redirect elsewhere.
enum SpeakerTransport {
    static let live: SpeakerStore.Send = { url, token, body in
        try await send(url, token, body, through: kept)
    }

    static let kept = Kept()

    static func send(_ url: URL, _ token: String, _ body: Data, through kept: Kept) async throws -> (Int, Data) {
        let transport = kept.transport(for: url, token: token)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.setValue(ServerHTTPClient.userAgent, forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await transport.data(for: request, limit: 8 * 1024 * 1024)
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
        } catch {
            // Whatever went wrong, went wrong on this connection: the next
            // command is given one of its own.
            kept.forget(transport)
            throw error
        }
    }

    static func make(for url: URL) -> any HTTPTransport {
        let descriptor = ServerDescriptor(kind: .audiobookshelf, displayName: "Music Assistant", baseURL: url, username: "")
        return HTTPTransports.make(.server(descriptor))
    }

    /// One transport, kept between commands (1.4, FI5).
    ///
    /// **A transport was made and thrown away for every command**: a new
    /// session, a new connection and, over HTTPS, a new handshake, twice
    /// every three seconds while a speaker's controls were open. One is
    /// kept while it is in use and for a short while after, for one address
    /// and one token: a sign-in, a new token or another address is given a
    /// new one, so nothing of one sign-in is carried into the next.
    ///
    /// The one it replaces is let go, not invalidated. Invalidating cancels
    /// what is in flight, and the sign-out sent as the listener disconnects
    /// is sent in a task of its own; a transport invalidates itself when the
    /// last request holding it has finished.
    final class Kept: @unchecked Sendable {
        /// Long enough for a sheet that asks every three seconds to stay on
        /// one connection, and shorter than a server or a proxy in front of
        /// it keeps an idle one open (Music Assistant's own: 75 seconds), so
        /// a command is not sent down a connection the far end is closing.
        static let idle: Duration = .seconds(8)

        private struct Held {
            let origin: String
            let token: String
            let transport: any HTTPTransport
            var used: ContinuousClock.Instant
        }

        private let make: @Sendable (URL) -> any HTTPTransport
        private let now: @Sendable () -> ContinuousClock.Instant
        private let lock = NSLock()
        private var held: Held?
        private var count = 0

        init(
            make: @escaping @Sendable (URL) -> any HTTPTransport = SpeakerTransport.make(for:),
            now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
        ) {
            self.make = make
            self.now = now
        }

        /// How many transports have been made: what a test counts.
        var made: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }

        func transport(for url: URL, token: String) -> any HTTPTransport {
            lock.lock()
            defer { lock.unlock() }
            let origin = "\(url.scheme ?? "")://\(url.host() ?? ""):\(url.port ?? -1)"
            let time = now()
            if var kept = held, kept.origin == origin, kept.token == token, time - kept.used < Self.idle {
                kept.used = time
                held = kept
                return kept.transport
            }
            let transport = make(url)
            count += 1
            held = Held(origin: origin, token: token, transport: transport, used: time)
            return transport
        }

        func forget(_ transport: any HTTPTransport) {
            lock.lock()
            defer { lock.unlock() }
            if held?.transport === transport { held = nil }
        }
    }
}
