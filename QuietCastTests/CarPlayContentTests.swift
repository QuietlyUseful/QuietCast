import Foundation
import Testing
@testable import QuietCastCore

private let server = UUID()

private func entry(
    _ title: String,
    role: MediaEntry.Role = .book,
    kind: MediaKind = .audiobook,
    subtitle: String? = nil,
    duration: TimeInterval? = nil,
    remote: String = "1"
) -> MediaEntry {
    MediaEntry(
        id: MediaID(serverID: server, kind: kind, remoteID: remote),
        role: role,
        title: title,
        subtitle: subtitle,
        duration: duration
    )
}

private func progress(
    _ id: MediaID,
    position: TimeInterval,
    duration: TimeInterval,
    isFinished: Bool = false
) -> LocalProgress {
    LocalProgress(
        id: id,
        position: position,
        duration: duration,
        isFinished: isFinished,
        updatedAt: Date()
    )
}

@Suite("Continue listening")
struct ContinueListeningTests {

    @Test("Something barely started still counts as in progress")
    func countsBarelyStartedItems() {
        // Audiobookshelf's own Continue Listening lists anything with a
        // position at all. The threshold here was 30 seconds, so an episode
        // dipped into for twenty showed on the server and was missing in the
        // app — reported from a real library.
        #expect(HomeStore.startedThreshold < 30)

        let dipped: TimeInterval = 20
        #expect(dipped > HomeStore.startedThreshold)
    }

    @Test("A brushed play button does not fill the shelf")
    func ignoresAccidentalTaps() {
        // The threshold still has to exist: an item opened and closed at once
        // is not something anyone is part way through.
        #expect(HomeStore.startedThreshold > 0)
        #expect(TimeInterval(2) < HomeStore.startedThreshold)
    }
}

@Suite("CarPlay content")
struct CarPlayContentTests {

    // MARK: - Text a driver has to read at speed

    @Test("A long title is cut at a word, not mid-word")
    func trimsAtWordBoundary() {
        let title = "The Fellowship of the Ring Being the First Part of The Lord of the Rings"
        let trimmed = CarPlayContent.trimmed(title)

        #expect(trimmed.count <= CarPlayContent.maximumTitleLength)
        #expect(trimmed.hasSuffix("…"))
        // Cut mid-word it would read "...First Par…", which is worse than
        // stopping a word early.
        #expect(!trimmed.dropLast().hasSuffix(" "))
        #expect(title.hasPrefix(String(trimmed.dropLast())))
    }

    @Test("A single unbroken word is still cut to length")
    func trimsWordsWithNoBoundary() {
        // No space to break on: better a hard cut than a row the head unit
        // truncates on its own terms.
        let trimmed = CarPlayContent.trimmed(String(repeating: "a", count: 90))

        #expect(trimmed.count <= CarPlayContent.maximumTitleLength)
        #expect(trimmed.hasSuffix("…"))
    }

    @Test("Short titles are left alone, and whitespace is collapsed")
    func leavesShortTitlesAlone() {
        #expect(CarPlayContent.trimmed("Dune") == "Dune")
        #expect(CarPlayContent.trimmed("  Dune\n  Messiah ") == "Dune Messiah")
    }

    @Test("Rows are capped at what a driver may be shown")
    func capsRowCount() {
        let entries = (0..<100).map { entry("Book \($0)", remote: "\($0)") }

        #expect(CarPlayContent.rows(for: entries).count == CarPlayContent.maximumRows)
    }

    // MARK: - What the second line says

    @Test("A part-finished book says how much is left")
    func showsTimeRemaining() {
        let book = entry("Dune", duration: 36_000)
        let subtitle = CarPlayContent.subtitle(
            for: book,
            progress: progress(book.id, position: 3_600, duration: 36_000),
            isDownloaded: false
        )

        // The one thing worth knowing about a book you are returning to.
        // The number, not the sentence: "left" is localised.
        #expect(subtitle?.contains("9h 0m") == true)
    }

