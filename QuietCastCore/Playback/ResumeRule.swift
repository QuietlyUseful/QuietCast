import Foundation

/// Why the app is considering starting something the listener did not just tap.
///
/// Four signals reach this, and they are **not** equally strong. Getting into a
/// car is a reason to make a noise; opening an app is not, and neither is a
/// speaker appearing in a kitchen.
public enum ResumeTrigger: Equatable, Sendable, CaseIterable {
    /// A car's own system connected: CarPlay (its scene came up) or Android
    /// Auto. This means a car and nothing else. Was `carPlay`, before a
    /// second car shared the rule.
    case carConnected
    /// A Bluetooth audio route appeared. Usually a car stereo — but iOS reports
    /// a kitchen speaker and most headphones the same way, so this is a guess.
    case bluetoothAudio
    /// The app was opened. **Never a request for sound**, only for the mini
    /// player to show what you were last doing.
    case appOpened
    /// The listener asked, in words: Siri's "play", a Shortcut. The only
    /// trigger that overrules everything below.
    case listenerAsked
    /// A play command with no words behind it: the steering wheel, a headset's
    /// button, the car's own Now Playing, Android's resumption. A press is a
    /// press, so it overrules what `listenerAsked` does, with one exception:
    /// **it does not start a finished book or episode over.** Many cars send
    /// this themselves on connecting, and to one that does, "play" over a book
    /// finished the night before is not a wish to hear it again. It was
    /// `listenerAsked` until the audit of 1.3 (F1) found that a car's play to a
    /// closed app restarted a finished book and took its finished mark off.
    /// In that book's place it plays the newest book or podcast part way
    /// through, if there is one (§3.107).
    case remoteCommand

    /// Whether the "Carry on in the car" setting applies.
    ///
    /// It is about cars, so it governs the two car signals and nothing else.
    /// Cueing at app open predates it and makes no sound; an explicit request
    /// is an explicit request.
    public var obeysTheCarSetting: Bool {
        switch self {
        case .carConnected, .bluetoothAudio: true
        case .appOpened, .listenerAsked, .remoteCommand: false
        }
    }

    /// Whether this signal is allowed to make a sound at all.
    public var mayStartPlayback: Bool {
        switch self {
        case .carConnected, .bluetoothAudio, .listenerAsked, .remoteCommand: true
        case .appOpened: false
        }
    }

    /// A direct instruction from the listener, which beats every rule about
    /// staleness and what else the phone is doing, and for words, about
    /// finished items too (`startsOverWhatIsFinished`).
    public var isExplicit: Bool {
        switch self {
        case .listenerAsked, .remoteCommand: true
        case .carConnected, .bluetoothAudio, .appOpened: false
        }
    }

    /// Whether this signal may play, from its beginning, a book or an episode
    /// the listener has finished: which takes its finished mark off, on the
    /// phone and then on the server.
    ///
    /// Only words may. A button cannot say which thing it means.
    public var startsOverWhatIsFinished: Bool {
        switch self {
        case .listenerAsked: true
        case .carConnected, .bluetoothAudio, .appOpened, .remoteCommand: false
        }
    }

    /// How long ago the listener can have stopped and still have playback start
    /// on its own. `nil` means the age is not a consideration.
    ///
    /// **A car's own system has no limit** (the developer's decision,
    /// 2026-12-25). It is unambiguous: it is a car. It had a day and a half,
    /// for a road trip broken by a night in a hotel, and after a quiet weekend
    /// the car sat silent, which read as the feature being broken.
    ///
    /// **Bluetooth gets twelve hours.** Long enough for the commute this is
    /// mostly for: listening in on the way to work and having it resume on the
    /// way home. Short enough that plugging headphones in on a Saturday to take
    /// a call does not start an audiobook you had finished with on Thursday. A
    /// false start here is worse than a missed one, because the listener did not
    /// ask for a car in the first place.
    public var maximumAge: TimeInterval? {
        switch self {
        case .bluetoothAudio: 12 * 60 * 60
        case .carConnected, .appOpened, .listenerAsked, .remoteCommand: nil
        }
    }

