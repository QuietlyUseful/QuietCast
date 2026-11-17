import Foundation
import Testing
@testable import QuietCastCore

private func entry(_ title: String, kind: MediaKind = .music) -> MediaEntry {
    MediaEntry(
        id: MediaID(serverID: UUID(), kind: kind, remoteID: title),
        role: kind == .music ? .track : .book,
        title: title
    )
}

private func snapshot(
    _ entries: [MediaEntry] = [entry("Track 1"), entry("Track 2")],
    index: Int = 0,
    itemTime: TimeInterval = 0,
    ageInHours: Double = 0
) -> PlaybackSnapshot {
    PlaybackSnapshot(
        entries: entries,
        index: index,
        itemTime: itemTime,
        updatedAt: Date().addingTimeInterval(-ageInHours * 3600)
    )
}

/// Convenience over `ResumeRule.decide`, so each test names only what it is
/// actually about. Every default here is the boring case: nothing loaded,
/// nothing playing anywhere, nothing finished, the setting on.
private func decide(
    trigger: ResumeTrigger,
    loaded: MediaID? = nil,
    isPlaying: Bool = false,
    isOtherAudioPlaying: Bool = false,
    snapshots: [PlaybackSnapshot] = [],
    finishedIDs: Set<MediaID> = [],
    isEnabled: Bool = true
) -> ResumeDecision {
    ResumeRule.decide(
        trigger: trigger,
        loaded: loaded,
        isPlaying: isPlaying,
        isOtherAudioPlaying: isOtherAudioPlaying,
        snapshots: snapshots,
        finishedIDs: finishedIDs,
        isEnabled: isEnabled
    )
}

/// Picking up where the listener left off — in a car, at app launch, or because
/// somebody asked out loud.
@Suite("Resuming")
struct ResumeRuleTests {

    // MARK: - The report this was rebuilt from

    /// **The bug, exactly as it happened.** An audiobook listened to on a walk
    /// and paused three minutes earlier; a music playlist last played the day
    /// before; a car. What played was the playlist.
    ///
    /// The mechanism was a rule that stepped past any queue whose current item
    /// was finished, looking for one that was not — which sounds harmless and is
    /// not, because **music can never be finished.** `resumesPosition` is false
    /// for it, so no position is ever recorded, so it is never in the finished
    /// set, so it is permanently eligible. Any spoken-word queue that looked
    /// finished for any reason at all handed the car to the last album played.
    ///
    /// The book is cued rather than started, because a finished item is not
    /// worth starting — but it is the book that is on the car's screen, and the
    /// playlist is not playing.
    @Test("A book that looks finished never hands the car to an album")
    func finishedBookDoesNotFallThroughToMusic() {
        let book = entry("The Long Way Home", kind: .audiobook)
        let track = entry("Track 1", kind: .music)
        let audiobook = snapshot([book], ageInHours: 0.05)
        let playlist = snapshot([track], ageInHours: 20)

        let decision = decide(
            trigger: .carConnected,
            snapshots: [playlist, audiobook],
            finishedIDs: [book.id]
        )

        #expect(decision == .cue(.saved(audiobook)))
    }

    /// The same three-minute-old book, not finished: it plays, and the playlist
    /// is still nowhere near it.
    @Test("The most recent queue is what carries on")
    func newestWins() {
        let book = entry("The Long Way Home", kind: .audiobook)
        let audiobook = snapshot([book], ageInHours: 0.05)
        let playlist = snapshot([entry("Track 1")], ageInHours: 20)

        #expect(decide(trigger: .carConnected, snapshots: [playlist, audiobook]) == .play(.saved(audiobook)))
    }

    /// **What is loaded outranks anything on disk.** A paused book in the player
    /// is the listener's most recent decision, and no file can be more recent
    /// than it. The old car path did not look at the player at all — it went
    /// straight to the snapshot store, and would load a different queue on top
    /// of the one the listener had paused four minutes earlier.
    @Test("A paused item in the player is what resumes, not a saved queue")
    func loadedBeatsSaved() {
        let book = entry("The Long Way Home", kind: .audiobook)
        let playlist = snapshot([entry("Track 1")], ageInHours: 0.01)

        let decision = decide(trigger: .carConnected, loaded: book.id, snapshots: [playlist])

        #expect(decision == .play(.loaded(book.id)))
    }