    @Test("An unstarted item says how long it is")
    func showsDurationWhenUnstarted() {
        #expect(
            CarPlayContent.subtitle(
                for: entry("Dune", duration: 1_800),
                progress: nil,
                isDownloaded: false
            ) == "30m"
        )
    }

    @Test("A finished item is not described as part-played")
    func ignoresFinishedProgress() {
        let book = entry("Dune", duration: 36_000)
        let subtitle = CarPlayContent.subtitle(
            for: book,
            progress: progress(book.id, position: 35_000, duration: 36_000, isFinished: true),
            isDownloaded: false
        )

        // "16m left" on something finished would send someone back into it.
        #expect(subtitle == "10h 0m")
    }

    @Test("A position of a few seconds is not treated as progress")
    func ignoresTrivialProgress() {
        let book = entry("Dune", duration: 36_000)
        let subtitle = CarPlayContent.subtitle(
            for: book,
            progress: progress(book.id, position: 5, duration: 36_000),
            isDownloaded: false
        )

        #expect(subtitle == "10h 0m")
    }

    @Test("An episode dipped into for twenty seconds says how much is left")
    func usesTheSameStartedThresholdAsHome() {
        let episode = entry("Dune", duration: 36_000)
        let subtitle = CarPlayContent.subtitle(
            for: episode,
            progress: progress(episode.id, position: 20, duration: 36_000),
            isDownloaded: false
        )

        // Home lists this on Continue listening; against a hardcoded 30 the car
        // showed the full duration instead, so the two disagreed about the same
        // episode. Both read `HomeStore.startedThreshold` now.
        //
        // **The remaining time, not the whole sentence.** "left" is localised —
        // German renders this "Noch 9h 59m" — so asserting the English wording
        // asserts the simulator's language. The number is the behaviour: 9h 59m
        // is what is left; 10h 0m is the full duration the unfixed code showed.
        #expect(subtitle?.contains("9h 59m") == true)
        #expect(subtitle?.contains("10h 0m") == false)
    }

    @Test("What plays without signal says so")
    func marksDownloads() {
        let subtitle = CarPlayContent.subtitle(
            for: entry("Dune", duration: 1_800),
            progress: nil,
            isDownloaded: true
        )

        // Duration, separator, marker — with the marker itself looked up, not
        // spelled in English.
        #expect(subtitle == "30m · \(CoreStrings.text("Offline"))")
    }

    @Test("A folder gets its own description rather than a duration")
    func describesNonPlayableEntries() {
        let show = entry("The Rest Is History", role: .podcast, kind: .podcast, subtitle: "Goalhanger", duration: 999)
        let subtitle = CarPlayContent.subtitle(for: show, progress: nil, isDownloaded: false)

        // A podcast show has no meaningful duration of its own — the number on
        // it would be one episode's, or nonsense.
        #expect(subtitle == "Goalhanger")
    }

    @Test("Under a minute left still reads as something to play")
    func neverSaysZeroMinutes() {
        // "0m left" reads as finished, and the row would look broken.
        #expect(CarPlayContent.durationText(20) == "1m")
        #expect(CarPlayContent.durationText(0) == "1m")
    }

    // MARK: - Rows

    @Test("A row knows whether choosing it plays or opens")
    func marksPlayableRows() {
        let rows = CarPlayContent.rows(for: [
            entry("Dune", role: .book),
            entry("The Rest Is History", role: .podcast, kind: .podcast, remote: "2")
        ])

        #expect(rows[0].isPlayable)
        #expect(!rows[1].isPlayable)
    }

    // MARK: - Which tabs appear

    @Test("Only tabs with something behind them are offered")
    func offersReachableTabs() {
        let tabs = CarPlayContent.availableTabs(
            connectedKinds: [.audiobook, .podcast],
            hasResumable: false,
            browsingUnlocked: true
        )

        #expect(tabs == [.books, .podcasts])
    }

    @Test("Resume appears without any server")
    func offersResumeWithNoConnection() {
        // The case that matters: a car park with no signal, or a server that is
        // off. What is on the device is still playable and must be reachable.
        let tabs = CarPlayContent.availableTabs(
            connectedKinds: [],
            hasResumable: true,
            browsingUnlocked: true
        )

        #expect(tabs == [.resume])
    }

    @Test("Resume comes first, because it is how most drives start")
    func ordersResumeFirst() {
        let tabs = CarPlayContent.availableTabs(
            connectedKinds: [.music, .audiobook, .podcast],
            hasResumable: true,
            browsingUnlocked: true
        )

        #expect(tabs.first == .resume)
        // CarPlay gives five slots and no more.
        #expect(tabs.count <= 5)
    }

    /// Downloads is not a tab.
    ///
    /// It was, and it duplicated the "Downloaded" category every browse tab
    /// already opens on — which is scoped to the kind the driver is looking at,
    /// and read fresh when it is pushed rather than built once on connection.
    /// The tab was the worse copy of the two: a podcast downloaded mid-drive
    /// left it still reading "No downloads on this device".
    @Test("Downloads is never a tab, however much room there is")
    func downloadsIsNotATab() {
        for limit in 2...5 {
            let tabs = CarPlayContent.availableTabs(
                connectedKinds: [.music, .audiobook, .podcast],
                hasResumable: true,
                browsingUnlocked: true,
                limit: limit
            )
            #expect(!tabs.contains(.downloads), "limit \(limit) offered a Downloads tab")
        }

        // Including when there would otherwise be nothing at all.
        #expect(
            CarPlayContent.availableTabs(connectedKinds: [], hasResumable: false, browsingUnlocked: true).isEmpty
        )
    }

    /// A real head unit reports four slots. Without the Downloads tab, four is
    /// exactly what this app wants — Resume plus the three media — so nothing
    /// has to be dropped and no medium loses its route in.
    @Test("A four-slot car keeps every medium")
    func fourSlotsFitEverything() {
        let tabs = CarPlayContent.availableTabs(
            connectedKinds: [.music, .audiobook, .podcast],
            hasResumable: true,
            browsingUnlocked: true,
            limit: 4
        )

        #expect(tabs == [.resume, .books, .podcasts, .music])
    }

    // MARK: - Without QuietCast Pro

    /// Carrying on is free in the car, as it is on the phone. Browsing the
    /// library from the car is what Pro adds.
    @Test("Without Pro the car offers Resume and nothing to browse")
    func lockedLibraryLeavesResume() {
        let tabs = CarPlayContent.availableTabs(
            connectedKinds: [.music, .audiobook, .podcast],
            hasResumable: true,
            browsingUnlocked: false
        )

        #expect(tabs == [.resume])
    }

    @Test("Without Pro and with nothing to resume there are no tabs at all")
    func lockedLibraryWithNothingToResume() {
        let tabs = CarPlayContent.availableTabs(
            connectedKinds: [.music, .audiobook, .podcast],
            hasResumable: false,
            browsingUnlocked: false
        )

        #expect(tabs.isEmpty)
    }

    /// The empty screen has three different things to say, and they must stay
    /// different: no server, nothing to resume, and a library that is there
    /// but not unlocked. Asserted as distinct rather than by wording, so the
    /// suite passes in any language.
    @Test("The car's empty screen tells its three states apart")
    func emptyRootStatesAreDistinct() {
        let noServer = CarPlayContent.emptyRootMessage(hasServer: false, browsingUnlocked: false)
        let noServerOwned = CarPlayContent.emptyRootMessage(hasServer: false, browsingUnlocked: true)
        let locked = CarPlayContent.emptyRootMessage(hasServer: true, browsingUnlocked: false)
        let nothingYet = CarPlayContent.emptyRootMessage(hasServer: true, browsingUnlocked: true)

        // With no server, Pro is beside the point: say the thing that is true.
        #expect(noServer == noServerOwned)
        #expect(Set([noServer, locked, nothingYet]).count == 3)
        #expect(locked == CarPlayContent.libraryLockedMessage)
    }

    /// CarPlay's guidelines for audio apps: a message may state a condition
    /// and must not ask the driver to do something on the phone. The first
    /// version of this message did ("Connect a server in QuietCast on your
    /// iPhone."). Checked in English, the source, where the claim is made.
    @Test("Nothing the car says tells the driver to use the phone")
    func carMessagesDoNotInstruct() {
        let english = Locale(identifier: "en")
        let messages = [
            CoreStrings.text("No server is connected yet", locale: english),
            CoreStrings.text("Library browsing is part of QuietCast Pro", locale: english),
            CoreStrings.text("Nothing started yet", locale: english),
            CoreStrings.text("Can't reach your server", locale: english)
        ]
        for message in messages {
            #expect(!message.localizedCaseInsensitiveContains("iPhone"), "\(message)")
            #expect(!message.localizedCaseInsensitiveContains("phone"), "\(message)")
        }
    }

    // MARK: - Whole-list actions

    @Test("An album offers Play all and Shuffle")
    func offersBothForMusic() {
        // A playlist of 279 tracks opened as 279 rows and nothing else, so the
        // only way to start it was to read the list and pick one — at the wheel,
        // to answer a question that needs no reading.
        let tracks = (1...3).map {
            entry("Track \($0)", role: .track, kind: .music, remote: "tr-\($0)")
        }
        #expect(CarPlayContent.actions(for: tracks) == [.playAll, .shuffle])
    }

    @Test("A single offers Play all alone")
    func offersPlayAllForASingle() {
        // One track has one order; Shuffle there is a row to read for nothing.
        let single = [entry("Sports car", role: .track, kind: .music, remote: "tr-1")]
        #expect(CarPlayContent.actions(for: single) == [.playAll])
    }

    @Test("A podcast's episodes play through but do not shuffle")
    func offersPlayAllForEpisodes() {
        // Rearranging a feed scrambles something whose order is the point.
        let episodes = (1...3).map {
            entry("Episode \($0)", role: .episode, kind: .podcast, remote: "ep-\($0)")
        }
        #expect(CarPlayContent.actions(for: episodes) == [.playAll])
    }

    @Test("A shelf of books offers neither")
    func offersNothingForBooks() {
        // A book is many hours. "Play all" over an author's works would queue
        // days of audio behind one tap — the phone drops its Play button over
        // the same grid for the same reason.
        let books = (1...3).map { entry("Book \($0)", remote: "bk-\($0)") }
        #expect(CarPlayContent.actions(for: books).isEmpty)
    }

    @Test("A list of folders offers nothing to play")
    func offersNothingForFolders() {
        // An artist's albums are opened, not played, and "Play all" over them
        // would promise something no row beneath it does.
        let albums = (1...3).map {
            entry("Album \($0)", role: .album, kind: .music, remote: "al-\($0)")
        }
        #expect(CarPlayContent.actions(for: albums).isEmpty)
        #expect(CarPlayContent.actions(for: []).isEmpty)
    }

    @Test("Every browse tab offers Downloaded first, so offline audio is always reachable")
    func everyBrowseTabOffersDownloaded() {
        for tab in [CarPlayTab.music, .books, .podcasts] {
            let categories = CarPlayContent.categories(for: tab)
            #expect(categories.first == .downloaded, "\(tab.rawValue) must offer Downloaded")
            #expect(categories.count > 1, "\(tab.rawValue) must still offer its filters")
        }
    }

    @Test("Music offers the same categories the phone draws as chips")
    func musicCategoriesMatchTheLibrary() {
        #expect(
            CarPlayContent.categories(for: .music) ==
                [.downloaded, .filter(.albums), .filter(.artists), .filter(.playlists), .filter(.genres), .filter(.favourites)]
        )
    }

    @Test("Resume and Downloads have no categories of their own")
    func offlineTabsHaveNoCategories() {
        #expect(CarPlayContent.categories(for: .resume).isEmpty)
        #expect(CarPlayContent.categories(for: .downloads).isEmpty)
    }
}