    /// Whether cueing should also take the audio session.
    ///
    /// **This is what makes the car's own play button work.** A cued item
    /// publishes to `MPNowPlayingInfoCenter`, but the system decides which app a
    /// hardware transport button reaches from who holds an **active audio
    /// session** — so an app that has published Now Playing information and
    /// nothing else is not the app the steering wheel is talking to. Whatever
    /// held the session last is, which in the report this was rebuilt from was a
    /// video app in another Space entirely.
    ///
    /// Only ever acted on when nothing else is playing (see `ResumeRule`),
    /// because taking a `.playback` session interrupts whoever has it.
    public var claimsSessionWhenCueing: Bool {
        switch self {
        case .carConnected: true
        case .bluetoothAudio, .appOpened, .listenerAsked, .remoteCommand: false
        }
    }
}

/// What resuming would act on.
///
/// Two cases, and the order between them is the whole of one bug: **what is
/// already loaded outranks anything on disk.** The player holding a paused book
/// means the listener was listening to that book, more recently than any file
/// can describe, and swapping a different queue in underneath it is the app
/// overruling them.
public enum ResumeTarget: Equatable, Sendable {
    /// The item the player already holds, paused or cued.
    case loaded(MediaID)
    /// A saved queue, to be loaded from scratch.
    case saved(PlaybackSnapshot)

    public var id: MediaID? {
        switch self {
        case let .loaded(id): id
        case let .saved(snapshot): snapshot.current?.id
        }
    }

    /// What to write in a log line, in a bounded number of characters.
    ///
    /// **`String(describing:)` on this type prints a whole `PlaybackSnapshot`**,
    /// `entries` and all — kilobytes for an album, far more for a long
    /// playlist. `os_log` has a fixed buffer per entry, so the oversized
    /// argument took the rest of the line down with it: the device log that
    /// this decision is meant to be diagnosable from read
    ///
    ///     Resume (appOpened): cue(QuietCastCore.ResumeTarget.saved(… <decode: missing data>
    ///
    /// with `loaded:`, `playing:`, `other audio:` and the whole candidate list
    /// — every field added precisely so a resume could be explained — gone.
    /// A log line that discards its evidence when the state gets interesting
    /// is worse than no line at all, because it looks like it worked.
    public var logDescription: String {
        switch self {
        case let .loaded(id): "loaded \(id.kind.rawValue)/\(id.remoteID)"
        case let .saved(snapshot):
            "saved \(snapshot.current?.id.kind.rawValue ?? "unusable")"
                + "/\(snapshot.current?.id.remoteID ?? "-")"
                + " \(snapshot.index + 1) of \(snapshot.entries.count)"
        }
    }
}

public enum ResumeDecision: Equatable, Sendable {
    /// Load it and start it.
    case play(ResumeTarget)
    /// Load it, paused. Now Playing shows the right thing and one press starts
    /// it, but nothing begins on its own.
    case cue(ResumeTarget)
    case declined(Reason)

    public enum Reason: Equatable, Sendable {
        /// "Carry on in the car" is off.
        case turnedOff
        /// No saved queue, and nothing loaded.
        case nothingToResume
        /// This app is already playing. Whatever it is, the listener chose it
        /// more recently than we did.
        case alreadyPlaying
        /// The newest thing is a book or an episode the listener has finished,
        /// nothing follows it in its queue, what asked was a button, and
        /// there is no other book or podcast part way through to play.
        case finished
        /// Whoever asked stopped waiting before it could start: the time iOS
        /// gave a background play ran out, or the car went. Starting it now
        /// would be audio nobody is there to have asked for.
        case noLongerWanted
    }

    /// Whether acting on this decision should stop short of making a sound.
    public var isCue: Bool {
        if case .cue = self { return true }
        return false
    }

    public var target: ResumeTarget? {
        switch self {
        case let .play(target), let .cue(target): target
        case .declined: nil
        }
    }

