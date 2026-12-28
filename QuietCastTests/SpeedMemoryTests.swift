import Foundation
import Testing
@testable import QuietCastCore

/// 1.4: the speed chosen for a book or a show is the speed it starts at.
@Suite("Speed remembered for each book and show")
@MainActor
struct SpeedMemoryTests {
    private let server = UUID()
    private func book(_ id: String) -> MediaID { MediaID(serverID: server, kind: .audiobook, remoteID: id) }
    private func episode(_ show: String, _ id: String) -> MediaID {
        MediaID(serverID: server, kind: .podcast, remoteID: show, subID: id)
    }
    private func track(_ id: String) -> MediaID { MediaID(serverID: server, kind: .music, remoteID: id) }
    private func defaults() -> any KeyValueStore { TestDefaults.named("quietcast.tests.speed.\(UUID().uuidString)") }

    @Test("A book keeps its own speed, and another book is not given it")
    func perBook() {
        let memory = SpeedMemory(defaults: defaults())
        memory.remember(PlaybackSpeed(1.4), for: book("slow-narrator"), usual: .x1)
        #expect(memory.speed(for: book("slow-narrator")) == PlaybackSpeed(1.4))
        #expect(memory.speed(for: book("another")) == nil)
    }

    @Test("An episode's speed is its show's, so the next episode starts as the last was left")
    func perShow() {
        let memory = SpeedMemory(defaults: defaults())
        memory.remember(PlaybackSpeed(1.8), for: episode("chat-show", "ep-1"), usual: .x1)
        #expect(memory.speed(for: episode("chat-show", "ep-2")) == PlaybackSpeed(1.8))
        #expect(memory.speed(for: episode("drama", "ep-1")) == nil)
        // A book and a show whose ids happen to match are not one thing.
        #expect(memory.speed(for: book("chat-show")) == nil)
    }

    @Test("Music is never remembered")
    func music() {
        let memory = SpeedMemory(defaults: defaults())
        memory.remember(PlaybackSpeed(1.5), for: track("t1"), usual: .x1)
        #expect(memory.speed(for: track("t1")) == nil)
        #expect(memory.count == 0)
    }

    @Test("Put back to the usual speed, a book is forgotten and follows the default from then on")
    func backToUsual() {
        let memory = SpeedMemory(defaults: defaults())
        memory.remember(PlaybackSpeed(1.4), for: book("b"), usual: PlaybackSpeed(1.2))
        memory.remember(PlaybackSpeed(1.2), for: book("b"), usual: PlaybackSpeed(1.2))
        #expect(memory.speed(for: book("b")) == nil)
        // 1× is a choice like any other when the default is something else.
        memory.remember(.x1, for: book("b"), usual: PlaybackSpeed(1.2))
        #expect(memory.speed(for: book("b")) == .x1)
    }

    @Test("It is there after a relaunch, and under a server signed in to again")
    func survives() {
        let store = defaults()
        SpeedMemory(defaults: store).remember(PlaybackSpeed(1.4), for: book("b"), usual: .x1)
        let again = SpeedMemory(defaults: store)
        #expect(again.speed(for: book("b")) == PlaybackSpeed(1.4))
        let elsewhere = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "b")
        #expect(again.speed(for: elsewhere) == PlaybackSpeed(1.4))
    }

    @Test("The oldest choices go first when there are too many")
    func bounded() {
        let memory = SpeedMemory(defaults: defaults())
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for index in 0..<(SpeedMemory.most + 5) {
            memory.remember(PlaybackSpeed(1.5), for: book("b\(index)"), usual: .x1, now: start.addingTimeInterval(Double(index)))
        }
        #expect(memory.count == SpeedMemory.most)
        #expect(memory.speed(for: book("b0")) == nil)
        #expect(memory.speed(for: book("b\(SpeedMemory.most + 4)")) == PlaybackSpeed(1.5))
    }
}