    /// Resuming what is already loaded costs no server round trip, which is the
    /// whole reason it matters in a tunnel — but it must still obey the age
    /// rule, and the age of a loaded item is the age of the queue it came from.
    /// A process can sit cued for days.
    @Test("A loaded item is judged on the age of the queue behind it")
    func loadedItemUsesItsSnapshotAge() {
        let book = entry("An Old Book", kind: .audiobook)
        let ancient = snapshot([book], ageInHours: 24 * 9)

        #expect(decide(trigger: .carConnected, loaded: book.id, snapshots: [ancient]) == .cue(.loaded(book.id)))
    }

    // MARK: - Somebody else's audio

    /// The other half of the report: getting into the car with a video app
    /// already playing, and having this app take the session and start something
    /// of its own over the top. The old rule asked only whether *this* app was
    /// playing.
    ///
    /// Cued rather than declined: cueing is silent, so Now Playing still fills
    /// in and one press takes the car over deliberately.
    @Test("Another app's audio is never played over")
    func otherAudioIsNeverInterrupted() {
        let saved = snapshot(ageInHours: 0.1)
        for trigger in [ResumeTrigger.carConnected, .bluetoothAudio] {
            #expect(
                decide(trigger: trigger, isOtherAudioPlaying: true, snapshots: [saved])
                    == .cue(.saved(saved)),
                "\(trigger) must not start audio over another app"
            )
        }
    }

    /// The one that must never be got wrong in the other direction either.
    @Test("This app's own audio is never interrupted")
    func alreadyPlayingWins() {
        for trigger in ResumeTrigger.allCases {
            #expect(
                decide(trigger: trigger, isPlaying: true, snapshots: [snapshot()])
                    == .declined(.alreadyPlaying)
            )
        }
    }

    // MARK: - Triggers

    /// Opening an app is not a request for sound. It never was, and the rule now
    /// says so once rather than in whichever call site remembered.
    @Test("Opening the app cues and never plays")
    func openingTheAppIsSilent() {
        let fresh = snapshot(ageInHours: 0.01)
        #expect(decide(trigger: .appOpened, snapshots: [fresh]) == .cue(.saved(fresh)))
        // Including when the listener has turned car resume off: this is not a
        // car, and it makes no sound.
        #expect(
            decide(trigger: .appOpened, snapshots: [fresh], isEnabled: false) == .cue(.saved(fresh))
        )
    }

    /// "Play" means play. Not "play unless it is stale", or "unless you finished
    /// it", or "unless something else is going".
    @Test("An explicit request overrules every rule below it")
    func explicitAlwaysPlays() {
        let finished = entry("Episode 12", kind: .podcast)
        let ancient = snapshot([finished], ageInHours: 24 * 30)

        let decision = decide(
            trigger: .listenerAsked,
            isOtherAudioPlaying: true,
            snapshots: [ancient],
            finishedIDs: [finished.id],
            isEnabled: false
        )

        #expect(decision == .play(.saved(ancient)))
    }

    @Test("With the car setting off, a car does nothing")
    func respectsTheSetting() {
        for trigger in [ResumeTrigger.carConnected, .bluetoothAudio] {
            #expect(
                decide(trigger: trigger, snapshots: [snapshot()], isEnabled: false)
                    == .declined(.turnedOff)
            )
        }
    }

    @Test("Nothing to resume is not an error, it is nothing")
    func nothingToResume() {
        #expect(decide(trigger: .carConnected) == .declined(.nothingToResume))
    }

    /// An index past the end of the queue describes nothing playable. Treating
    /// it as resumable would start the car's Now Playing on an item that cannot
    /// be loaded.
    @Test("A snapshot pointing outside its own queue is not resumable")
    func unusableSnapshot() {
        let broken = PlaybackSnapshot(entries: [], index: 0, itemTime: 0, updatedAt: Date())
        #expect(decide(trigger: .carConnected, snapshots: [broken]) == .declined(.nothingToResume))
    }

    // MARK: - Staleness

    /// The whole reason the trigger is a parameter. CarPlay means a car;
    /// Bluetooth might be a kitchen speaker, so it has to have been recent.
    @Test("Bluetooth is given a shorter window than CarPlay")
    func bluetoothIsStricter() {
        // Yesterday evening: a car should carry on, a random speaker should not.
        let yesterday = snapshot(ageInHours: 20)

        #expect(decide(trigger: .carConnected, snapshots: [yesterday]) == .play(.saved(yesterday)))
        #expect(decide(trigger: .bluetoothAudio, snapshots: [yesterday]) == .cue(.saved(yesterday)))
    }

    /// Both windows have to cover the commute, which is the case the feature is
    /// mostly for: listening on the way to work, resuming on the way home.
    @Test("Both car triggers cover a there-and-back commute")
    func commuteWorksOnBoth() {
        let thisMorning = snapshot(ageInHours: 10)
        for trigger in [ResumeTrigger.carConnected, .bluetoothAudio] {
            #expect(
                decide(trigger: trigger, snapshots: [thisMorning]) == .play(.saved(thisMorning)),
                "\(trigger) must resume a listen from this morning"
            )
        }
    }

    @Test("A stale listen is cued silently rather than started")
    func staleIsCued() {
        let old = snapshot(ageInHours: 24 * 5)
        #expect(decide(trigger: .carConnected, snapshots: [old]) == .cue(.saved(old)))
    }

    /// A snapshot dated in the future is a clock that moved — a timezone change,
    /// or NTP settling after a cold boot — not a listen from next week. Reading
    /// it as impossibly stale would silently disable the feature.
    @Test("A snapshot from the future still resumes")
    func futureDatedSnapshotResumes() {
        let ahead = snapshot(ageInHours: -3)
        #expect(decide(trigger: .carConnected, snapshots: [ahead]) == .play(.saved(ahead)))
    }

    /// Finishing a book and getting in the car must not start it again from
    /// chapter one — and must not start something else instead either. See
    /// `finishedBookDoesNotFallThroughToMusic`.
    @Test("A finished item is cued, never restarted")
    func finishedIsNotRestarted() {
        let done = entry("Episode 12", kind: .podcast)
        let recent = snapshot([done], ageInHours: 0.1)
        #expect(decide(trigger: .carConnected, snapshots: [recent], finishedIDs: [done.id]) == .cue(.saved(recent)))
    }

    // MARK: - Shape

    @Test("A cue is recognised as one, and a decline has no target")
    func decisionShape() {
        let anything = snapshot()
        #expect(ResumeDecision.cue(.saved(anything)).isCue)
        #expect(!ResumeDecision.play(.saved(anything)).isCue)
        #expect(!ResumeDecision.declined(.turnedOff).isCue)
        #expect(ResumeDecision.declined(.turnedOff).target == nil)
    }

    /// Only a car claims the audio session for a cued item, and only a car
    /// should: it is what makes a steering wheel's play button reach this app,
    /// and it is an interruption of anything else that holds one.
    @Test("Only CarPlay claims the session for something it has merely cued")
    func onlyCarPlayClaimsTheSession() {
        #expect(ResumeTrigger.carConnected.claimsSessionWhenCueing)
        for trigger in [ResumeTrigger.bluetoothAudio, .appOpened, .listenerAsked] {
            #expect(!trigger.claimsSessionWhenCueing)
        }
    }
}