// MARK: - The Downloaded screen

private func downloadedManifest(
    _ remote: String,
    kind: MediaKind,
    subID: String? = nil,
    title: String,
    subtitle: String? = nil,
    duration: TimeInterval = 240,
    groupID: String? = nil,
    groupTitle: String? = nil,
    groupIndex: Int? = nil,
    groupIsPlaylist: Bool = false
) -> DownloadManifest {
    DownloadManifest(
        id: MediaID(serverID: server, kind: kind, remoteID: remote, subID: subID),
        title: title,
        subtitle: subtitle,
        parts: [
            DownloadPart(
                index: 0,
                startOffset: 0,
                duration: duration,
                fileName: "part-0.mp3",
                state: .completed
            )
        ],
        groupID: groupID,
        groupTitle: groupTitle,
        groupIndex: groupIndex,
        groupIsPlaylist: groupIsPlaylist
    )
}

/// The one screen that has to work with nothing reachable.
@Suite("Downloaded, in the car")
struct CarPlayDownloadedTests {

    /// The report this was written from: "when looking at downloaded music, it
    /// shows individual tracks, which is fine. But I wanted to play a playlist I
    /// had downloaded and couldn't."
    ///
    /// Music is fetched a track at a time, so a downloaded playlist arrives as
    /// N manifests. Listed flat, the driver can play any one track and cannot
    /// play the playlist — the one thing they opened the screen for.
    @Test("A downloaded playlist is one row that opens, not forty that each play a track")
    func playlistIsOneRow() {
        // **`(index: Int)`, annotated.** Left to inference, `groupIndex: Int?`
        // in the call below is enough for the solver to type the closure's
        // parameter as `Int?` — so every title interpolated as
        // "Track Optional(1)" and the ordering assertion failed for a reason
        // that had nothing to do with the code under test. The probe lying in
        // the shape of the bug, again.
        let tracks = (1...40).map { (index: Int) in
            downloadedManifest(
                "track-\(index)",
                kind: .music,
                title: "Track \(index)",
                // A real cast recording credits a different combination per
                // track, which is why grouping is by id and not by this.
                subtitle: "Performer \(index)",
                groupID: "playlist-7",
                groupTitle: "Long Drive",
                groupIndex: index,
                groupIsPlaylist: true
            )
        }

        let rows = CarPlayContent.downloaded(from: tracks, kind: .music)

        #expect(rows.count == 1)
        #expect(rows.first?.row.title == "Long Drive")
        #expect(rows.first?.isCollection == true)
        #expect(
            rows.first?.row.isPlayable == false,
            "a collection opens onto Play all and Shuffle; it is not itself a row that plays"
        )
        #expect(rows.first?.row.subtitle == "40 tracks · Offline")
        let titles = rows.first?.manifests.map(\.title) ?? []
        #expect(titles.count == 40)
        // In play order, not in whichever order the transfers happened to land.
        #expect(titles.first == "Track 1")
        #expect(titles.last == "Track 40")
    }

    @Test("A lone download is still a row that plays straight away")
    func singleDownloadStaysPlayable() {
        let book = downloadedManifest(
            "book-1",
            kind: .audiobook,
            title: "The Long Way Home",
            subtitle: "A. Writer",
            duration: 3_600 * 9
        )

        let rows = CarPlayContent.downloaded(from: [book], kind: .audiobook)

        #expect(rows.count == 1)
        #expect(rows.first?.isCollection == false)
        #expect(rows.first?.row.isPlayable == true)
        #expect(rows.first?.row.title == "The Long Way Home")
        // Described from the manifest alone — no server was asked anything.
        #expect(rows.first?.row.subtitle?.contains("9h") == true)
        // "Offline" is localised — Arabic renders it "دون اتصال" — so what is
        // asserted is that the offline marker is *present*, not what it says.
        // `subtitle` is duration + marker, so it is longer than the duration
        // alone whenever the marker was appended.
        #expect(
            rows.first?.row.subtitle?.contains(CoreStrings.text("Offline")) == true,
            "a downloaded row has to say it plays without a connection"
        )
    }

    /// A tab shows its own kind. Books in Books, music in Music — the whole
    /// reason Downloads stopped being a tab of its own.
    @Test("Each tab's Downloaded shows only that tab's kind")
    func scopedToTheTabsKind() {
        let manifests = [
            downloadedManifest("book-1", kind: .audiobook, title: "A Book"),
            downloadedManifest("show-1", kind: .podcast, subID: "ep-1", title: "An Episode", subtitle: "A Show"),
            downloadedManifest("track-1", kind: .music, title: "A Track", subtitle: "A Band")
        ]

        #expect(CarPlayContent.downloaded(from: manifests, kind: .audiobook).count == 1)
        #expect(CarPlayContent.downloaded(from: manifests, kind: .podcast).count == 1)
        #expect(CarPlayContent.downloaded(from: manifests, kind: .music).count == 1)
        #expect(CarPlayContent.downloaded(from: manifests, kind: nil).count == 3)
    }

    /// Anything with a file on the device. A book missing a part plays the
    /// parts it has (§3.90), and leaving it out of the car's list is how a
    /// book with 36 of 38 files "wasn't there to select" (§3.91). Nothing
    /// fetched yet is nothing to offer.
    @Test("A book with files still to come is offered; one with none is not")
    func partDownloadedBooksAreOffered() {
        var pending = downloadedManifest("book-2", kind: .audiobook, title: "Half A Book")
        pending.parts.append(
            DownloadPart(index: 1, startOffset: 240, duration: 240, fileName: "part-1.mp3", state: .pending)
        )
        #expect(CarPlayContent.downloaded(from: [pending], kind: .audiobook).count == 1)

        for index in pending.parts.indices { pending.parts[index].state = .pending }
        #expect(CarPlayContent.downloaded(from: [pending], kind: .audiobook).isEmpty)
    }

    /// The rows a collection opens onto have to offer both, or the driver is
    /// back to picking a track to start a playlist.
    @Test("A downloaded playlist's tracks offer Play all and Shuffle")
    func offlineCollectionOffersWholeListActions() {
        let tracks = (1...3).map { (index: Int) in
            downloadedManifest(
                "track-\(index)",
                kind: .music,
                title: "Track \(index)",
                subtitle: "A Band",
                groupID: "album-1",
                groupTitle: "An Album",
                groupIndex: index
            )
        }
        let entries = tracks.map(\.asMediaEntry)

        #expect(CarPlayContent.actions(for: entries) == [.playAll, .shuffle])
    }

    /// Two episodes of one show group; each one is still reachable inside.
    @Test("A show's downloaded episodes group under the show's name")
    func episodesGroupUnderTheShow() {
        let episodes = (1...3).map { index in
            downloadedManifest(
                "show-1",
                kind: .podcast,
                subID: "ep-\(index)",
                title: "Episode \(index)",
                subtitle: "Field Notes"
            )
        }

        let rows = CarPlayContent.downloaded(from: episodes, kind: .podcast)

        #expect(rows.count == 1)
        #expect(rows.first?.row.title == "Field Notes")
        #expect(rows.first?.row.subtitle == "3 episodes · Offline")
        #expect(rows.first?.manifests.count == 3)
    }
}