    /// See `ResumeTarget.logDescription` — this is the half that was being
    /// printed, and the snapshot inside it is what blew the line's budget.
    public var logDescription: String {
        switch self {
        case let .play(target): "play \(target.logDescription)"
        case let .cue(target): "cue \(target.logDescription)"
        case let .declined(reason): "declined (\(reason.logDescription))"
        }
    }
}

public extension ResumeDecision.Reason {
    var logDescription: String {
        switch self {
        case .turnedOff: "turned off"
        case .nothingToResume: "nothing to resume"
        case .alreadyPlaying: "already playing"
        case .finished: "finished, nothing follows it, and nothing else is part way through"
            case .noLongerWanted: "whoever asked stopped waiting"
        }
    }
}

/// The one rule for picking things up again.
///
/// ### What this replaced, and why
///
/// There were three answers to "what should we carry on with", in three files,
/// and they disagreed:
///
/// - the car asked for the newest queue **that was not finished**,
/// - opening the app asked for the newest queue of any kind,
/// - the Siri intent asked for the newest queue and ignored what was loaded.
///
/// The first of those is what put a music playlist on in a car over an audiobook
/// that had been paused three minutes earlier. Stepping past a "finished" queue
/// to find an unfinished one sounds harmless and is not: **music can never be
/// finished.** `MediaKind.resumesPosition` is false for it, so no position is
/// ever recorded, so it is never in the finished set, so it is permanently
/// eligible — and any spoken-word queue that looks finished for any reason at
/// all, including a stale flag pulled from a server, hands the car over to the
/// last album that happened to be played. A rule whose failure mode is "start a
/// completely different kind of media" is the wrong rule.
///
/// So: **the most recent thing wins, always, and being finished changes only
/// whether it starts or waits.** The car's own Resume list is one tap away for
/// everything else, which is what it is for.
public enum ResumeRule {

