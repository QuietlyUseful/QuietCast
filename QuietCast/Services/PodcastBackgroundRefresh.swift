import BackgroundTasks
import Foundation
import QuietCastCore
import os

/// Wakes periodically to ask the server what has been published.
///
/// This is the piece that makes both new-episode notifications and podcast
/// auto-download real. Until now `PodcastAutoDownloader.sweep` had **exactly one
/// caller — the Downloads settings screen** — so "download new episodes
/// automatically" only happened while the listener was looking at the switch
/// that turned it on. The tenth time in this project that something built has
/// turned out to be unreachable from two files away.
///
/// `BGAppRefreshTask` and not a timer, because there is no such thing as a timer
/// that runs while an app is suspended. iOS grants these opportunistically,
/// learning when the app is normally used, and gives a few seconds of runtime
/// with no guarantee of when — which is why the settings screen says "within a
/// few hours" rather than promising anything sharper.
@MainActor
enum PodcastBackgroundRefresh {

    /// Must match `BGTaskSchedulerPermittedIdentifiers` in `Info.plist`. A
    /// mismatch is not a build error — it is a crash on the `register` call
    /// below, at launch, every time.
    static let taskIdentifier = "uk.co.quietlyuseful.quietcast.podcastRefresh"

    /// The soonest iOS is asked to consider running it again: Core's, which
    /// Android's job asks for too.
    static var earliestInterval: TimeInterval { PodcastRefresh.earliestInterval }

    private static let log = Logger(
        subsystem: "uk.co.quietlyuseful.quietcast",
        category: "podcasts.refresh"
    )

    /// Registers the handler. **Must be called before the app finishes
    /// launching**, which is why it happens in the `App` initialiser rather than
    /// in a `.task` — a registration made after launch is rejected.
    static func register(services: AppServices) {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: taskIdentifier,
            // **`.main`, never `nil`.** The header is explicit: "Pass `nil` to
            // use a default *background* queue" — not the main one, as a comment
            // here used to claim. `MainActor.assumeIsolated` below then ran on a
            // dispatch workloop worker thread, `dispatch_assert_queue` failed,
            // and the app died on `EXC_BREAKPOINT` roughly half a second into
            // every background launch — invisible in normal use, because the
            // only way in is iOS waking the app with nobody watching. It reached
            // TestFlight and crashed there overnight.
            //
            // Naming the main queue is what makes the isolation below true,
            // rather than assumed. It also keeps `handle` synchronous, so the
            // expiration handler is installed before this returns — iOS may
            // expire the task immediately, and an expiry arriving before its
            // handler exists is a task that never completes.
            using: .main
        ) { task in
            MainActor.assumeIsolated {
                guard let refresh = task as? BGAppRefreshTask else { return task.setTaskCompleted(success: false) }
                handle(refresh, services: services)
            }
        }
    }

    /// Asks iOS to run it again. Called after every run and on entering the
    /// background — a submitted request is consumed when it fires, so failing to
    /// resubmit stops the feature dead after one refresh.
    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: taskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: earliestInterval)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // Throws in the simulator, and whenever the user has switched
            // Background App Refresh off for the app. Neither is worth
            // surfacing: the sweep still runs when the app is next opened.
            log.debug("Could not schedule refresh: \(LogSafe.describe(error), privacy: .public)")
        }
    }

    private static func handle(_ task: BGAppRefreshTask, services: AppServices) {
        // Resubmitted first, so an expiry or a crash below cannot end the chain.
        schedule()

        // `setTaskCompleted` may be called **at most once** — calling it a
        // second time is documented misuse. The work finishing normally and
        // the expiration handler firing are racing to be the one that calls
        // it, and cancelling `work` does not stop it instantly: cooperative
        // cancellation is checked, not enforced, so the `Task` below can
        // still reach its own `setTaskCompleted` after the handler already
        // called its own.
        //
        // A captured `var hasCompleted` used to hold that line, and could not:
        // the two claimants run on different threads — the expiration handler is
        // called by `BackgroundTasks` on a queue of its own, not the main one
        // this task is registered against — so it was an unsynchronised flag
        // read and written concurrently, and `if !flag { flag = true }` lets
        // both through whenever they interleave.
        let completion = OnceOnlyLatch()

        let work = Task {
            let count = await run(services: services)
            guard completion.claim() else { return }
            task.setTaskCompleted(success: true)
            log.info("Background refresh found \(count, privacy: .public) new episode(s)")
        }

        // iOS gives a few seconds and then wants the task back. This is the
        // one path that **must** call `setTaskCompleted` itself rather than
        // wait for `work` to notice it was cancelled — `run(services:)` has no
        // cancellation checks in its own loops, so waiting for it to unwind on
        // its own would mean this handler existing did nothing at all.
        task.expirationHandler = expiryHandler(for: TaskBox(task: task), cancelling: work, latch: completion)
    }

    /// The expiry handler, made **outside the main actor** (pre-submission
    /// hardening CC2).
    ///
    /// Written inline in `handle`, which is main-actor isolated, the closure
    /// was isolated to the main actor too, and Swift 6 checks that when it is
    /// called; BackgroundTasks calls it on a queue of its own (the comment on
    /// the latch above says so, and the header promises nothing), so an
    /// expiry would have been `_dispatch_assert_queue_fail`: the trap
    /// `NowPlayingPresenter.artwork(showing:bounds:)` and `register(using:)`
    /// already document, on the one path no foreground test reaches.
    nonisolated static func expiryHandler(
        for task: TaskBox,
        cancelling work: Task<Void, Never>,
        latch completion: OnceOnlyLatch
    ) -> @Sendable () -> Void {
        {
            work.cancel()
            guard completion.claim() else { return }
            task.task?.setTaskCompleted(success: false)
            expiryLog.debug("Background refresh expired before finishing")
        }
    }

    /// The task, carried into the expiry handler. `setTaskCompleted` may be
    /// called from any thread; the latch makes sure it is called once.
    struct TaskBox: @unchecked Sendable {
        let task: BGTask?
    }

    private nonisolated static let expiryLog = Logger(
        subsystem: "uk.co.quietlyuseful.quietcast",
        category: "podcasts.refresh"
    )

    /// Whether anything the refresh does is switched on. Neither is by
    /// default, and a wake with nothing to do signed in to every server.
    static func isWanted(by services: AppServices) -> Bool {
        PodcastRefresh.isWanted(by: services)
    }

    /// Schedules the next wake only when it has work, and withdraws one
    /// already asked for when it has none (pre-submission hardening AR6).
    static func scheduleIfWanted(by services: AppServices) {
        guard isWanted(by: services) else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskIdentifier)
            return
        }
        schedule()
    }

    /// Checked when the app becomes active, not only on the OS's own schedule:
    /// iOS grants a background refresh sparingly, and the app already open is
    /// the far more common moment. When it is due is Core's
    /// (`PodcastRefresh.isDue`), as is everything the sweep decides.
    static func runIfDue(
        services: AppServices,
        minimumInterval: TimeInterval = PodcastRefresh.foregroundInterval,
        now: Date = Date()
    ) {
        guard PodcastRefresh.isDue(for: services, minimumInterval: minimumInterval, now: now) else { return }
        Task { await run(services: services) }
    }

    /// One sweep, announced through the notification centre. The sweep itself
    /// is Core's (`PodcastRefresh.run`), shared with Android.
    @discardableResult
    static func run(services: AppServices) async -> Int {
        await PodcastRefresh.run(services: services, poster: EpisodeNotifier())
    }
}