@Suite("What a car list says, and what it plays")
struct CarPlayListStateTests {

    // MARK: - Play all

    /// The bug this whole pair of constants exists to separate.
    ///
    /// `didSelect(action:rows:in:)` used to hand `playAll` the **rows**, and
    /// rows are truncated to `maximumRows` for reading. So "Play all" on a
    /// 279-track playlist queued 24 tracks and stopped, and "Shuffle" drew its
    /// starting index from the same 24. Nothing on a car screen can show that
    /// happening: the list simply ends and the audio simply stops.
    @Test("A whole-list action queues far more than a driver is shown")
    func playableEntriesIgnoresTheReadingCap() {
        let tracks = (0..<120).map {
            entry("Track \($0)", role: .track, kind: .music, remote: "t\($0)")
        }

        // What a driver reads.
        #expect(CarPlayContent.rows(for: tracks).count == CarPlayContent.maximumRows)
        // What Play all queues.
        #expect(CarPlayContent.playableEntries(from: tracks).count == 120)
    }

    @Test("The reading cap and the queue cap are not the same number")
    func capsAreDistinct() {
        #expect(
            CarPlayContent.maximumPlayableEntries > CarPlayContent.maximumRows,
            "a queue is not a thing a driver reads, so it must not inherit the row limit"
        )
    }

    @Test("A whole-list action is still bounded")
    func playableEntriesIsBounded() {
        let tracks = (0..<(CarPlayContent.maximumPlayableEntries + 50)).map {
            entry("Track \($0)", role: .track, kind: .music, remote: "t\($0)")
        }
        #expect(
            CarPlayContent.playableEntries(from: tracks).count
                == CarPlayContent.maximumPlayableEntries
        )
    }

    @Test("Folders are never queued")
    func playableEntriesDropsContainers() {
        let mixed = [
            entry("An album", role: .album, kind: .music, remote: "a1"),
            entry("A track", role: .track, kind: .music, remote: "t1"),
            entry("An artist", role: .artist, kind: .music, remote: "ar1")
        ]
        let queued = CarPlayContent.playableEntries(from: mixed)
        #expect(queued.count == 1)
        #expect(queued.first?.role == .track)
    }

    // MARK: - What an empty list says

    /// Three states, and telling them apart is the whole point. A driver cannot
    /// investigate anything, so "No albums" over a library that is merely
    /// unreachable is a statement about the library made when the truth is a
    /// statement about the connection.
    @Test("An unreachable server says so rather than reporting an empty library")
    func unreachableIsNotEmpty() {
        let unreachable = CarPlayContent.placeholderMessage(
            for: .music,
            isLoading: false,
            isReachable: false
        )
        // The three states have to stay distinct — "No albums" over a full
        // library is the fault this guards. Comparing the messages to each
        // other is the assertion; matching the English word "server" was
        // asserting the simulator's language, and Arabic said so.
        #expect(unreachable != CarPlayTab.music.emptyMessage)
        #expect(unreachable != CarPlayContent.placeholderMessage(
            for: .music, isLoading: true, isReachable: false
        ))
        #expect(!unreachable.isEmpty)
    }

    @Test("A library that answered and holds nothing still says so")
    func emptyStaysEmpty() {
        #expect(
            CarPlayContent.placeholderMessage(for: .music, isLoading: false, isReachable: true)
                == CarPlayTab.music.emptyMessage
        )
        #expect(
            CarPlayContent.placeholderMessage(for: .books, isLoading: false, isReachable: true)
                == CarPlayTab.books.emptyMessage
        )
    }

    /// Loading wins over reachability: a tab still fetching has not yet
    /// discovered anything about the connection, and saying "can't reach your
    /// server" before the request has finished would be guessing.
    @Test("Loading outranks both")
    func loadingOutranksEverything() {
        #expect(
            CarPlayContent.placeholderMessage(for: .music, isLoading: true, isReachable: false)
                == CarPlayContent.placeholderMessage(for: .music, isLoading: true, isReachable: true)
        )
        #expect(
            CarPlayContent.placeholderMessage(for: .music, isLoading: true, isReachable: true)
                != CarPlayTab.music.emptyMessage
        )
    }
}


