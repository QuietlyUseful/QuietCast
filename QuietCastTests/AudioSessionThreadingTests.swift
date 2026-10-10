import Foundation
import Testing
@testable import QuietCastCore

/// The audio session is changed off the main thread, in the order asked for
/// (forensic audit G9).
///
/// Xcode reported `AudioSessionManager.swift:89`, the synchronous
/// `setActive(true)`, as a hang risk on every play: activation can block while
/// the system hands over the route, and it ran on the main thread. These tests
/// replace only the final call into `AVAudioSession`, so what they check is
/// where and when the manager's own code runs it.
@MainActor
struct AudioSessionThreadingTests {

    /// Collects what the session was asked to do, and on which thread.
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(AudioSessionManager.Change, Bool, String)] = []

        func record(_ change: AudioSessionManager.Change) {
            let onMain = Thread.isMainThread
            let queue = String(cString: __dispatch_queue_get_label(nil))
            lock.withLock { entries.append((change, onMain, queue)) }
        }

        var changes: [AudioSessionManager.Change] { lock.withLock { entries.map(\.0) } }
        var anyOnMain: Bool { lock.withLock { entries.contains { $0.1 } } }
        var queues: Set<String> { lock.withLock { Set(entries.map(\.2)) } }
    }

    private func makeManager(_ recorder: Recorder) -> AudioSessionManager {
        AudioSessionManager(
            queue: DispatchQueue(label: "test.audio-session"),
            apply: { recorder.record($0) }
        )
    }

    @Test("Activating from the main actor does the work off the main thread")
    func activationLeavesTheMainThread() async throws {
        let recorder = Recorder()
        let manager = makeManager(recorder)

        try await manager.activate(forSpokenWord: true)

        #expect(recorder.changes == [.activate(forSpokenWord: true)])
        #expect(!recorder.anyOnMain, "setActive ran on the main thread")
        // On the session queue specifically. Merely "not main" is also true of
        // work done inline in a `nonisolated async` function on this
        // toolchain, which is what the first version of this test passed
        // against; a later Swift default can run such a function on the
        // caller's actor, and only the queue survives that.
        #expect(recorder.queues == ["test.audio-session"])
    }

    @Test("A deactivation asked for first runs first")
    func changesRunInTheOrderAskedFor() async throws {
        // `stop()` releases the session and the next `play()` takes it straight
        // back. Reversed, audio would play into a released session.
        let recorder = Recorder()
        let manager = makeManager(recorder)

        try manager.deactivate()
        try await manager.activate(forSpokenWord: false)

        #expect(recorder.changes == [.deactivate, .activate(forSpokenWord: false)])
        #expect(!recorder.anyOnMain)
    }
}
