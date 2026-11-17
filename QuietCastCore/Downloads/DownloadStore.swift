import Foundation

/// Durable storage for download manifests and the files they describe.
///
/// Manifests are real local state, not a cache: losing one orphans the audio it
/// points at, so unlike `LibraryCache` this is written to Application Support
/// and excluded from backup — the files are large and re-downloadable, but the
/// record of what exists must survive.
public actor DownloadStore {

    private static let formatVersion = 1

    private struct Snapshot: Codable {
        var version: Int
        var manifests: [String: DownloadManifest]
    }

    private var snapshot: Snapshot
    private let rootDirectory: URL
    private let manifestURL: URL
    /// Folders can only be stranded by a *previous* launch, so the scan for them
    /// runs once rather than on every reconcile.
    private var hasAdoptedStrandedFolders = false
    /// The record was there at launch and could not be read yet
    /// (`StoreFile.Contents.locked`). Nothing is written until it has been.
    private var isLocked = false

    /// Reads the record a locked launch could not, keeping anything recorded
    /// since. Returns whether the store may now be written.
    private func unlockIfPossible() -> Bool {
        guard isLocked else { return true }
        switch StoreFile.read(manifestURL) {
        case .locked:
            return false
        case .missing:
            isLocked = false
        case let .data(data):
            isLocked = false
            guard var loaded = try? JSONDecoder().decode(Snapshot.self, from: data),
                  loaded.version == Self.formatVersion
            else {
                StoreFile.setAside(manifestURL, because: "is not a download list this version can read")
                return true
            }
            for (key, manifest) in snapshot.manifests { loaded.manifests[key] = manifest }
            snapshot = loaded
            ServerLog.library.info("Read the download list that was locked at launch")
        }
        return true
    }

    public init(rootDirectory: URL? = nil) {
        let base = rootDirectory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.rootDirectory = base.appending(path: "QuietCastDownloads", directoryHint: .isDirectory)
        manifestURL = self.rootDirectory.appending(path: "manifests.json")

        try? FileManager.default.createDirectory(at: self.rootDirectory, withIntermediateDirectories: true)
        Self.excludeFromBackup(self.rootDirectory)
        Self.protectFile(self.rootDirectory)

        // A file that is there and cannot be used is moved aside rather than
        // written over (CC9): it is every download record there is.
        var decoded: Snapshot?
        let contents = StoreFile.read(manifestURL)
        if case .locked = contents { isLocked = true }
        if case let .data(data) = contents {
            decoded = (try? JSONDecoder().decode(Snapshot.self, from: data)).flatMap {
                $0.version == Self.formatVersion ? $0 : nil
            }
            if decoded == nil {
                StoreFile.setAside(manifestURL, because: "is not a download list this version can read")
            }
        }
        if var loaded = decoded {
            // **Every cover URL an older build saved here carries the server's
            // credential**: 77 of 77 on the developer's simulator (§3.73). The
            // encoder no longer writes one, but this file is only rewritten when
            // a download changes, so a listener whose downloads are all finished
            // would keep it for good. Cleaned once, here, on the way in.
            let signed = loaded.manifests.filter { $0.value.artworkURL.map(CredentialRedaction.carriesCredentials) == true }
            for (key, var manifest) in signed {
                manifest.artworkURL = manifest.artworkURL.map(CredentialRedaction.redacting)
                loaded.manifests[key] = manifest
            }
            snapshot = loaded
            if !signed.isEmpty {
                Self.write(loaded, to: manifestURL)
                ServerLog.library.info(
                    "Took the credential out of \(signed.count, privacy: .public) saved cover URL(s)"
                )
            }
        } else {
            snapshot = Snapshot(version: Self.formatVersion, manifests: [:])
        }
    }

    // MARK: - Reading

    public func manifest(for id: MediaID) -> DownloadManifest? {
        snapshot.manifests[id.description].map(stamped)
    }

    public func all() -> [DownloadManifest] {
        snapshot.manifests.values.sorted { $0.pinnedAt > $1.pinnedAt }.map(stamped)
    }

    /// Fills in `DownloadManifest.directory`, which is the only thing a
    /// manifest cannot know about itself.
    ///
    /// **On the way out, not on the way in.** The root is an app-container
    /// path and moves on every update, so it must never be persisted; the
    /// alternative — handing every screen a store to ask — is what
    /// `DownloadGrouping` and `OfflineLibrary`, both pure functions over
    /// `[DownloadManifest]`, cannot do.
    private nonisolated func stamped(_ manifest: DownloadManifest) -> DownloadManifest {
        var stamped = manifest
        stamped.directory = directory(for: manifest.id)
        return stamped
    }

    /// Where one item's audio lives. One directory per item keeps deletion a
    /// single operation and makes an orphaned folder obvious.
    public nonisolated func directory(for id: MediaID) -> URL {
        rootDirectory.appending(path: Self.folderName(for: id), directoryHint: .isDirectory)
    }

    public func totalBytesOnDisk() -> Int64 {
        snapshot.manifests.values.reduce(0) { $0 + $1.downloadedBytes }
    }

    // MARK: - Writing

    public func save(_ manifest: DownloadManifest) {
        snapshot.manifests[manifest.id.description] = manifest
        persist()
    }

    /// Writes several manifests, persisting **once**.
    ///
    /// `persist()` encodes every manifest there is and writes it atomically, so
    /// saving a 40-track album one at a time rewrote the whole store forty
    /// times — the same lesson as the batched `remove(_:)` below and the
    /// progress-tick write in §3.40: persist state *transitions*, and a batch
    /// is one transition.
    public func save(_ manifests: [DownloadManifest]) {
        guard !manifests.isEmpty else { return }
        for manifest in manifests {
            snapshot.manifests[manifest.id.description] = manifest
        }
        persist()
    }

    /// Writes manifests prepared for a download that was asked for again,
    /// keeping what the stored copy learned since they were read.
    ///
    /// `DownloadManager.queue` reads each existing manifest, awaits a cover
    /// lookup and the rest of the batch, then saves (CC8). A part that
    /// finished in that window, a Keep, a cover file or chapters captured
    /// meanwhile are the store's newer facts, and a re-download must not
    /// take any of them back. Everything the request is there to refresh
    /// (titles, quality, the group, pending parts) comes from `manifests`.
    public func saveQueued(_ manifests: [DownloadManifest]) {
        guard !manifests.isEmpty else { return }
        for var manifest in manifests {
            let key = manifest.id.description
            if let stored = snapshot.manifests[key] {
                for position in manifest.parts.indices {
                    let index = manifest.parts[position].index
                    if let part = stored.parts.first(where: { $0.index == index }),
                       part.state.isCompleted {
                        manifest.parts[position] = part
                    }
                }
                manifest.isKept = stored.isKept
                if manifest.artworkFileName == nil { manifest.artworkFileName = stored.artworkFileName }
                if manifest.chapters.isEmpty { manifest.chapters = stored.chapters }
                if manifest.completedAt == nil { manifest.completedAt = stored.completedAt }
            }
            snapshot.manifests[key] = manifest
        }
        persist()
    }

    /// Replaces a download whose files no longer match the item on the
    /// server: its audio and resume records are deleted, and `fresh` is
    /// stored in its place. The cover and the marker stay. See
    /// `DownloadManifest.matches`.
    public func replaceChanged(_ fresh: DownloadManifest) {
        let folder = directory(for: fresh.id)
        if let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) {
            for name in names where name != Self.markerFileName && name != Self.artworkFileName {
                try? FileManager.default.removeItem(at: folder.appending(path: name))
            }
        }
        snapshot.manifests[fresh.id.description] = fresh
        persist()
    }

    /// Changes some fields of the manifest **as it is stored now**, and
    /// persists only if `change` says it changed anything.
    ///
    /// The alternative, reading a manifest, awaiting something, then handing
    /// the whole value back to `save`, writes every field as it was at the
    /// read (pre-submission hardening CC8). `retry` held one across a server
    /// round trip, and `repairPodcastMetadata` across a browse: a part that
    /// completed in the window went back to pending and was fetched again,
    /// and a Keep set meanwhile was undone. A closure applied inside the
    /// actor has no window. It is synchronous on purpose: it cannot await.
    ///
    /// - Returns: whether a stored manifest was changed.
    @discardableResult
    public func update(
        _ id: MediaID,
        _ change: @Sendable (inout DownloadManifest) -> Bool
    ) -> Bool {
        guard var manifest = snapshot.manifests[id.description] else { return false }
        guard change(&manifest) else { return false }
        snapshot.manifests[id.description] = manifest
        persist()
        return true
    }

    /// Records a part's outcome and returns the updated manifest.
    @discardableResult
    public func updatePart(
        _ index: Int,
        of id: MediaID,
        state: DownloadPart.State,
        downloadedBytes: Int64? = nil,
        expectedBytes: Int64? = nil,
        retriesLater: Bool = false,
        now: Date = Date()
    ) -> DownloadManifest? {
        guard var manifest = snapshot.manifests[id.description],
              let position = manifest.parts.firstIndex(where: { $0.index == index })
        else { return nil }

        // **Whether this is a progress tick or a real change**, decided before
        // the state is overwritten. See below.
        let wasDownloading: Bool
        if case .downloading = manifest.parts[position].state { wasDownloading = true }
        else { wasDownloading = false }
        let isDownloading: Bool
        if case .downloading = state { isDownloading = true } else { isDownloading = false }

        manifest.parts[position].state = state
        // Only a failure can be one to come back to; any other state clears it.
        manifest.parts[position].retriesLater = state.isFailed && retriesLater
        if let downloadedBytes { manifest.parts[position].downloadedBytes = downloadedBytes }
        if let expectedBytes { manifest.parts[position].expectedBytes = expectedBytes }

        if case .completed = manifest.state, manifest.completedAt == nil {
            manifest.completedAt = now
        }

        snapshot.manifests[id.description] = manifest

        // **A progress tick is not worth a disk write.** `persist()` encodes
        // *every* manifest and writes it atomically — a temp file plus a
        // rename — and `didWriteData` fires many times a second, per transfer.
        // So a download turned this actor into a continuous writer, and
        // everything else that needs it queued behind that: deleting a
        // different, already-downloaded episode mid-download was reported as
        // simply refusing to happen. A real log made it four times worse again,
        // with four duplicate tasks fetching one 106MB file at once.
        //
        // Only the *transition* into `.downloading` is written, which is what a
        // relaunch actually needs — `adoptRunningTasks` re-attaches to the live
        // transfer and the byte count catches up from the session itself. The
        // counter is still updated in memory on every tick, so the screen moves
        // exactly as before.
        guard wasDownloading, isDownloading else {
            persist()
            return stamped(manifest)
        }
        return stamped(manifest)
    }

    /// Counts one attempt at starting a part, and returns the new total.
    @discardableResult
    public func recordAttempt(forPart index: Int, of id: MediaID) -> Int {
        guard var manifest = snapshot.manifests[id.description],
              let position = manifest.parts.firstIndex(where: { $0.index == index })
        else { return 0 }

        manifest.parts[position].attemptCount += 1
        snapshot.manifests[id.description] = manifest
        persist()
        return manifest.parts[position].attemptCount
    }

    public func attemptCount(forPart index: Int, of id: MediaID) -> Int {
        snapshot.manifests[id.description]?
            .parts.first { $0.index == index }?
            .attemptCount ?? 0
    }

    /// Gives one part its full budget again, because its last transfer fetched
    /// something. See `DownloadManager.recordFailure`.
    public func resetAttempts(forPart index: Int, of id: MediaID) {
        guard var manifest = snapshot.manifests[id.description],
              let position = manifest.parts.firstIndex(where: { $0.index == index }),
              manifest.parts[position].attemptCount != 0
        else { return }
        manifest.parts[position].attemptCount = 0
        snapshot.manifests[id.description] = manifest
        persist()
    }

    /// Puts every part that failed for the connection's sake back in line,
    /// with its attempts given back. Returns how many there were.
    public func reviveInterruptedParts() -> Int {
        var revived = 0
        for (key, var manifest) in snapshot.manifests {
            var changed = false
            for position in manifest.parts.indices where manifest.parts[position].retriesLater {
                manifest.parts[position].retriesLater = false
                manifest.parts[position].state = .pending
                manifest.parts[position].attemptCount = 0
                changed = true
                revived += 1
            }
            if changed { snapshot.manifests[key] = manifest }
        }
        if revived > 0 { persist() }
        return revived
    }

    /// Gives every part its full budget again, for when the user asks directly.
    public func resetAttempts(of id: MediaID) {
        guard var manifest = snapshot.manifests[id.description] else { return }
        for position in manifest.parts.indices {
            manifest.parts[position].attemptCount = 0
        }
        snapshot.manifests[id.description] = manifest
        persist()
    }

    /// Protects a download from eviction, or stops protecting it.
    public func setKept(_ isKept: Bool, for id: MediaID) {
        setKept(isKept, for: [id])
    }

    /// One write for the whole selection — see `save(_ manifests:)`.
    public func setKept(_ isKept: Bool, for ids: [MediaID]) {
        var changed = false
        for id in ids {
            guard var manifest = snapshot.manifests[id.description] else { continue }
            guard manifest.isKept != isKept else { continue }
            manifest.isKept = isKept
            snapshot.manifests[id.description] = manifest
            changed = true
        }
        guard changed else { return }
        persist()
    }

    // MARK: - Resume data

    /// Keeps what the system handed back when a transfer broke.
    ///
    /// Stored beside the audio rather than in the manifest: it is opaque binary
    /// of unbounded size, and the manifest file is read and rewritten on every
    /// progress update.
    public func saveResumeData(_ data: Data, forPart index: Int, of id: MediaID) {
        try? prepareDirectory(for: id)
        try? data.write(to: resumeDataURL(forPart: index, of: id), options: .atomic)
    }

    public func resumeData(forPart index: Int, of id: MediaID) -> Data? {
        try? Data(contentsOf: resumeDataURL(forPart: index, of: id))
    }

    /// Resume data is consumed by the task that uses it; keeping a stale copy
    /// would mean resuming from a position the file no longer has.
    public func clearResumeData(forPart index: Int, of id: MediaID) {
        try? FileManager.default.removeItem(at: resumeDataURL(forPart: index, of: id))
    }

    /// Deletes every part's resume data for one server's downloads.
    ///
    /// **Resume data is a signed request.** It is the system's own record of
    /// a transfer, original `URLRequest` included, and that request carries
    /// the server's credential in its URL: a Navidrome salted token and its
    /// salt, or an Audiobookshelf token that does not expire. It cannot be
    /// left out, because a resumed transfer needs it, but it must not outlive
    /// the sign-in it belongs to. Removing a server says "QuietCast forgets
    /// the address and sign-in", and until now this was the one copy of the
    /// sign-in it kept. The audio, and the record of it, stay: they are the
    /// listener's.
    public func discardResumeData(forServer serverID: UUID) {
        let ids = snapshot.manifests.values.map(\.id).filter { $0.serverID == serverID }
        var discarded = 0
        for id in ids {
            let folder = directory(for: id)
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
            else { continue }
            for name in names where name.hasSuffix(".resume") {
                if (try? FileManager.default.removeItem(at: folder.appending(path: name))) != nil {
                    discarded += 1
                }
            }
        }
        if discarded > 0 {
            ServerLog.library.info("Discarded \(discarded, privacy: .public) signed resume record(s) with their server")
        }
    }

    private nonisolated func resumeDataURL(forPart index: Int, of id: MediaID) -> URL {
        directory(for: id).appending(path: "part-\(index).resume")
    }

    /// Removes a download and everything it wrote.
    public func remove(_ id: MediaID) {
        remove([id])
    }

    /// Deletes several downloads, writing the record back **once**.
    ///
    /// Not a loop over `remove(_:)`: that persists on every call, and
    /// `persist()` writes *every* manifest there is — so deleting a 40-track
    /// album one id at a time rewrote the whole store forty times, on the actor
    /// that everything else needing a download queues behind. Same lesson as
    /// the progress-tick write in §3.40: persist state transitions, and a batch
    /// is one transition.
    public func remove(_ ids: [MediaID]) {
        guard !ids.isEmpty else { return }
        for id in ids {
            snapshot.manifests.removeValue(forKey: id.description)
            try? FileManager.default.removeItem(at: directory(for: id))
        }
        persist()
    }

    public func removeAll() {
        for id in snapshot.manifests.keys.compactMap(MediaID.init) {
            try? FileManager.default.removeItem(at: directory(for: id))
        }
        snapshot.manifests = [:]
        persist()
    }

    /// Re-files downloads whose server identity no longer exists.
    ///
    /// `MediaID` begins with the server's local `UUID`, and `ServerStore.test`
    /// used to mint a fresh one on every sign-in — so signing in again gave
    /// every track on that server a new identity while the manifests kept the
    /// old one. Nothing crashed and nothing was lost: the Downloads tab reads
    /// manifests directly and went on listing every album, the files stayed on
    /// disk, and `DownloadManager.localise` simply never found a match for the
    /// id Library now hands it. So a fully downloaded album streamed, said
    /// "Streaming from …" in the player, and offered its tracks for download
    /// again. That is the report this exists for.
    ///
    /// `ServerStore` no longer changes the id, which fixes it going forward.
    /// This is the other half: a device already in that state has to be put
    /// back, or the fix reads as "your 4.6GB is still ignored, but new
    /// downloads will be fine".
    ///
    /// **A `serverID` naming no saved descriptor is orphaned by construction.**
    /// These ids are minted by this app and never leave it, so one that matches
    /// nothing in `UserDefaults` cannot be reached again by any route — there
    /// is no id to sign back in as. Re-filing it under the server that now
    /// serves that kind is therefore a recovery, not a guess.
    ///
    /// Two guards, because the failure it protects against is playing the wrong
    /// audio:
    ///
    /// - Only when the kind has exactly one server, decided by the caller. Two
    ///   candidates is a coin toss and worth nothing.
    /// - Never over an identity a live manifest already holds. If the listener
    ///   re-downloaded the track after the orphaning, that copy is the one the
    ///   app has been maintaining; the orphan is left alone and shows up in
    ///   `orphanedBytes` for them to reclaim.
    ///
    /// A remote id that the replacement server does not actually have — a
    /// listener who moved to a genuinely different Navidrome — costs nothing:
    /// the manifest plays from disk through the Downloads tab exactly as it
    /// does now, and no library entry will ever match it, because library
    /// entries carry real ids.
    ///
    /// - Parameters:
    ///   - knownServerIDs: every descriptor id still saved.
    ///   - currentByKind: the sole server for each kind, where there is one.
    /// - Returns: how many manifests were re-filed.
    @discardableResult
    public func adoptOrphanedServerIdentities(
        knownServerIDs: Set<UUID>,
        currentByKind: [MediaKind: UUID]
    ) -> Int {
        guard !currentByKind.isEmpty else { return 0 }

        var adopted = 0
        // Over a copy of the pairs: the loop rewrites the dictionary it is
        // walking.
        for (key, manifest) in Array(snapshot.manifests) {
            let old = manifest.id
            guard !knownServerIDs.contains(old.serverID),
                  let replacement = currentByKind[old.kind],
                  replacement != old.serverID
            else { continue }

            let adoptedID = MediaID(
                serverID: replacement,
                kind: old.kind,
                remoteID: old.remoteID,
                subID: old.subID
            )
            guard snapshot.manifests[adoptedID.description] == nil else { continue }

            // **The audio moves first.** `directory(for:)` hashes the whole id,
            // so re-filing the manifest renames its folder too — and a manifest
            // re-keyed onto a folder that was never moved is strictly worse
            // than an orphaned one: `reconcile` would find every file missing,
            // blank the parts back to pending, and the watchdog would fetch all
            // 4.6GB again over the copy already sitting there.
            let from = directory(for: old)
            let to = directory(for: adoptedID)
            if FileManager.default.fileExists(atPath: from.path) {
                do {
                    try FileManager.default.moveItem(at: from, to: to)
                } catch {
                    ServerLog.library.error(
                        """
                        Could not re-file a download's folder: \
                        \(LogSafe.describe(error), privacy: .public)
                        """
                    )
                    continue
                }
                // Or `adoptFoldersFromEarlierLaunches` would later read a marker
                // naming an id nothing holds and refuse to match the folder to
                // the manifest that now owns it.
                writeMarker(adoptedID, in: to)
            }

            var refiled = manifest
            refiled.id = adoptedID
            snapshot.manifests.removeValue(forKey: key)
            snapshot.manifests[adoptedID.description] = refiled
            adopted += 1
        }

        if adopted > 0 {
            ServerLog.library.info(
                "Re-filed \(adopted, privacy: .public) download(s) onto their server's current identity"
            )
            persist()
        }
        return adopted
    }

    /// Reconciles the record against what is actually on disk.
    ///
    /// Files can vanish without the app's knowledge — a restore from backup, a
    /// storage sweep by iOS. A manifest claiming a file that is gone would let
    /// the player try to open nothing, so the part is marked pending again.
    public func reconcile() {
        // Before anything is judged missing: a list not read yet is not empty.
        guard unlockIfPossible() else { return }
        var changed = false

        adoptFoldersFromEarlierLaunches()

        for (key, var manifest) in snapshot.manifests {
            // **Per manifest, not the outer flag.** `if changed` below used to
            // read the run-wide flag, so once any one manifest was rewritten
            // every manifest after it in the iteration was written back too.
            // Harmless as it stands — the value written is the unmodified copy
            // it was read from — but it is not what the line says, and it is
            // one edit away from writing a stale copy over a fresh one.
            var manifestChanged = false
            let folder = directory(for: manifest.id)
            for position in manifest.parts.indices where manifest.parts[position].state.isCompleted {
                let file = folder.appending(path: manifest.parts[position].fileName)
                // A file still carrying the placeholder extension downloaded
                // before the container type was recorded, and will not play.
                // Fetching it again is the only way to learn its real type.
                let isUnplayable = manifest.parts[position].fileName
                    .hasSuffix(DownloadManifest.placeholderExtension)
                    || manifest.parts[position].fileName.hasSuffix(".audio")

                if isUnplayable || !FileManager.default.fileExists(atPath: file.path) {
                    manifest.parts[position].state = .pending
                    manifest.parts[position].downloadedBytes = 0
                    manifest.completedAt = nil
                    manifestChanged = true
                    changed = true
                }
            }
            // A cover that has gone — purged with the container, or never
            // written — must stop being claimed, or `repairMissingArtwork`
            // has nothing to notice and the item draws a blank for ever.
            if manifest.artworkFileName != nil,
               !FileManager.default.fileExists(atPath: artworkURL(for: manifest.id).path) {
                manifest.artworkFileName = nil
                manifestChanged = true
                changed = true
            }
            if manifestChanged { snapshot.manifests[key] = manifest }
        }

        if changed {
            ServerLog.library.info("Reconciled downloads against disk")
            persist()
        }
    }

    /// Recovers audio written under a folder name from a previous launch.
    ///
    /// Folder names used to end in a per-process hash, so every launch addressed
    /// a different directory and left the last one stranded. The prefix was
    /// always derived from the media ID, so a stranded folder can be recognised
    /// and moved to the name this launch will look under — which turns a
    /// re-download of everything into nothing at all.
    ///
    /// Only an unambiguous match is taken. Two ids whose prefixes collide — the
    /// truncation can cut into a podcast episode's own id — would otherwise mean
    /// adopting one episode's audio under another episode's name, and playing
    /// the wrong file is worse than fetching the right one again.
    private func adoptFoldersFromEarlierLaunches() {
        // Once per launch. Nothing can become stranded while the app is running,
        // and `reconcile` is called after every completed part — the scan and
        // its logging were repeating on each one.
        guard !hasAdoptedStrandedFolders else { return }
        hasAdoptedStrandedFolders = true

        for manifest in snapshot.manifests.values {
            let wanted = directory(for: manifest.id)
            guard !FileManager.default.fileExists(atPath: wanted.path) else { continue }

            let candidates = strandedFolders().filter {
                $0.lastPathComponent.hasPrefix(Self.folderPrefix(for: manifest.id) + "_")
            }
            guard let stranded = choose(from: candidates, for: manifest) else {
                if candidates.count > 1 {
                    ServerLog.library.info(
                        "\(candidates.count, privacy: .public) folders could be \(manifest.title, privacy: .private); none identifiable, downloading again"
                    )
                }
                continue
            }

            do {
                try FileManager.default.moveItem(at: stranded, to: wanted)
                writeMarker(manifest.id, in: wanted)
                // **`.private`, not `.public`.** `manifest.title` is the name of
                // a book, episode or track the listener has downloaded — user
                // content, and the one thing in this file's logging that is.
                // The §5.4 security pass recorded that every `.public` in the
                // tree was "a count, an enum raw value, an error shape or a
                // constant"; this line made that untrue, and a device log or
                // sysdiagnose would have carried a list of what someone had
                // been listening to. The recovery itself is what the line is
                // for, and it still says that.
                ServerLog.library.info(
                    "Recovered download folder for \(manifest.title, privacy: .private)"
                )
            } catch {
                ServerLog.library.error(
                    "Could not recover \(stranded.lastPathComponent, privacy: .public): \(LogSafe.describe(error), privacy: .public)"
                )
            }
        }
    }

    /// Picks the folder that belongs to a manifest, or nothing.
    ///
    /// Three ways to be sure, in descending order of confidence. Guessing is not
    /// one of them: adopting the wrong folder means an episode that plays
    /// somebody else's audio, which is worse than downloading it again.
    private func choose(from candidates: [URL], for manifest: DownloadManifest) -> URL? {
        // 1. It says whose it is. Written since this bug was found, so only
        //    folders from a build before it lack one.
        if let marked = candidates.first(where: { markedOwner(of: $0) == manifest.id }) {
            return marked
        }
        // A marker naming somebody else is a definite no, whatever else matches.
        let unclaimed = candidates.filter { markedOwner(of: $0) == nil }

        // 2. Only one thing it can be.
        if unclaimed.count == 1 { return unclaimed.first }

        // 3. Its contents are the right size. `expectedBytes` is the server's
        //    own content length from when this downloaded, so an exact match
        //    across a 50MB file is not a coincidence — but it only counts if
        //    exactly one candidate has it.
        let expected = manifest.parts.compactMap(\.expectedBytes).saturatingTotal
        guard expected > 0 else { return nil }
        let matching = unclaimed.filter { bytes(in: $0) == expected }
        return matching.count == 1 ? matching.first : nil
    }

    /// Folders under the root that no manifest addresses.
    private func strandedFolders() -> [URL] {
        guard let existing = try? FileManager.default.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey]
        ) else { return [] }

        let owned = Set(snapshot.manifests.values.map { Self.folderName(for: $0.id) })
        return existing.filter { url in
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                return false
            }
            return !owned.contains(url.lastPathComponent)
        }
    }

    /// Audio on disk that nothing can play, left by the unstable folder naming.
    ///
    /// Reported rather than deleted on sight: it is the user's audio and their
    /// storage, and the only honest thing an app can do with data it can no
    /// longer identify is say how much of it there is.
    public func orphanedBytes() -> Int64 {
        strandedFolders().reduce(0) { $0 + bytes(in: $1) }
    }

    /// Deletes everything `orphanedBytes` counted. Returns what was freed.
    @discardableResult
    public func reclaimOrphanedFolders() -> Int64 {
        var freed: Int64 = 0
        for folder in strandedFolders() {
            let size = bytes(in: folder)
            do {
                try FileManager.default.removeItem(at: folder)
                freed += size
            } catch {
                ServerLog.library.error(
                    "Could not remove \(folder.lastPathComponent, privacy: .public): \(LogSafe.describe(error), privacy: .public)"
                )
            }
        }
        if freed > 0 {
            ServerLog.library.info("Reclaimed \(freed, privacy: .public) bytes of unidentifiable downloads")
        }
        return freed
    }

    private nonisolated func bytes(in folder: URL) -> Int64 {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else { return 0 }
        return files.reduce(0) { total, file in
            // Only audio counts. The marker and any saved resume data are
            // bookkeeping, and counting them would put the size matching in
            // `choose(from:for:)` off by exactly their length.
            guard file.lastPathComponent != Self.markerFileName,
                  file.lastPathComponent != Self.artworkFileName,
                  file.pathExtension != "resume"
            else { return total }
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return total + Int64(size)
        }
    }

    // MARK: - Files

    public nonisolated func fileURL(for id: MediaID, part: DownloadPart) -> URL {
        directory(for: id).appending(path: part.fileName)
    }

    /// Where a downloaded cover goes: beside the audio it belongs to, so
    /// deleting the download deletes its cover in the same operation.
    ///
    /// Dot-prefixed and extension-less like the marker. Nothing infers a
    /// format from this name — every reader of it (`CGImageSourceCreateWithData`,
    /// `UIImage(data:)`) sniffs the bytes — unlike an *audio* file, whose
    /// extension AVFoundation genuinely does need.
    public nonisolated func artworkURL(for id: MediaID) -> URL {
        directory(for: id).appending(path: Self.artworkFileName)
    }

    /// Writes a cover beside the audio and returns the name to record on the
    /// manifest. The directory is created if the download has not made it yet.
    @discardableResult
    public func saveArtwork(_ data: Data, for id: MediaID) throws -> String {
        try prepareDirectory(for: id)
        let destination = artworkURL(for: id)
        try data.write(to: destination, options: [.atomic])
        Self.protectFile(destination)
        return Self.artworkFileName
    }

    public func prepareDirectory(for id: MediaID) throws {
        let folder = directory(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        writeMarker(id, in: folder)
    }

    /// Names the folder's owner from inside it.
    ///
    /// The folder name alone cannot do this. It is truncated to keep paths sane,
    /// and for a podcast episode the truncation lands before the episode's own
    /// id — so every episode of one show produces the same name. Six stranded
    /// folders on a real device were indistinguishable for exactly that reason.
    /// A file inside is not truncated and does not depend on the naming scheme
    /// of the launch that wrote it.
    private func writeMarker(_ id: MediaID, in folder: URL) {
        let marker = folder.appending(path: Self.markerFileName)
        try? Data(id.description.utf8).write(to: marker, options: .atomic)
    }

    private nonisolated func markedOwner(of folder: URL) -> MediaID? {
        guard let data = try? Data(contentsOf: folder.appending(path: Self.markerFileName)),
              let text = String(data: data, encoding: .utf8)
        else { return nil }
        return MediaID(text)
    }

    static let markerFileName = ".quietcast-item"
    /// See `artworkURL(for:)`. Bookkeeping, like the marker: excluded from
    /// `bytes(in:)` so a cover cannot put the size matching off by its length.
    static let artworkFileName = ".quietcast-cover"

    /// Moves a finished temporary file into place, replacing any partial one.
    ///
    /// - Parameter fileExtension: the real container type, from the response.
    ///   Recorded on the part, because AVFoundation reads the extension to
    ///   decide how to decode and refuses a file it cannot classify.
    public func install(
        temporaryFile: URL,
        for id: MediaID,
        part: DownloadPart,
        fileExtension: String?
    ) throws -> (bytes: Int64, fileName: String) {
        try prepareDirectory(for: id)

        let base = (part.fileName as NSString).deletingPathExtension
        let resolved = fileExtension.map { "\(base).\($0)" } ?? part.fileName
        let destination = directory(for: id).appending(path: resolved)

        // Clear any earlier attempt, including one under a different extension.
        try? FileManager.default.removeItem(at: destination)
        try? FileManager.default.removeItem(at: fileURL(for: id, part: part))
        try FileManager.default.moveItem(at: temporaryFile, to: destination)
        Self.protectFile(destination)

        let size = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        return (size, resolved)
    }

    /// Records the name a part was actually written under.
    public func updateFileName(_ fileName: String, forPart index: Int, of id: MediaID) {
        guard var manifest = snapshot.manifests[id.description],
              let position = manifest.parts.firstIndex(where: { $0.index == index })
        else { return }
        manifest.parts[position].fileName = fileName
        snapshot.manifests[id.description] = manifest
        persist()
    }

    private func persist() {
        guard unlockIfPossible() else { return }
        Self.write(snapshot, to: manifestURL)
    }

    private static func write(_ snapshot: Snapshot, to url: URL) {
        do {
            try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
        } catch {
            ServerLog.library.error(
                "Download manifest write failed: \(LogSafe.describe(error), privacy: .public)"
            )
        }
    }

    /// Downloaded audio must not go to iCloud: it is large, and it is already on
    /// a server the user owns.
    private nonisolated static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    /// Encrypts downloaded audio at rest, readable once the device has been
    /// unlocked at least once since boot.
    ///
    /// The same answer as the keychain's `kSecAttrAccessibleAfterFirstUnlock…`,
    /// for the same reason: playback and downloads both run with the screen
    /// locked, so `.complete` would stop a book mid-chapter when the phone
    /// locked in a pocket. Set explicitly rather than left to the container
    /// default, because a file arriving from a `URLSession` download is moved
    /// into place from a temporary location and carries that location's class
    /// with it.
    nonisolated static func protectFile(_ url: URL) {
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path(percentEncoded: false)
        )
    }

    /// Media IDs contain characters that are not safe in a path, so the folder
    /// name is derived rather than used directly.
    ///
    /// The suffix must be `StableHash`, never `hashValue`. This names a
    /// directory holding audio that has to still be there next week: with the
    /// per-process seed, every launch computed a different folder for the same
    /// item, `reconcile` found each completed file "missing" and marked it
    /// pending, and the download sat on "Waiting" for ever while its audio was
    /// stranded in a directory nothing could address any more.
    nonisolated static func folderName(for id: MediaID) -> String {
        "\(folderPrefix(for: id))_\(StableHash.of(id.description))"
    }

    /// The part of a folder name that does not depend on the hash.
    ///
    /// Shared with the folders written before the hash was stable, which is what
    /// makes those recoverable rather than merely deletable.
    nonisolated static func folderPrefix(for id: MediaID) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = String(id.description.unicodeScalars.map {
            allowed.contains($0) ? Character($0) : "_"
        })
        return String(cleaned.prefix(80))
    }
}