@Suite("Whether the car offers Resume at all")
struct CarPlayResumeTabTests {

    private let serverID = UUID()

    private func track(_ id: String, kind: MediaKind = .audiobook) -> MediaEntry {
        MediaEntry(
            id: MediaID(serverID: serverID, kind: kind, remoteID: id),
            role: kind == .music ? .track : .book,
            title: id
        )
    }

    private func position(_ id: String, kind: MediaKind, seconds: TimeInterval) -> (MediaID, LocalProgress) {
        let mediaID = MediaID(serverID: serverID, kind: kind, remoteID: id)
        return (mediaID, LocalProgress(
            id: mediaID, position: seconds, duration: 3_600,
            isFinished: false, updatedAt: Date()
        ))
    }

    /// **The bug this pins.** `availableTabs` takes `configuredKinds` for its
    /// first input precisely so the tab bar cannot reshape under a driver once
    /// the servers reply — and `hasResumable` was answered from a list that, at
    /// `setRoot()` time, could only see items that were *downloaded*. So a
    /// listener eight hours into a **streamed** audiobook got no Resume tab on
    /// the first draw, and `loadAll()` then found one and re-rooted the whole
    /// tab bar seconds into the drive.
    @Test("A streamed book part-way through is enough on its own")
    func streamedProgressCountsWithoutADownload() {
        let (id, progress) = position("book-1", kind: .audiobook, seconds: 29_400)
        #expect(
            CarPlayContent.hasSomethingToResume(snapshots: [], progress: [id: progress])
        )
    }

    @Test("A saved queue is enough on its own")
    func aSavedQueueCounts() {
        let snapshot = PlaybackSnapshot(
            entries: [track("tr-1", kind: .music)], index: 0, itemTime: 40, updatedAt: Date()
        )
        #expect(CarPlayContent.hasSomethingToResume(snapshots: [snapshot], progress: [:]))
    }

    @Test("Nothing started means no tab")
    func nothingToResume() {
        #expect(!CarPlayContent.hasSomethingToResume(snapshots: [], progress: [:]))
    }

    /// The car used a hardcoded 30 while Home had lowered its own to 5 to agree
    /// with Audiobookshelf's Continue Listening — so an episode dipped into for
    /// twenty seconds showed on the phone and not in the car.
    @Test("The threshold is the phone's, not a second copy of it")
    func thresholdMatchesTheShelf() {
        let (id, progress) = position("ep-1", kind: .podcast, seconds: 20)
        #expect(HomeStore.startedThreshold < 30)
        #expect(CarPlayContent.hasSomethingToResume(snapshots: [], progress: [id: progress]))
    }

    /// Music has no stored position at all, so it can only ever reach the car
    /// through a saved queue — a bare `LocalProgress` for it is not a reason to
    /// offer the tab.
    @Test("A finished item is not something to resume")
    func finishedIsNotResumable() {
        let mediaID = MediaID(serverID: serverID, kind: .audiobook, remoteID: "done")
        let finished = LocalProgress(
            id: mediaID, position: 3_600, duration: 3_600,
            isFinished: true, updatedAt: Date()
        )
        #expect(!CarPlayContent.hasSomethingToResume(snapshots: [], progress: [mediaID: finished]))
    }
}