/// The record that makes "carry on with the album" answerable at all.
@Suite("Playback snapshot")
struct PlaybackSnapshotTests {

    /// Shuffle lives in `PlaybackQueue.order`, and `position` indexes that, not
    /// `entries`. A snapshot storing raw entries with that index would resume a
    /// shuffled queue on the wrong track.
    /// Asserts the property that matters rather than the shape: **what
    /// `playOrder` says will play is what actually plays.**
    ///
    /// The first version of this test compared `playOrder[position]` against
    /// `current` straight after shuffling, and passed against an implementation
    /// that ignored shuffle entirely — because `setShuffled` moves the current
    /// item to the front and sets `position` to zero, so both agree at exactly
    /// that moment. Walking the queue is what separates them.
    @Test("A shuffled queue is stored in the order it will actually play")
    func shuffleIsFlattened() {
        let titles = (0..<8).map { "Track \($0)" }
        var queue = PlaybackQueue(entries: titles.map { entry($0) }, startingAt: 0)
        queue.setShuffled(true)

        let claimed = queue.playOrder.map(\.id)
        let from = queue.position

        var actual: [MediaID] = []
        if let current = queue.current { actual.append(current.id) }
        while let next = queue.advance() { actual.append(next.id) }

        #expect(Set(claimed) == Set(queue.entries.map(\.id)), "no track lost or duplicated")
        #expect(
            Array(claimed[from...]) == actual,
            "the snapshot would resume a shuffled queue in a different order than it plays"
        )
    }

    /// A two-thousand-track playlist would otherwise write a megabyte of JSON on
    /// every track change.
    @Test("A long queue is trimmed around what is about to play, not from the front")
    func trimsAroundTheCurrentItem() {
        let entries = (0..<1000).map { entry("Track \($0)") }
        let deep = PlaybackSnapshot(
            entries: entries,
            index: 900,
            itemTime: 0,
            updatedAt: Date()
        )

        #expect(deep.entries.count == PlaybackSnapshot.maximumEntries)
        #expect(deep.current?.title == "Track 900", "the item playing must survive the trim")
        // What is coming next matters; what is already behind does not.
        #expect(deep.entries.last?.title == "Track 999")
    }

    @Test("A short queue is kept whole and its index untouched")
    func shortQueueIsUnchanged() {
        let entries = (0..<10).map { entry("Track \($0)") }
        let small = PlaybackSnapshot(entries: entries, index: 3, itemTime: 12, updatedAt: Date())
        #expect(small.entries.count == 10)
        #expect(small.index == 3)
        #expect(small.current?.title == "Track 3")
    }

    @Test("An empty queue is not usable")
    func emptyIsNotUsable() {
        #expect(!PlaybackSnapshot(entries: [], index: 0, itemTime: 0, updatedAt: Date()).isUsable)
    }
}

