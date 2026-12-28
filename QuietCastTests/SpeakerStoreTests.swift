import Foundation
import Synchronization
import Testing
@testable import QuietCastCore

/// Handing over to a speaker through Music Assistant. state-of-the-app.md §3.101.
@Suite("Music Assistant's speakers")
@MainActor
struct SpeakerStoreTests {
    private typealias Port = AudioEnginePortTests

    private final class SilentPresenter: NowPlayingPresenting, @unchecked Sendable {
        @MainActor func update(item: PlaybackItem, itemTime: TimeInterval, duration: TimeInterval, rate: Double) {}
        @MainActor func clear() {}
    }

    /// What was asked, and what to say. Shapes from a real 2.11.2.
    private final class Assistant: Sendable {
        struct State {
            var asked: [(String, [String: String])] = []
            var answers: [String: (Int, String)] = [:]
            var delay: Duration = .zero
            /// The command that `delay` holds up.
            var slow = "player_queues/play_media"
        }
        let state = Mutex(State())
        init(_ answers: [String: (Int, String)] = [:]) {
            state.withLock {
                $0.answers = [
                    "players/all": (200, #"""
                    [{"player_id":"o","name":"Attic","type":"player","available":false},
                     {"player_id":"b","name":"Bedroom","type":"player","available":true,"playback_state":"idle","current_media":null},
                     {"player_id":"l","name":"Lamp","type":"light","available":true},
                     {"player_id":"h","name":"Hidden","type":"player","available":true,"hide_in_ui":true},
                     {"odd":1},
                     {"player_id":"k","name":"Kitchen","type":"group","available":true,"playback_state":"playing","current_media":{"title":"Song"}}]
                    """#),
                    "providers": (200, #"[{"domain":"opensubsonic","instance_id":"opensubsonic--other"},{"domain":"opensubsonic","instance_id":"opensubsonic--mine"},{"domain":"audiobookshelf","instance_id":"audiobookshelf--x","available":true}]"#)
                ].merging(answers) { $1 }
            }
        }
        var asked: [(String, [String: String])] { state.withLock { $0.asked } }
        func arguments(of command: String) -> [String: String]? { asked.last { $0.0 == command }?.1 }
        func all(_ command: String) -> [[String: String]] { asked.filter { $0.0 == command }.map(\.1) }
        func answer(_ command: String, _ body: String, status: Int = 200) { state.withLock { $0.answers[command] = (status, body) } }
        func hold(_ command: String, for delay: Duration) { state.withLock { $0.slow = command; $0.delay = delay } }
        var send: SpeakerStore.Send {
            { [self] url, token, body in
                if url.path().hasSuffix("auth/login") {
                    let text = String(decoding: body, as: UTF8.self)
                    return text.contains("right") ? (200, Data(#"{"success":true,"access_token":"session"}"#.utf8))
                        : (401, Data(#"{"success":false,"error":"Invalid username or password"}"#.utf8))
                }
                let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                let command = try #require(json["command"] as? String)
                if command == "auth/token/create" { return token == "session" ? (200, Data(#""good""#.utf8)) : (401, Data()) }
                if token == "session" { return (200, Data("null".utf8)) }
                let args = (json["args"] as? [String: Any] ?? [:]).mapValues { value -> String in
                    (value as? [String])?.joined(separator: "|") ?? "\(value)"
                }
                let delay = state.withLock { $0.asked.append((command, args)); return command == $0.slow ? $0.delay : .zero }
                if delay > .zero { try? await Task.sleep(for: delay) }
                if token != "good" { return (401, Data(#"{"error_code":20,"details":"Authentication is required."}"#.utf8)) }
                if command == "music/item_by_uri", args["uri"]?.contains("--other") == true {
                    return (404, Data(#"{"error_code":2,"details":"The requested media item could not be found."}"#.utf8))
                }
                let answer = state.withLock { $0.answers[command] } ?? (200, "null")
                return (answer.0, Data(answer.1.utf8))
            }
        }
    }

    private func store(_ assistant: Assistant, connected: Bool = true) -> SpeakerStore {
        let defaults = TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        if connected { defaults.set("http://192.168.1.10:8095", forKey: SpeakerStore.addressKey) }
        return SpeakerStore(
            defaults: defaults,
            credentials: InMemoryCredentialStore(seed: connected ? [SpeakerStore.tokenID: .bearerToken("good")] : [:]),
            send: assistant.send
        )
    }

    private func playing(_ kind: MediaKind, subID: String? = nil, at position: TimeInterval, queue count: Int = 1) async throws -> (PlaybackController, URL) {
        let (directory, urls) = try TestAudio.makeFiles(count: 1, seconds: 30)
        let controller = PlaybackController(session: Port.FakeSession(), nowPlaying: SilentPresenter())
        let server = UUID()
        let entries = (0..<count).map {
            MediaEntry(id: MediaID(serverID: server, kind: kind, remoteID: "id\($0)", subID: subID), role: kind == .music ? .track : .book, title: "Item \($0)")
        }
        controller.resolveItem = { (entry: MediaEntry) in
            PlaybackItem(id: entry.id, title: entry.title, duration: 30, timeline: .single(duration: 30, source: .local(urls[0])))
        }
        await controller.play(entries: entries, startingAt: 0, startAt: position)
        return (controller, directory)
    }

    private let bedroom = Speaker(id: "b", name: "Bedroom")

    @Test("Only speakers are listed, and one odd entry does not lose the rest")
    func lists() async {
        let store = store(Assistant())
        await store.refresh()
        #expect(store.available.map(\.name) == ["Bedroom", "Kitchen"])
        #expect(store.offline.map(\.name) == ["Attic"])
        #expect(store.available.last?.nowPlaying == "Song")
    }

    /// The Servers list said "Connected", in green, whenever an address was
    /// saved: with Music Assistant switched off it went on saying so.
    @Test("The Servers list says what Music Assistant last answered, not that one is saved")
    func summary() async {
        #expect(store(Assistant(), connected: false).connectionSummary.tone == .neutral)

        let answering = store(Assistant())
        await answering.refresh()
        #expect(answering.connectionSummary.tone == .success)

        let refused = store(Assistant(["players/all": (401, "")]))
        await refused.refresh()
        #expect(refused.problem != nil)
        #expect(refused.connectionSummary.tone == .failure)

        let broken = store(Assistant(["players/all": (500, "")]))
        await broken.refresh()
        #expect(broken.problem != nil)
        #expect(broken.connectionSummary.tone == .failure)
        #expect(broken.connectionSummary.text != answering.connectionSummary.text)
    }

    @Test("Connecting keeps the address and token only when they work")
    func connects() async throws {
        let store = store(Assistant(), connected: false)
        await #expect(throws: SpeakerError.typedTokenRefused) { try await store.connect(to: "192.168.1.10", token: "bad") }
        #expect(!store.isConnected)
        try await store.connect(to: " 192.168.1.10 ", token: " good\n")
        #expect(store.address?.absoluteString == "http://192.168.1.10:8095")
        #expect(store.speakers.count == 3)
        store.disconnect()
        #expect(!store.isConnected && store.speakers.isEmpty)
    }

    @Test("What is typed becomes the address Music Assistant is at")
    func addresses() {
        #expect(SpeakerStore.candidates(for: "homeassistant.local").first?.absoluteString == "http://homeassistant.local:8095")
        #expect(SpeakerStore.candidates(for: "192.168.1.10:9000").first?.absoluteString == "http://192.168.1.10:9000")
        #expect(SpeakerStore.candidates(for: "ma.example.com").map(\.absoluteString) == ["https://ma.example.com"], "never in the clear to the internet")
        #expect(SpeakerStore.candidates(for: "https://ma.example.com/").map(\.absoluteString) == ["https://ma.example.com"])
        #expect(SpeakerStore.candidates(for: "").isEmpty)
    }

    // MARK: - One connection, kept (1.4, FI5)

    private final class FakeTransport: HTTPTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var failures: Int
        private(set) var sent = 0
        init(failing failures: Int = 0) { self.failures = failures }
        func data(for request: URLRequest, limit: Int) async throws -> (Data, URLResponse) {
            let fails = lock.withLock { () -> Bool in
                sent += 1
                if failures > 0 { failures -= 1; return true }
                return false
            }
            if fails { throw URLError(.networkConnectionLost) }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data("null".utf8), response)
        }
        func forgetCookies(named names: Set<String>) {}
        func invalidate() {}
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var time = ContinuousClock.now
        var now: ContinuousClock.Instant { lock.withLock { time } }
        func advance(by duration: Duration) { lock.withLock { time = time.advanced(by: duration) } }
    }

    /// A transport was made and thrown away for every command: two every
    /// three seconds with a speaker's controls open.
    @Test("One transport serves the commands of an open sheet, and nothing of one sign-in is carried into the next")
    func transportIsKept() {
        let clock = Clock()
        let kept = SpeakerTransport.Kept(make: { _ in FakeTransport() }, now: { clock.now })
        let api = URL(string: "http://192.168.1.10:8095/api")!

        let first = kept.transport(for: api, token: "good")
        for _ in 0..<20 {
            clock.advance(by: .seconds(3))
            #expect(kept.transport(for: api, token: "good") === first)
        }
        #expect(kept.made == 1, "a minute of polling is one transport")

        // Left idle for longer than a server keeps a connection it is sure
        // of: a new one, not a command down one the far end may have closed.
        clock.advance(by: SpeakerTransport.Kept.idle + .seconds(1))
        let afterIdle = kept.transport(for: api, token: "good")
        #expect(afterIdle !== first)

        // A sign-in (no token yet), the token it gives, and another address.
        let login = kept.transport(for: URL(string: "http://192.168.1.10:8095/auth/login")!, token: "")
        #expect(login !== afterIdle)
        #expect(kept.transport(for: api, token: "new") !== login)
        let before = kept.made
        #expect(kept.transport(for: URL(string: "http://192.168.1.11:8095/api")!, token: "new") !== first)
        #expect(kept.made == before + 1)
    }

    @Test("A command that fails drops the connection it failed on")
    func aFailureDropsTheTransport() async throws {
        let clock = Clock()
        let made = Mutex<[FakeTransport]>([])
        let kept = SpeakerTransport.Kept(
            make: { _ in
                // Only the first one ever made is broken.
                let transport = FakeTransport(failing: made.withLock { $0.isEmpty } ? 1 : 0)
                made.withLock { $0.append(transport) }
                return transport
            },
            now: { clock.now }
        )
        let api = URL(string: "http://192.168.1.10:8095/api")!

        await #expect(throws: URLError.self) { try await SpeakerTransport.send(api, "good", Data(), through: kept) }
        let answer = try await SpeakerTransport.send(api, "good", Data(), through: kept)
        #expect(answer.0 == 200)
        #expect(kept.made == 2, "the next command is given a connection of its own")
        _ = try await SpeakerTransport.send(api, "good", Data(), through: kept)
        #expect(kept.made == 2, "and that one is kept")
    }

    private final class CountingCredentials: CredentialStoring, @unchecked Sendable {
        private let inner: InMemoryCredentialStore
        init(_ inner: InMemoryCredentialStore) { self.inner = inner }
        private let lock = NSLock()
        private(set) var reads = 0
        func credential(for serverID: UUID) throws -> ServerCredential? {
            lock.withLock { reads += 1 }
            return try inner.credential(for: serverID)
        }
        func save(_ credential: ServerCredential, for serverID: UUID) throws { try inner.save(credential, for: serverID) }
        func delete(for serverID: UUID) throws { try inner.delete(for: serverID) }
        func storedServerIDs() throws -> Set<UUID> { try inner.storedServerIDs() }
        func requestHeaders(for serverID: UUID) throws -> [RequestHeader] { try inner.requestHeaders(for: serverID) }
        func saveRequestHeaders(_ headers: [RequestHeader], for serverID: UUID) throws {
            try inner.saveRequestHeaders(headers, for: serverID)
        }
    }

    /// The Keychain was read on the main actor for every command.
    @Test("The token is read once, and again only after it has been refused or replaced")
    func tokenIsReadOnce() async throws {
        let assistant = Assistant()
        let credentials = CountingCredentials(InMemoryCredentialStore(seed: [SpeakerStore.tokenID: .bearerToken("good")]))
        let defaults = TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        defaults.set("http://192.168.1.10:8095", forKey: SpeakerStore.addressKey)
        let store = SpeakerStore(defaults: defaults, credentials: credentials, send: assistant.send)

        for _ in 0..<5 { await store.refresh() }
        #expect(assistant.all("players/all").count == 5)
        #expect(credentials.reads == 1)

        // Refused: what is held is what was refused, so it is read again.
        assistant.answer("players/all", #"{"error_code":20,"details":"Authentication is required."}"#, status: 401)
        await store.refresh()
        #expect(store.problem == .tokenRefused)
        assistant.answer("players/all", "[]")
        await store.refresh()
        #expect(credentials.reads == 2)

        // Connected again with another token: that one is used, not the old.
        try await store.connect(to: "192.168.1.10", token: "good")
        await store.refresh()
        #expect(store.problem == nil)
    }

    /// What `send` does when the connection fails under it.
    private final class Flaky: Sendable {
        let failures = Mutex<[String: Int]>([:])
        let sent = Mutex<[String]>([])
        func fail(_ command: String, times: Int) { failures.withLock { $0[command] = times } }
        func count(_ command: String) -> Int { sent.withLock { $0.filter { $0 == command }.count } }
        func send(through assistant: Assistant) -> SpeakerStore.Send {
            { [self] url, token, body in
                let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
                let command = json?["command"] as? String ?? ""
                sent.withLock { $0.append(command) }
                let fails = failures.withLock { left -> Bool in
                    guard let remaining = left[command], remaining > 0 else { return false }
                    left[command] = remaining - 1
                    return true
                }
                if fails { throw URLError(.networkConnectionLost) }
                return try await assistant.send(url, token, body)
            }
        }
    }

    private func store(_ assistant: Assistant, through flaky: Flaky) -> SpeakerStore {
        let defaults = TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        defaults.set("http://192.168.1.10:8095", forKey: SpeakerStore.addressKey)
        return SpeakerStore(
            defaults: defaults,
            credentials: InMemoryCredentialStore(seed: [SpeakerStore.tokenID: .bearerToken("good")]),
            send: flaky.send(through: assistant)
        )
    }

    @Test("A question that fails on its connection is asked once more; one that fails twice is a failure")
    func aQuestionIsAskedAgain() async {
        let assistant = Assistant(), flaky = Flaky()
        let store = store(assistant, through: flaky)

        flaky.fail("players/all", times: 1)
        await store.refresh()
        #expect(store.problem == nil)
        #expect(store.available.map(\.name) == ["Bedroom", "Kitchen"])
        #expect(flaky.count("players/all") == 2)

        flaky.fail("players/all", times: 2)
        await store.refresh()
        #expect(store.problem == .unreachable)
        #expect(flaky.count("players/all") == 4, "twice, not for ever")
    }

    /// A command that failed on its connection may still have been heard.
    /// Sent again, a speaker starts beside the phone.
    @Test("A command that starts a speaker is sent once, whatever becomes of it")
    func playingIsNeverSentTwice() async throws {
        let assistant = Assistant(), flaky = Flaky()
        let store = store(assistant, through: flaky)
        let (controller, directory) = try await playing(.audiobook, at: 12)
        defer { controller.stop(); try? FileManager.default.removeItem(at: directory) }

        flaky.fail("player_queues/play_media", times: 1)
        await #expect(throws: SpeakerError.self) { try await store.play(on: bedroom, from: controller) }
        #expect(flaky.count("player_queues/play_media") == 1)
        #expect(controller.isPlaying, "and the phone carries on: nothing was handed over")
        #expect(!SpeakerStore.repeatable.contains("player_queues/play_media"))
        for acting in ["player_queues/stop", "player_queues/skip", "player_queues/seek", "player_queues/set_playback_speed", "auth/logout", "auth/token/create"] {
            #expect(!SpeakerStore.repeatable.contains(acting), "\(acting)")
        }
    }

    @Test("A web page is not Music Assistant")
    func wrongServer() async {
        let store = store(Assistant(["players/all": (200, "<html></html>")]))
        await store.refresh()
        #expect(store.problem == .notMusicAssistant)
    }

    @Test("A book carries on from its place, and the phone stops")
    func handsOverABook() async throws {
        let assistant = Assistant(), store = store(assistant)
        let (controller, directory) = try await playing(.audiobook, at: 12)
        defer { controller.stop(); try? FileManager.default.removeItem(at: directory) }
        try await store.play(on: bedroom, from: controller)
        let sent = try #require(assistant.arguments(of: "player_queues/play_media"))
        #expect(sent["queue_id"] == "b")
        #expect(sent["media"] == "audiobookshelf--x://audiobook/id0")
        #expect(abs((Double(sent["start_position"] ?? "") ?? 0) - 12) <= 2, "started at \(sent["start_position"] ?? "nothing")")
        #expect(controller.item == nil)
    }

    @Test("An episode is named by its show and itself")
    func episode() {
        let id = MediaID(serverID: UUID(), kind: .podcast, remoteID: "show", subID: "ep")
        #expect(SpeakerStore.uri(for: id, instance: "abs") == "abs://podcast_episode/show ep")
    }

    @Test("Music goes with its queue, from the connection that has it")
    func handsOverMusic() async throws {
        let assistant = Assistant(), store = store(assistant)
        let (controller, directory) = try await playing(.music, at: 10, queue: 3)
        defer { controller.stop(); try? FileManager.default.removeItem(at: directory) }
        try await store.play(on: bedroom, from: controller)
        let sent = try #require(assistant.arguments(of: "player_queues/play_media"))
        #expect(sent["media"] == (0..<3).map { "opensubsonic--mine://track/id\($0)" }.joined(separator: "|"))
        #expect(sent["start_position"] == nil)
        #expect(assistant.arguments(of: "player_queues/seek") != nil)
    }

    @Test("A refusal leaves the phone playing")
    func refused() async throws {
        let assistant = Assistant(["player_queues/play_media": (500, #"{"error_code":999,"details":"Player is not available"}"#)])
        let store = store(assistant)
        let (controller, directory) = try await playing(.audiobook, at: 5)
        defer { controller.stop(); try? FileManager.default.removeItem(at: directory) }
        #expect(controller.isPlaying)
        await #expect(throws: SpeakerError.refused("Player is not available")) { try await store.play(on: bedroom, from: controller) }
        #expect(controller.isPlaying && controller.item != nil)
        #expect(store.sendingTo == nil)
    }

    @Test("Something Music Assistant does not have never interrupts the phone")
    func notThere() async throws {
        let assistant = Assistant(["music/item_by_uri": (404, #"{"error_code":2,"details":"no"}"#)])
        let (controller, directory) = try await playing(.audiobook, at: 5)
        defer { controller.stop(); try? FileManager.default.removeItem(at: directory) }
        await #expect(throws: SpeakerError.itemNotFound(title: "Item 0")) { try await store(assistant).play(on: bedroom, from: controller) }
        #expect(controller.isPlaying)
        #expect(assistant.arguments(of: "player_queues/play_media") == nil)
        let unlinked = Assistant(["providers": (200, "[]")])
        await #expect(throws: SpeakerError.notLinked(.audiobookshelf)) { try await store(unlinked).play(on: bedroom, from: controller) }
    }

    @Test("No answer to a play does not set the phone playing over the speaker")
    func noAnswer() async throws {
        let assistant = Assistant(), store = store(assistant)
        assistant.state.withLock { $0.delay = .seconds(5) }
        store.playLimit = .milliseconds(200)
        let (controller, directory) = try await playing(.audiobook, at: 5)
        defer { controller.stop(); try? FileManager.default.removeItem(at: directory) }
        await #expect(throws: SpeakerError.noAnswer) { try await store.play(on: bedroom, from: controller) }
        #expect(!controller.isPlaying && controller.item != nil)
    }

    private func held(_ id: String, at seconds: Double, state: String = "playing") -> (Int, String) {
        (200, #"{"state":"\#(state)","elapsed_time":\#(seconds),"current_item":{"media_item":{"name":"Now","provider_mappings":[{"item_id":"other"},{"item_id":"\#(id)"}]}}}"#)
    }

    @Test("A password is swapped for a token of the phone's own, and is not kept")
    func signsIn() async throws {
        let store = store(Assistant(), connected: false)
        await #expect(throws: SpeakerError.signInRefused) {
            try await store.connect(to: "192.168.1.10", using: .password(username: "me", password: "wrong"))
        }
        #expect(!store.isConnected)
        // Only "good" is answered, so a session token left in use would fail.
        try await store.connect(to: "192.168.1.10", using: .password(username: "me", password: "right"))
        #expect(store.isConnected)
        await store.refresh()
        #expect(store.problem == nil)
    }

    @Test("A book comes back from where the speaker has got to, and the speaker stops")
    func bringsBackABook() async throws {
        let assistant = Assistant(), store = store(assistant)
        let (controller, directory) = try await playing(.audiobook, at: 5)
        defer { controller.stop(); try? FileManager.default.removeItem(at: directory) }
        try await store.play(on: bedroom, from: controller)
        #expect(store.handover?.speakerName == "Bedroom")
        assistant.state.withLock { $0.answers["player_queues/get"] = held("id0", at: 21) }
        await store.carryOnHere(with: controller, savedQueue: nil)
        #expect(controller.isPlaying)
        #expect(abs(controller.itemTime - 21) < 2, "came back at \(controller.itemTime)")
        #expect(assistant.arguments(of: "player_queues/stop")?["queue_id"] == "b")
        #expect(store.handover == nil)
    }

    @Test("Music comes back on the track the speaker is on")
    func bringsBackMusic() async throws {
        let assistant = Assistant(), store = store(assistant)
        let (controller, directory) = try await playing(.music, at: 1, queue: 3)
        defer { controller.stop(); try? FileManager.default.removeItem(at: directory) }
        try await store.play(on: bedroom, from: controller)
        assistant.state.withLock { $0.answers["player_queues/get"] = held("id2", at: 14) }
        await store.refreshHandover(savedQueue: nil)
        #expect(store.handover?.title == "Now")
        await store.carryOnHere(with: controller, savedQueue: nil)
        #expect(controller.item?.id.remoteID == "id2")
        #expect(abs(controller.itemTime - 14) < 2, "came back at \(controller.itemTime)")
        #expect(controller.queue.count == 3)
    }

    @Test("With Music Assistant out of reach, the phone carries on from its own place")
    func bringsBackAlone() async throws {
        let assistant = Assistant(), store = store(assistant)
        let (controller, directory) = try await playing(.music, at: 9, queue: 2)
        defer { controller.stop(); try? FileManager.default.removeItem(at: directory) }
        try await store.play(on: bedroom, from: controller)
        assistant.state.withLock { $0.answers["player_queues/get"] = (502, "") }
        await store.refreshHandover(savedQueue: nil)
        #expect(store.handover != nil, "silence is not the speaker moving on")
        await store.carryOnHere(with: controller, savedQueue: nil)
        #expect(controller.isPlaying && controller.itemTime >= 8)
    }

    @Test("Started here another way, a book begins where the speaker is; anything else does not")
    func startsFromTheSpeaker() async throws {
        let assistant = Assistant(), store = store(assistant)
        let (controller, directory) = try await playing(.audiobook, at: 5)
        defer { controller.stop(); try? FileManager.default.removeItem(at: directory) }
        let id = try #require(controller.item?.id)
        try await store.play(on: bedroom, from: controller)
        assistant.state.withLock { $0.answers["player_queues/get"] = held("id0", at: 21) }
        let other = MediaID(serverID: id.serverID, kind: .audiobook, remoteID: "another")
        #expect(await store.startPosition(for: other, isCue: false) == nil)
        #expect(await store.startPosition(for: id, isCue: true) == 21)
        #expect(store.handover != nil, "a cue makes no sound, so the speaker keeps it")
        #expect(await store.startPosition(for: id, isCue: false) == 21)
        #expect(store.handover == nil)
    }

    @Test("A speaker that has gone on to something else is let go")
    func movedOn() async throws {
        let assistant = Assistant(), store = store(assistant)
        let (controller, directory) = try await playing(.audiobook, at: 5)
        defer { controller.stop(); try? FileManager.default.removeItem(at: directory) }
        try await store.play(on: bedroom, from: controller)
        assistant.state.withLock { $0.answers["player_queues/get"] = held("someone-elses", at: 3) }
        await store.refreshHandover(savedQueue: nil)
        #expect(store.handover != nil, "once is not enough: a queue can look empty while a stream starts")
        await store.refreshHandover(savedQueue: nil)
        #expect(store.handover == nil)
    }

    // MARK: The speaker's own controls

    /// A speaker with `kind` handed to it.
    private func handedOver(_ kind: MediaKind, queue count: Int = 1, _ assistant: Assistant) async throws -> SpeakerStore {
        let store = store(assistant)
        let (controller, directory) = try await playing(kind, at: 5, queue: count)
        defer { controller.stop(); try? FileManager.default.removeItem(at: directory) }
        try await store.play(on: bedroom, from: controller)
        return store
    }

    @Test("The slider shows its value at once, and the speaker ends on the last one")
    func volume() async throws {
        let assistant = Assistant(["players/get": (200, #"{"player_id":"b","type":"player","volume_level":40,"group_members":[]}"#)])
        let store = try await handedOver(.music, assistant)
        #expect(store.handoverVolume == nil, "not known until it is asked")
        store.setSpeakerVolume(50)
        #expect(assistant.all("players/cmd/volume_set").isEmpty, "nothing to move before the speaker has said how loud it is")
        await store.refreshVolume()
        #expect(store.handoverVolume == 40)

        // A drag: the first is on its way while the others arrive.
        assistant.hold("players/cmd/volume_set", for: .milliseconds(80))
        store.setSpeakerVolume(41)
        for _ in 0..<100 where assistant.all("players/cmd/volume_set").isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        store.setSpeakerVolume(55)
        store.setSpeakerVolume(170)
        #expect(store.handoverVolume == 100, "shown before the speaker answers, and never past full")
        await store.volumeSettled()
        let sent = assistant.all("players/cmd/volume_set")
        #expect(sent.map { $0["volume_level"] } == ["41", "100"], "one at a time, then only the newest: \(sent)")
        #expect(sent.last?["player_id"] == "b")
        #expect(store.handoverVolume == 100)

        store.setSpeakerVolume(100)
        await store.volumeSettled()
        #expect(assistant.all("players/cmd/volume_set").count == 2, "the same value is not sent again")
    }

    @Test("A group's volume is set as a whole")
    func groupVolume() async throws {
        let assistant = Assistant(["players/get": (200, #"{"player_id":"b","type":"group","volume_level":50,"group_volume":30.0,"group_members":["x","y"]}"#)])
        let store = try await handedOver(.music, assistant)
        await store.refreshVolume()
        #expect(store.handoverVolume == 30)
        store.setSpeakerVolume(35)
        await store.volumeSettled()
        #expect(assistant.arguments(of: "players/cmd/group_volume")?["volume_level"] == "35")
        #expect(assistant.all("players/cmd/volume_set").isEmpty)
    }

    @Test("A speaker whose volume cannot be set has no slider, and a refusal takes one away")
    func noVolume() async throws {
        let assistant = Assistant(["players/get": (200, #"{"player_id":"b","type":"player","volume_level":null}"#)])
        let store = try await handedOver(.audiobook, assistant)
        await store.refreshVolume()
        #expect(store.handoverVolume == nil)

        assistant.answer("players/get", #"{"player_id":"b","type":"player","volume_level":40}"#)
        await store.refreshVolume()
        // Out of reach is not a refusal: back to what the speaker last said.
        assistant.answer("players/cmd/volume_set", "", status: 502)
        store.setSpeakerVolume(60)
        await store.volumeSettled()
        #expect(store.handoverVolume == 40)
        assistant.answer("players/cmd/volume_set", #"{"error_code":999,"details":"Player does not support volume_set"}"#, status: 500)
        store.setSpeakerVolume(60)
        await store.volumeSettled()
        #expect(store.handoverVolume == nil)
    }

    @Test("An answer asked for before the slider moved does not move it back")
    func volumeAnswerOlderThanTheFinger() async throws {
        let assistant = Assistant(["players/get": (200, #"{"player_id":"b","type":"player","volume_level":40}"#)])
        let store = try await handedOver(.music, assistant)
        await store.refreshVolume()
        assistant.hold("players/get", for: .milliseconds(250))
        let asking = Task { await store.refreshVolume() }
        for _ in 0..<100 where assistant.all("players/get").count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(assistant.all("players/get").count == 2)
        store.setSpeakerVolume(80)
        await store.volumeSettled()
        await asking.value
        #expect(store.handoverVolume == 80)
    }

    @Test("Music moves by track; a book moves by seconds and is never sent Next")
    func moves() async throws {
        let assistant = Assistant()
        let music = try await handedOver(.music, queue: 3, assistant)
        await music.moveSpeaker(.next)
        await music.moveSpeaker(.previous)
        await music.moveSpeaker(.skip(seconds: 0))
        #expect(assistant.arguments(of: "player_queues/next")?["queue_id"] == "b")
        #expect(assistant.arguments(of: "player_queues/previous")?["queue_id"] == "b")
        #expect(assistant.all("player_queues/skip").isEmpty)

        let books = Assistant()
        let book = try await handedOver(.audiobook, books)
        #expect(book.handover?.movesByTrack == false)
        await book.moveSpeaker(.next)
        await book.moveSpeaker(.previous)
        await book.moveSpeaker(.skip(seconds: -15))
        await book.moveSpeaker(.skip(seconds: 30))
        #expect(books.all("player_queues/next").isEmpty && books.all("player_queues/previous").isEmpty)
        #expect(books.all("player_queues/skip").map { $0["seconds"] } == ["-15", "30"])
        #expect(books.arguments(of: "player_queues/skip")?["queue_id"] == "b")
    }

    @Test("A speaker between two tracks is not let go")
    func betweenTracks() async throws {
        let assistant = Assistant()
        let store = try await handedOver(.music, queue: 3, assistant)
        await store.moveSpeaker(.next)
        // What it says while the next stream starts.
        assistant.answer("player_queues/get", "null")
        await store.refreshHandover(savedQueue: nil)
        await store.refreshHandover(savedQueue: nil)
        await store.refreshHandover(savedQueue: nil)
        #expect(store.handover != nil)
        // And when that time has passed, empty is empty.
        store.settlingTime = .zero
        await store.moveSpeaker(.next)
        await store.refreshHandover(savedQueue: nil)
        await store.refreshHandover(savedQueue: nil)
        #expect(store.handover == nil)
    }

    @Test("Two looks at one moment are one miss, not two")
    func twoLooks() async throws {
        let assistant = Assistant()
        let store = try await handedOver(.audiobook, assistant)
        assistant.answer("player_queues/get", "null")
        assistant.hold("player_queues/get", for: .milliseconds(120))
        async let bar: Void = store.refreshHandover(savedQueue: nil)
        async let sheet: Void = store.refreshHandover(savedQueue: nil)
        _ = await (bar, sheet)
        #expect(store.handover != nil)
    }

    @Test("The speaker's item is known for its cover, and follows it to the next track")
    func cover() async throws {
        let assistant = Assistant()
        let store = try await handedOver(.music, queue: 3, assistant)
        #expect(store.handoverEntry(savedQueue: nil)?.title == "Item 0")
        assistant.state.withLock { $0.answers["player_queues/get"] = held("id2", at: 14) }
        await store.refreshHandover(savedQueue: nil)
        #expect(store.handoverEntry(savedQueue: nil)?.title == "Item 2")
        // A record kept by 1.3's first builds has no item, and still loads.
        let old = try JSONDecoder().decode(Handover.self, from: Data(#"{"speakerID":"b","speakerName":"Bedroom","kind":"music","title":"Song","isPlaying":true}"#.utf8))
        #expect(old.itemID == nil && old.movesByTrack)
    }

    @Test("Only a plain web address found on the network is offered")
    func finds() {
        let found = MusicAssistantFinder.addresses(in: [
            ["base_url": "http://192.168.1.10:8095"], ["base_url": "http://192.168.1.10:8095"],
            ["base_url": "javascript:alert(1)"], ["base_url": "http://user:pw@192.168.1.9"], [:]
        ])
        #expect(found.map(\.absoluteString) == ["http://192.168.1.10:8095"])
    }
}