/// CarPlay's depth limit, and the one path that reached past it.
///
/// Music's deepest browse is the root, Artists, an artist, then an album:
/// four templates. Now Playing makes five, and Up Next on top of it would be
/// six, past the five the CarPlay Developer Guide allows an audio app. The
/// push failed into a log line, so the Up Next button did nothing on exactly
/// that path.
@Suite("CarPlay template depth")
struct CarPlayDepthTests {

    @Test("Now Playing always leaves room for Up Next")
    func leavesRoomForUpNext() {
        for depth in 1...8 {
            let kept = CarPlayContent.depthToKeepBeforeNowPlaying(currentDepth: depth)
            // Now Playing and Up Next on top must fit.
            #expect(kept + 2 <= CarPlayContent.maximumTemplateDepth, "depth \(depth) kept \(kept)")
            // Nothing is popped that did not need to be, and the root stays.
            #expect(kept == min(depth, CarPlayContent.maximumTemplateDepth - 2))
            #expect(kept >= 1)
        }
    }

    // MARK: - The redesign (1.3 F7)

    private func resumeRow(_ name: String) -> CarPlayRow {
        CarPlayRow(
            id: MediaID(serverID: UUID(), kind: .audiobook, remoteID: name),
            title: name, subtitle: nil, isPlayable: true, isDownloaded: false
        )
    }

