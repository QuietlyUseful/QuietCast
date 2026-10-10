import Foundation
import Synchronization
import Testing
@testable import QuietCastCore

/// The guard on `BGTask.setTaskCompleted(success:)`, which iOS permits exactly
/// once per task. Two threads race for it — the refresh finishing, and the
/// expiration handler firing when the granted seconds run out — and letting both
/// through is documented misuse of `BackgroundTasks`.
@Suite("Once-only latch")
struct OnceOnlyLatchTests {

    @Test("The first claim succeeds and every later one fails")
    func onlyTheFirstClaimSucceeds() {
        let latch = OnceOnlyLatch()
        #expect(latch.isAlreadyClaimed == false)
        #expect(latch.claim() == true)
        #expect(latch.claim() == false)
        #expect(latch.claim() == false)
        #expect(latch.isAlreadyClaimed == true)
    }

    /// The test that matters, and the one a plain `Bool` fails.
    ///
    /// `if !flag { flag = true }` is two steps, so two threads can both read
    /// `false` before either writes `true`, and both proceed.
    ///
    /// **The obvious version of this test does not catch that.** Handing 64
    /// blocks to `DispatchQueue.concurrentPerform` and checking the winner count
    /// passed 200 rounds against a deliberately non-atomic latch, because
    /// `concurrentPerform` starts its threads staggered: by the time the second
    /// one reaches `claim()`, the first has long since written `true`, and the
    /// race window is a couple of instructions wide.
    ///
    /// So the threads are lined up first. Each one signals that it is ready and
    /// then spins on `go`, which is only set once every thread has arrived — so
    /// they enter `claim()` within a few nanoseconds of each other rather than
    /// whenever the pool gets round to them. Against the non-atomic version that
    /// reports 2 or more winners within the first handful of rounds; against
    /// `OSAllocatedUnfairLock` it reports exactly 1, every round.
    @Test("Exactly one of many threads entering at the same instant wins")
    func onlyOneThreadWinsUnderContention() {
        let threadCount = 16

        // 200 rounds, ~4s. Measured against the non-atomic version: 14 rounds in
        // 400 double-claimed, so 200 misses it about once in a thousand runs
        // while halving what this costs the suite.
        for _ in 0..<200 {
            let latch = OnceOnlyLatch()
            let winners = Winners()
            // Deliberately not the type under test: a miscount here must not be
            // attributable to the latch's own locking.
            let ready = Atomic<Int>(0)
            let go = Atomic<Bool>(false)
            let finished = DispatchGroup()

            for _ in 0..<threadCount {
                finished.enter()
                Thread.detachNewThread {
                    ready.wrappingAdd(1, ordering: .relaxed)
                    while !go.load(ordering: .acquiring) { /* line up */ }
                    if latch.claim() { winners.record() }
                    finished.leave()
                }
            }

            while ready.load(ordering: .relaxed) < threadCount { /* wait for the line */ }
            go.store(true, ordering: .releasing)
            finished.wait()

            #expect(winners.count == 1)
        }
    }

    /// Counts winners without being the thing under test: a lock the latch does
    /// not share, so a miscount here cannot come from the latch's own locking.
    private final class Winners: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func record() {
            lock.lock()
            value += 1
            lock.unlock()
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }
}