    /// - Parameters:
    ///   - trigger: what happened, which sets how much licence this has.
    ///   - loaded: what the player is already holding, if anything.
    ///   - isPlaying: whether **this app** is already sounding.
    ///   - isOtherAudioPlaying: whether **another app** is. Never a reason to
    ///     do nothing, always a reason to stay quiet: cueing is silent, so the
    ///     mini player and Now Playing still fill in.
    ///   - snapshots: every saved queue, in any order. `PlaybackSnapshotStore`
    ///     keeps one slot per kind, so there are up to three.
    ///   - finishedIDs: the items the listener has already finished. Passed as
    ///     a set rather than looked up here because the answer lives in
    ///     `ProgressCoordinator`, on the main actor, and this rule must stay
    ///     testable without one.
    ///   - isEnabled: the listener's "Carry on in the car" setting.
    ///   - now: injected so the staleness rule can be tested without waiting.
    public static func decide(
        trigger: ResumeTrigger,
        loaded: MediaID?,
        isPlaying: Bool,
        isOtherAudioPlaying: Bool,
        snapshots: [PlaybackSnapshot],
        partHeard: [PlaybackSnapshot] = [],
        finishedIDs: Set<MediaID>,
        isEnabled: Bool,
        carHasHadItsResume: Bool = false,
        now: Date = Date()
    ) -> ResumeDecision {
        // Checked before the setting on purpose: someone with the setting off
        // who is already listening is not a case worth distinguishing, but
        // *stopping* what is playing would be, and reading this order wrongly is
        // how that bug gets written.
        guard !isPlaying else { return .declined(.alreadyPlaying) }
        guard isEnabled || !trigger.obeysTheCarSetting else { return .declined(.turnedOff) }

        let usable = snapshots.filter(\.isUsable).sorted { $0.updatedAt > $1.updatedAt }

        // **Loaded first.** See `ResumeTarget`.
        let target: ResumeTarget
        // The queue the target came from, when it is known.
        let source: PlaybackSnapshot?
        if let loaded {
            target = .loaded(loaded)
            // Its age is the age of the queue it came from, when that queue is
            // still the one on disk. A process can stay alive for days with
            // something cued, so "it is loaded" is not on its own evidence of
            // recency.
            source = usable.first(where: { $0.current?.id == loaded })
        } else if let newest = usable.first {
            target = .saved(newest)
            source = newest
        } else {
            return .declined(.nothingToResume)
        }
        let updatedAt = source?.updatedAt

        if trigger.isExplicit {
            // A button over a finished book that ends its queue: to play it is
            // to start it over. Never cued, because a cued book is one more
            // press from the same thing, and a car that sends "play" once on
            // connecting often sends it twice. With something after it in the
            // queue, as before: Next is one press away.
            if !trigger.startsOverWhatIsFinished,
               let id = target.id, id.kind.resumesPosition, finishedIDs.contains(id),
               !(source?.hasEntryAfterCurrent ?? false) {
                // **In its place, the newest book or podcast part way
                // through** (the developer's decision, 2026-12-26). Declining
                // is right about the book and loses the car: an app sent Play
                // that is not sounding five seconds later is taken off iOS's
                // now-playing stack, and the next press starts whatever was
                // underneath, which on the developer's drive was Apple Music
                // (§3.107). Never music: it has no place to be part way
                // through, and an album over a finished book is §3.56.
                let inItsPlace = (usable + partHeard.filter(\.isUsable))
                    .filter { other in
                        guard let other = other.current?.id else { return false }
                        return other != id && other.kind.resumesPosition && !finishedIDs.contains(other)
                    }
                    .max { $0.updatedAt < $1.updatedAt }
                if let inItsPlace { return .play(.saved(inItsPlace)) }
                return .declined(.finished)
            }
            // Asked for. Nothing below applies: not the age, not what another
            // app is doing, and for words, not whether it is finished.
            return .play(target)
        }

        guard trigger.mayStartPlayback else { return .cue(target) }
        // **A car carries on once** (the developer's decision, 2026-12-26).
        // Every return to the app on the car's screen is its scene
        // connecting, which is this trigger again, and it started what the
        // driver had paused half a minute before. After the car's first
        // answer, and after the listener has played or paused anything in
        // that car, it is shown what is there and starts nothing (§3.107).
        if trigger == .carConnected, carHasHadItsResume { return .cue(target) }
        // Somebody else's audio is somebody else's. Cue, so the driver can see
        // what is there and take it with one press, and make no sound.
        guard !isOtherAudioPlaying else { return .cue(target) }
        // Finished, so there is something worth showing and nothing worth
        // starting. Cueing leaves the next track one press away.
        if let id = target.id, finishedIDs.contains(id) { return .cue(target) }

        if let maximumAge = trigger.maximumAge, let updatedAt {
            // A snapshot from the future is a clock that has moved, not a recent
            // listen. `timeIntervalSince` goes negative, which passes.
            guard now.timeIntervalSince(updatedAt) <= maximumAge else { return .cue(target) }
        }

        return .play(target)
    }

    /// Books and episodes part way through that the phone can play by itself
    /// and that have no saved queue, each as a queue of one, newest first.
    ///
    /// For `decide(partHeard:)`. There is one saved queue for each kind, so a
    /// second book is never among them, and a finished book's place would
    /// otherwise be taken by the one podcast queue or by nothing.
    ///
    /// - Parameter entry: describes something the phone holds the audio of,
    ///   and answers `nil` for anything else. **Only what is downloaded**:
    ///   this is for a press that has five seconds to make a sound, often in
    ///   a process with no window and no server yet, and a book that has to be
    ///   streamed can promise neither its name nor its first second.
    public static func partHeardOnDevice(
        progress: some Sequence<LocalProgress>,
        saved: [PlaybackSnapshot],
        entry: (MediaID) -> MediaEntry?
    ) -> [PlaybackSnapshot] {
        let queued = Set(saved.compactMap { $0.current?.id })
        return progress
            .filter {
                // The same three questions Home's Continue listening asks.
                $0.id.kind.resumesPosition && !$0.isFinished && $0.position > HomeStore.startedThreshold
                    && !queued.contains($0.id)
            }
            .sorted { $0.updatedAt > $1.updatedAt }
            .compactMap { place in
                entry(place.id).map {
                    PlaybackSnapshot(entries: [$0], index: 0, itemTime: place.position, updatedAt: place.updatedAt)
                }
            }
    }
}
