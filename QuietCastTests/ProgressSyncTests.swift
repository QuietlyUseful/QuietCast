import Foundation
import Testing
@testable import QuietCastCore

@Suite("Progress store")
struct ProgressStoreTests {

    private let server = UUID(uuidString: "5B3F2C1A-0000-4000-8000-000000000001")!

    private func makeStore() -> ProgressStore {
        ProgressStore(
            directory: FileManager.default.temporaryDirectory
                .appending(path: "quietcast-progress-tests/\(UUID().uuidString)", directoryHint: .isDirectory)
        )
    }

    private func book(_ id: String = "bk-1") -> MediaID {
        MediaID(serverID: server, kind: .audiobook, remoteID: id)
    }

    private func track() -> MediaID {
        MediaID(serverID: server, kind: .music, remoteID: "tr-1")
    }

    @Test("Records and reads back a position")
    func recordsPosition() async {
        let store = makeStore()
        await store.record(book(), position: 1_200, duration: 5_400)

        let progress = await store.progress(for: book())
        #expect(progress?.position == 1_200)
        #expect(progress?.duration == 5_400)
        #expect(progress?.isFinished == false)
    }

    @Test("Positions survive being reloaded from disk")
    func persistsAcrossLaunches() async {
        // The whole point: closing the app must not lose where you were.
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "quietcast-progress-tests/\(UUID().uuidString)", directoryHint: .isDirectory)

        let first = ProgressStore(directory: directory)
        await first.record(book(), position: 4_000, duration: 5_400)

        let second = ProgressStore(directory: directory)
        #expect(await second.progress(for: book())?.position == 4_000)
        // And it is still owed to the server.
        #expect(await second.pending().count == 1)
    }

    @Test("A position near the end counts as finished")
    func marksEffectivelyFinished() async {
        // Players rarely hit the exact final frame, and a book stuck at 99% is a
        // small constant annoyance.
        let store = makeStore()
        await store.record(book(), position: 5_398, duration: 5_400)
        #expect(await store.progress(for: book())?.isFinished == true)

        await store.record(book("bk-2"), position: 5_000, duration: 5_400)
        #expect(await store.progress(for: book("bk-2"))?.isFinished == false)
    }

    @Test("Music is recorded locally but never queued for push")
    func musicIsNotQueued() async {
        // Subsonic has no resume position, so queueing one would build an outbox
        // that can never drain.
        let store = makeStore()
        await store.record(track(), position: 60, duration: 200, needsPush: false)

        #expect(await store.progress(for: track())?.position == 60)
        #expect(await store.pending().isEmpty)
    }

    @Test("Marking played records the end and queues it for the server")
    func marksPlayed() async {
        // An episode you decided to skip must not sit in Continue listening
        // forever.
        let store = makeStore()
        await store.record(book(), position: 900, duration: 5_400, isFinished: true)

        let progress = await store.progress(for: book())
        #expect(progress?.isFinished == true)
        #expect(await store.pending().count == 1)
    }

    @Test("Marking unplayed rewinds to the start")
    func marksUnplayed() async {
        let store = makeStore()
        await store.record(book(), position: 5_400, duration: 5_400)
        #expect(await store.progress(for: book())?.isFinished == true)

        await store.record(book(), position: 0, duration: 5_400, isFinished: false)

        let progress = await store.progress(for: book())
        #expect(progress?.position == 0)
        #expect(progress?.isFinished == false)
    }

    // MARK: - Merging

    @Test("A newer remote position is accepted")
    func acceptsNewerRemote() async {
        let store = makeStore()
        let old = Date().addingTimeInterval(-3_600)
        await store.record(book(), position: 1_000, duration: 5_400, now: old)

        let accepted = await store.merge(
            RemoteProgress(id: book(), position: 3_000, duration: 5_400, isFinished: false, updatedAt: Date())
        )

        #expect(accepted)
        #expect(await store.progress(for: book())?.position == 3_000)
    }

    @Test("An older remote position is refused")
    func refusesStaleRemote() async {
        // This is what stops another device's stale position rewinding this one.
        let store = makeStore()
        await store.record(book(), position: 4_000, duration: 5_400, now: Date())

        let accepted = await store.merge(
            RemoteProgress(
                id: book(),
                position: 100,
                duration: 5_400,
                isFinished: false,
                updatedAt: Date().addingTimeInterval(-7_200)
            )
        )

        #expect(!accepted)
        #expect(await store.progress(for: book())?.position == 4_000)
    }

    @Test("Accepting a remote position clears what was owed for it")
    func mergeClearsOutbox() async {
        let store = makeStore()
        await store.record(book(), position: 100, duration: 5_400, now: Date().addingTimeInterval(-60))
        #expect(await store.pending().count == 1)

        await store.merge(
            RemoteProgress(id: book(), position: 900, duration: 5_400, isFinished: false, updatedAt: Date())
        )

        #expect(await store.pending().isEmpty)
    }

    @Test("A successful push clears the outbox; a failed one leaves it")
    func outboxLifecycle() async {
        let store = makeStore()
        await store.record(book("a"), position: 10, duration: 100)
        await store.record(book("b"), position: 20, duration: 100)
        #expect(await store.pending().count == 2)

        await store.markPushed(await store.pending().filter { $0.id == book("a") })

        let remaining = await store.pending()
        #expect(remaining.count == 1)
        #expect(remaining.first?.id.remoteID == "b")
    }

    /// CC11: the push of an older record must not clear the flag of a newer
    /// one recorded while it was in flight.
    @Test("A record made while its older one was being pushed stays owed")
    func newerRecordSurvivesAnOlderPush() async {
        let store = makeStore()
        let start = Date(timeIntervalSince1970: 1_000_000)
        await store.record(book("a"), position: 10, duration: 100, now: start)
        let sent = await store.pending()

        // While that is on its way: the listener marks it unplayed.
        await store.record(book("a"), position: 0, duration: 100, isFinished: false, now: start.addingTimeInterval(30))
        await store.markPushed(sent)

        let owed = await store.pending()
        #expect(owed.map(\.id) == [book("a")], "the newer record was never going to be sent")
        #expect(owed.first?.position == 0)
    }
}