    @Test("Resume draws its first few items as cards with one row under them; one item alone is a row")
    func resumeCards() {
        let six = (0..<6).map { resumeRow("b\($0)") }
        let five = Array(six.prefix(5))
        let layout = CarPlayContent.resumeLayout(five, hasFootnote: false)
        #expect(layout.cards == Array(five.prefix(CarPlayContent.maximumResumeCards)))
        #expect(layout.rows == Array(five.dropFirst(CarPlayContent.maximumResumeCards)))
        #expect(layout.cards.count + layout.rows.count == five.count, "an item was dropped between the cards and the rows")

        let three = CarPlayContent.resumeLayout(Array(six.prefix(3)), hasFootnote: false)
        #expect(three.cards.count == 3 && three.rows.isEmpty)
        let one = CarPlayContent.resumeLayout([six[0]], hasFootnote: false)
        #expect(one.cards.isEmpty && one.rows == [six[0]])
        #expect(CarPlayContent.resumeLayout([], hasFootnote: false).rows.isEmpty)
    }

    /// §3.108. Four cards over two rows, a list that scrolls, handed to a
    /// car while Resume was showing left the system's template host laying
    /// out for ever (iPhone, iOS 27.0.1). So cards are never over a list
    /// that can scroll.
    @Test("Resume with more than its cards and one row is a plain list, with every item in it")
    func resumeNeverScrollsUnderCards() {
        for count in 6...12 {
            let items = (0..<count).map { resumeRow("b\($0)") }
            let layout = CarPlayContent.resumeLayout(items, hasFootnote: false)
            #expect(layout.cards.isEmpty, "\(count) items drew cards over \(layout.rows.count) rows")
            #expect(layout.rows == items)
        }
        for count in 0...5 {
            let layout = CarPlayContent.resumeLayout((0..<count).map { resumeRow("b\($0)") }, hasFootnote: false)
            #expect(layout.cards.isEmpty || layout.rows.count <= CarPlayContent.maximumRowsUnderCards)
            #expect(layout.cards.count + layout.rows.count == count)
        }
    }