/// The line a resume has to be explainable from.
///
/// `os_log` writes a bounded number of bytes per entry. A `.saved` decision
/// printed with `String(describing:)` carries the whole `PlaybackSnapshot` —
/// every `MediaEntry` in the queue — so the argument overran the buffer and
/// took the rest of the line with it. The device log read
///
///     Resume (appOpened): cue(QuietCastCore.ResumeTarget.saved(… <decode: missing data>
///
/// with `loaded:`, `playing:`, `other audio:` and the candidate list — every
/// field added so that a resume could be explained at all — simply gone.
@Suite("Resume logging")
struct ResumeLogDescriptionTests {

    /// Generous next to a one-line log entry and far under `os_log`'s budget;
    /// the point is that it does not grow with the queue.
    private static let sane = 120

    @Test("A decision describes itself in one short line")
    func decisionIsShort() {
        // Under `PlaybackSnapshot.maximumEntries`, so the trim is not what is
        // being measured here.
        let long = (0..<250).map { entry("Track \($0)") }
        let decision = ResumeDecision.cue(.saved(snapshot(long, index: 240)))

        let described = decision.logDescription
        #expect(described.count < Self.sane, "the line was \(described.count) characters")
        // **Against the thing it replaced**, so this cannot be quietly
        // satisfied by returning `String(describing:)` again. That is what the
        // log line used to print, and what overran `os_log`'s buffer.
        let byDefault = String(describing: decision)
        #expect(
            byDefault.count > 2_000,
            "the default description is only \(byDefault.count) characters, so this guard measures nothing"
        )
        // Short is not the whole requirement — it has to still answer the
        // question the line exists for.
        #expect(described.hasPrefix("cue saved music/"))
        #expect(described.contains("241 of 250"))
    }

    @Test("Nothing in the line grows with the queue")
    func lengthDoesNotTrackTheQueue() {
        let short = ResumeDecision.play(.saved(snapshot([entry("Track 1")]))).logDescription
        let long = ResumeDecision.play(
            .saved(snapshot((0..<250).map { entry("Track \($0)") }))
        ).logDescription
        // Only the "n of m" counter may differ, and only by its digits.
        #expect(long.count - short.count < 8)
    }

    @Test("Every case says what it is")
    func everyCaseIsNamed() {
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "bk-1")
        #expect(ResumeDecision.play(.loaded(id)).logDescription == "play loaded audiobook/bk-1")
        #expect(
            ResumeDecision.declined(.alreadyPlaying).logDescription
                == "declined (already playing)"
        )
        #expect(
            ResumeDecision.declined(.nothingToResume).logDescription
                == "declined (nothing to resume)"
        )
        #expect(ResumeDecision.declined(.turnedOff).logDescription == "declined (turned off)")
    }
}
