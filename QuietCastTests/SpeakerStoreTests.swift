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

    @Test("Connecting keeps the address and token only when they work")
    func connects() async throws {
        let store = store(Assistant(), connected: false)
        await #expect(throws: SpeakerError.tokenRefused) { try await store.connect(to: "192.168.1.10", token: "bad") }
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