    /// A free listener's Resume has a line under it saying where the library
    /// is, and to the car that line is a row: five items were four cards
    /// over two rows again.
    @Test("The line under a free listener's Resume takes the one place under the cards")
    func resumeCountsItsFootnote() {
        for count in 0...12 {
            let items = (0..<count).map { resumeRow("b\($0)") }
            let layout = CarPlayContent.resumeLayout(items, hasFootnote: true)
            #expect(layout.cards.isEmpty || layout.rows.isEmpty, "\(count) items: cards over \(layout.rows.count) row(s) and the line")
            #expect(layout.cards.count + layout.rows.count == count)
        }
        let four = (0..<4).map { resumeRow("b\($0)") }
        #expect(CarPlayContent.resumeLayout(four, hasFootnote: true).cards == four, "four still fit as cards over the line")
    }

    @Test("Every category is a button or a row, never both and never lost, whatever the car has room for")
    func rootLayoutLosesNothing() {
        for tab in [CarPlayTab.music, .books, .podcasts] {
            let all = CarPlayContent.categories(for: tab)
            for limit in 0...8 {
                let layout = CarPlayContent.rootLayout(for: tab, buttonLimit: limit)
                #expect(layout.buttons + layout.rows == all, "\(tab) at \(limit)")
                #expect(layout.buttons.count <= limit)
            }
            #expect(CarPlayContent.rootLayout(for: tab, buttonLimit: 2).buttons.first == .downloaded)
        }
        #expect(CarPlayContent.rootLayout(for: .resume, buttonLimit: 4).buttons.isEmpty)
    }

    @Test("A row part way through carries how far; one not started, finished or music carries nothing")
    func rowsCarryProgress() {
        let server = UUID()
        let book = MediaEntry(id: MediaID(serverID: server, kind: .audiobook, remoteID: "b"), role: .book, title: "Book", duration: 3_600)
        func progress(_ position: TimeInterval, finished: Bool = false) -> LocalProgress {
            LocalProgress(id: book.id, position: position, duration: 3_600, isFinished: finished, updatedAt: Date())
        }
        let started = CarPlayContent.rows(for: [book], progress: { _ in progress(900) })[0]
        #expect(started.heard?.fraction == 0.25)
        #expect(started.hasPortraitCover)
        #expect(CarPlayContent.rows(for: [book])[0].heard == nil)
        #expect(CarPlayContent.rows(for: [book], progress: { _ in progress(2) })[0].heard == nil, "two seconds in is not started")
        #expect(CarPlayContent.rows(for: [book], progress: { _ in progress(3_590, finished: true) })[0].heard == nil)
    }

    @Test("Under a cover, something part way through says only how long is left; one not started keeps its line")
    func coverDetail() {
        var row = CarPlayRow(
            id: MediaID(serverID: UUID(), kind: .audiobook, remoteID: "b"),
            title: "Book", subtitle: "2h 17m · Offline", isPlayable: true, isDownloaded: true
        )
        #expect(CarPlayContent.coverDetail(for: row) == "2h 17m · Offline")

        row.heard = CarPlayRow.Heard(elapsed: 3_600, duration: 3_600 + 18 * 60)
        let line = CarPlayContent.coverDetail(for: row)
        #expect(line?.contains("18m") == true)
        #expect(line?.contains("Offline") == false, "\(line ?? "nil") is the whole row line again")
    }

    @Test("A playlist's header counts its tracks once")
    func playlistHeaderCountsOnce() {
        let server = UUID()
        let list = MediaEntry(
            id: MediaID(serverID: server, kind: .music, remoteID: "pl"),
            role: .playlist, title: "Bangers", subtitle: "150 tracks"
        )
        let tracks = (0..<3).map {
            MediaEntry(id: MediaID(serverID: server, kind: .music, remoteID: "t\($0)"), role: .track, title: "T")
        }
        let line = CarPlayContent.header(for: list, children: tracks)?.subtitle ?? ""
        #expect(line.contains("·") == false, "\(line) says it twice")
        #expect(line.contains("3"))
        #expect(CarPlayContent.header(for: list, children: [])?.subtitle == "150 tracks")
    }

    @Test("A header says who made it and how much there is; folders and single items have none")
    func headers() {
        let server = UUID()
        let album = MediaEntry(id: MediaID(serverID: server, kind: .music, remoteID: "al"), role: .album, title: "Halflight", subtitle: "Mono Atlas")
        let tracks = (0..<3).map {
            MediaEntry(id: MediaID(serverID: server, kind: .music, remoteID: "t\($0)"), role: .track, title: "T\($0)")
        }
        let header = CarPlayContent.header(for: album, children: tracks)
        #expect(header?.title == "Halflight")
        #expect(header?.subtitle?.hasPrefix("Mono Atlas · ") == true)
        #expect(header?.subtitle?.contains("3") == true)

        let artist = MediaEntry(id: MediaID(serverID: server, kind: .music, remoteID: "ar"), role: .artist, title: "Mono Atlas")
        #expect(CarPlayContent.header(for: artist, children: [album]) == nil)
        #expect(CarPlayContent.header(for: tracks[0], children: []) == nil)
    }
}
