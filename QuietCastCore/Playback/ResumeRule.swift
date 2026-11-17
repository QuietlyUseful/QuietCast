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
    /// The listener asked, out loud or with a button: Siri's "play", a
    /// Shortcut, the steering wheel. The only trigger that overrules everything
    /// below.
    case listenerAsked

    /// Whether the "Carry on in the car" setting applies.
    ///
    /// It is about cars, so it governs the two car signals and nothing else.
    /// Cueing at app open predates it and makes no sound; an explicit request
    /// is an explicit request.
    public var obeysTheCarSetting: Bool {
        switch self {
        case .carConnected, .bluetoothAudio: true
        case .appOpened, .listenerAsked: false
        }
    }

    /// Whether this signal is allowed to make a sound at all.
    public var mayStartPlayback: Bool {
        switch self {
        case .carConnected, .bluetoothAudio, .listenerAsked: true
        case .appOpened: false
        }
    }

    /// A direct instruction from the listener, which beats every rule about
    /// staleness, finished items and what else the phone is doing.
    public var isExplicit: Bool { self == .listenerAsked }

    /// How long ago the listener can have stopped and still have playback start
    /// on its own. `nil` means the age is not a consideration.
    ///
    /// **CarPlay gets a day and a half.** It is unambiguous, and the case it has
    /// to cover is a road trip broken by a night in a hotel — getting back in
    /// the car the next morning should carry on, not sit silent.
    ///
    /// **Bluetooth gets twelve hours.** Long enough for the commute this is
    /// mostly for: listening in on the way to work and having it resume on the
    /// way home. Short enough that plugging headphones in on a Saturday to take
    /// a call does not start an audiobook you had finished with on Thursday. A
    /// false start here is worse than a missed one, because the listener did not
    /// ask for a car in the first place.
    public var maximumAge: TimeInterval? {
        switch self {
        case .carConnected: 36 * 60 * 60
        case .bluetoothAudio: 12 * 60 * 60
        case .appOpened, .listenerAsked: nil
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
        case .bluetoothAudio, .appOpened, .listenerAsked: false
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
        finishedIDs: Set<MediaID>,
        isEnabled: Bool,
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
        let updatedAt: Date?
        if let loaded {
            target = .loaded(loaded)
            // Its age is the age of the queue it came from, when that queue is
            // still the one on disk. A process can stay alive for days with
            // something cued, so "it is loaded" is not on its own evidence of
            // recency.
            updatedAt = usable.first(where: { $0.current?.id == loaded })?.updatedAt
        } else if let newest = usable.first {
            target = .saved(newest)
            updatedAt = newest.updatedAt
        } else {
            return .declined(.nothingToResume)
        }

        // Asked for out loud. Nothing below applies: not the age, not whether it
        // is finished, not what another app is doing.
        if trigger.isExplicit { return .play(target) }

        guard trigger.mayStartPlayback else { return .cue(target) }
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
}
