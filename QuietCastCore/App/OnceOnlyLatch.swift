import Foundation
import os

/// Lets exactly one caller through, whichever thread it arrives on.
///
/// Written for `BGTask.setTaskCompleted(success:)`, which may be called **at
/// most once** — a second call is documented misuse. Two callers race for it:
/// the work finishing normally, and iOS's expiration handler firing because the
/// few seconds it granted have run out. Cancelling the work does not settle that
/// race, because Swift cancellation is cooperative — checked, not enforced — so
/// a cancelled `Task` can still run to its own completion call after the
/// expiration handler has already made one.
///
/// A plain `var hasCompleted` captured by both closures is not enough, and was
/// what this replaced. The two callers are genuinely on different threads: the
/// expiration handler is invoked by `BackgroundTasks` on a queue of its own
/// choosing, not the one the launch handler was registered with, so the flag
/// was being read and written concurrently with no synchronisation at all.
public final class OnceOnlyLatch: Sendable {

    private let isClaimed = OSAllocatedUnfairLock(initialState: false)

    public init() {}

    /// `true` for the first caller only; `false` for every caller after it.
    ///
    /// The check and the set are one atomic step on purpose. Testing a flag and
    /// then setting it as two steps is the bug this type exists to remove — both
    /// callers can pass the test before either performs the set.
    public func claim() -> Bool {
        isClaimed.withLock { claimed in
            if claimed { return false }
            claimed = true
            return true
        }
    }

    /// Whether the latch has already been claimed, for tests and assertions.
    /// Not a guard to branch on — by the time you act on it another thread may
    /// have claimed it. Use ``claim()`` for that.
    public var isAlreadyClaimed: Bool {
        isClaimed.withLock { $0 }
    }
}