@Suite("Flush scheduling")
struct FlushSchedulingTests {

    /// The bug this suite exists for.
    ///
    /// Durable positions arrive every ten seconds while audio plays, and the
    /// flush delay is fifteen. Re-arming the timer on each one meant it was
    /// always replaced before it could fire, so **nothing was pushed for as long
    /// as playback continued** — an hour of listening reached Audiobookshelf as
    /// whatever position happened to be recorded when the app was last
    /// backgrounded.
    @Test("A flush already due survives the next position")
    func doesNotStarveUnderRepeatedRecords() {
        let now = Date()
        let due = now.addingTimeInterval(5)

        #expect(
            ProgressCoordinator.shouldReschedule(
                pending: due,
                delay: ProgressCoordinator.flushInterval,
                now: now
            ) == false
        )
    }

    @Test("Nothing scheduled means scheduling")
    func schedulesWhenIdle() {
        #expect(ProgressCoordinator.shouldReschedule(pending: nil, delay: 15) == true)
    }

    @Test("Stopping pre-empts a flush that was waiting")
    func immediateFlushWins() {
        // `endPlayback` asks for a flush now. A timer already ticking towards
        // fifteen seconds' time must give way to it, or stopping would not be
        // the prompt push it is meant to be.
        let now = Date()
        #expect(
            ProgressCoordinator.shouldReschedule(
                pending: now.addingTimeInterval(15),
                delay: 0,
                now: now
            ) == true
        )
    }

    @Test("A flush that is overdue is replaced rather than waited on")
    func replacesOverdueDeadline() {
        // A deadline in the past belongs to a task that has already run or been
        // cancelled. Deferring to it would mean never scheduling again — the
        // same permanent silence this suite exists to prevent, arrived at from
        // the other direction.
        let now = Date()
        #expect(
            ProgressCoordinator.shouldReschedule(
                pending: now.addingTimeInterval(-30),
                delay: 15,
                now: now
            ) == true
        )
    }
}

@Suite("Resume policy")
struct ResumePolicyTests {

    private let server = UUID()

    private func progress(
        position: TimeInterval,
        isFinished: Bool = false,
        ago: TimeInterval
    ) -> LocalProgress {
        LocalProgress(
            id: MediaID(serverID: server, kind: .audiobook, remoteID: "bk"),
            position: position,
            duration: 5_400,
            isFinished: isFinished,
            updatedAt: Date().addingTimeInterval(-ago)
        )
    }

    @Test("Rewind grows with time away")
    func backStepScales() {
        // The context you have lost scales with how long you were gone, so a
        // fixed rewind is either useless or annoying at one end of the range.
        #expect(ResumePolicy.backStep(sinceLastPlayed: 30) == 0)
        #expect(ResumePolicy.backStep(sinceLastPlayed: 300) == 5)
        #expect(ResumePolicy.backStep(sinceLastPlayed: 1_800) == 10)
        #expect(ResumePolicy.backStep(sinceLastPlayed: 7_200) == 20)
        #expect(ResumePolicy.backStep(sinceLastPlayed: 172_800) == 30)
    }

    @Test("Resuming a book steps back a little")
    func resumesWithBackStep() {
        let position = ResumePolicy.startPosition(
            for: progress(position: 3_000, ago: 7_200),
            kind: .audiobook
        )
        #expect(position == 2_980)
    }

    @Test("A finished book starts from the beginning")
    func finishedRestarts() {
        // Otherwise replaying one drops you on its last frame.
        let position = ResumePolicy.startPosition(
            for: progress(position: 5_400, isFinished: true, ago: 60),
            kind: .audiobook
        )
        #expect(position == 0)
    }

    @Test("Music never resumes")
    func musicDoesNotResume() {
        let position = ResumePolicy.startPosition(
            for: progress(position: 90, ago: 60),
            kind: .music
        )
        #expect(position == 0)
    }

    @Test("Nothing known means starting at the beginning")
    func noProgressStartsAtZero() {
        #expect(ResumePolicy.startPosition(for: nil, kind: .audiobook) == 0)
    }

    @Test("The back step never runs past the start of the book")
    func backStepClamps() {
        let position = ResumePolicy.startPosition(
            for: progress(position: 3, ago: 172_800),
            kind: .audiobook
        )
        #expect(position == 0)
    }
}
