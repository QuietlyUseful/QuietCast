#if DEBUG
import Foundation

/// A library that exists only to be photographed.
///
/// **Why it exists.** App Store screenshots have to show a library, and every
/// library to hand belongs to somebody. The developer's own is commercial
/// releases. The public Navidrome demo is Creative Commons music, most of it
/// non-commercial, with cover art under the same licences; the public
/// Audiobookshelf demo is public-domain *recordings*, some under a commercial
/// publisher's cover. None of that can go in a paid app's listing. Everything
/// here can: the albums, artists and podcasts are invented, the books are
/// public-domain titles by their real authors, and every cover is drawn by
/// `ShowcaseArtwork` from nothing but a title and a palette.
///
/// Debug builds only, reached with `-quietcastShowcase`. A release build has
/// no trace of it, and `qc release` checks the binary for its name.
///
/// The content is English on purpose, in every language the screenshots are
/// taken in: it stands for the listener's own files, which QuietCast does not
/// translate either.
enum ShowcaseLibrary {

    // MARK: - Music

    struct Album: Sendable {
        let id: String
        let title: String
        let artist: String
        let artistID: String
        let year: Int
        let style: ShowcaseArtwork.Style
        let palette: Int
        /// `nil` draws no badge, as most compressed files should.
        let quality: AudioQuality?
        let tracks: [Track]
        var isFavourite = false
    }

    struct Track: Sendable {
        let title: String
        let seconds: TimeInterval
    }

    private static func track(_ title: String, _ minutes: Int, _ seconds: Int) -> Track {
        Track(title: title, seconds: TimeInterval(minutes * 60 + seconds))
    }

    private static let cd = AudioQuality(format: "flac", bitRateKbps: 912, sampleRateHz: 44_100, bitDepth: 16, channelCount: 2)
    private static let hiRes = AudioQuality(format: "flac", bitRateKbps: 2_840, sampleRateHz: 96_000, bitDepth: 24, channelCount: 2)
    private static let aac = AudioQuality(format: "m4a", bitRateKbps: 256, sampleRateHz: 44_100, channelCount: 2)

    static let albums: [Album] = [
        Album(
            id: "al-1", title: "Harbour Lights", artist: "Low Tide Radio", artistID: "ar-1",
            year: 2025, style: .horizon, palette: 0, quality: hiRes,
            tracks: [
                track("First Ferry", 3, 42), track("Harbour Lights", 4, 18), track("Salt on the Windows", 3, 5),
                track("Kittiwake", 2, 58), track("The Long Pier", 5, 12), track("Low Water", 3, 47),
                track("Radio at Dusk", 4, 1), track("Lighthouse Keeper's Waltz", 3, 33),
                track("Slack Tide", 4, 26), track("Home by the Coast Road", 5, 2)
            ],
            isFavourite: true
        ),
        Album(
            id: "al-2", title: "Paper Moons", artist: "Marlowe & the Night Shift", artistID: "ar-2",
            year: 2024, style: .rings, palette: 1, quality: cd,
            tracks: [
                track("Paper Moons", 3, 51), track("Night Shift", 4, 7), track("Vending Machine Light", 3, 22),
                track("Last Train Out", 4, 40), track("Marlowe's Theme", 2, 49), track("Two Sugars", 3, 15),
                track("Neon in the Rain", 4, 33), track("Sleepwalking", 3, 58), track("Dawn Chorus", 5, 20)
            ]
        ),
        Album(
            id: "al-3", title: "Small Hours", artist: "Juniper Vale", artistID: "ar-3",
            year: 2025, style: .type, palette: 2, quality: cd,
            tracks: [
                track("Small Hours", 3, 36), track("Kettle Song", 2, 54), track("Blue Curtains", 4, 11),
                track("Paper Planes", 3, 28), track("The Quiet Street", 4, 45), track("Lamplight", 3, 9),
                track("Half Asleep", 3, 52), track("Morning, Slowly", 5, 31)
            ],
            isFavourite: true
        ),
        Album(
            id: "al-4", title: "Northbound", artist: "The Lantern Works", artistID: "ar-4",
            year: 2023, style: .bands, palette: 3, quality: aac,
            tracks: [
                track("Northbound", 4, 2), track("Motorway Services", 3, 18), track("Cat's Eyes", 3, 44),
                track("The Pass", 5, 6), track("Snow Gates", 4, 21), track("Fort William", 3, 39),
                track("Further Still", 6, 12)
            ]
        ),
        Album(
            id: "al-5", title: "Glasshouse", artist: "Calderfold", artistID: "ar-5",
            year: 2024, style: .facets, palette: 4, quality: hiRes,
            tracks: [
                track("Glasshouse", 4, 14), track("Tomato Vines", 3, 2), track("Condensation", 3, 47),
                track("Open the Vents", 2, 51), track("August", 4, 38), track("Seed Tray", 3, 20),
                track("Under Glass", 5, 9), track("First Frost", 4, 4)
            ]
        ),
        Album(
            id: "al-6", title: "Field Notes", artist: "Static Orchard", artistID: "ar-6",
            year: 2022, style: .dots, palette: 5, quality: nil,
            tracks: [
                track("Field Notes", 3, 12), track("Windfall", 4, 26), track("Wasps", 2, 40),
                track("Ladder", 3, 55), track("Cider Press", 4, 48), track("Blossom Week", 3, 31)
            ]
        ),
        Album(
            id: "al-7", title: "Slow Tropics", artist: "Okapi Club", artistID: "ar-7",
            year: 2025, style: .horizon, palette: 6, quality: cd,
            tracks: [
                track("Slow Tropics", 4, 33), track("Paper Umbrella", 3, 16), track("Ceiling Fan", 3, 59),
                track("Mango Season", 4, 8), track("The Long Afternoon", 5, 44), track("Night Market", 3, 37),
                track("Monsoon Radio", 4, 50)
            ],
            isFavourite: true
        ),
        Album(
            id: "al-8", title: "Winter Almanac", artist: "Hollow Pines", artistID: "ar-8",
            year: 2021, style: .bands, palette: 7, quality: aac,
            tracks: [
                track("Winter Almanac", 4, 19), track("Woodsmoke", 3, 27), track("The Shortest Day", 5, 3),
                track("Ice on the Trough", 3, 41), track("Candle End", 2, 57), track("Thaw", 4, 36)
            ]
        ),
        Album(
            id: "al-9", title: "Blue Hour Studies", artist: "Velasund", artistID: "ar-9",
            year: 2024, style: .rings, palette: 8, quality: hiRes,
            tracks: [
                track("Study No. 1", 3, 48), track("Study No. 2", 4, 22), track("Study No. 3", 2, 59),
                track("Interlude", 1, 46), track("Study No. 4", 5, 15), track("Study No. 5", 4, 2),
                track("Blue Hour", 6, 28)
            ]
        ),
        Album(
            id: "al-10", title: "Tidewater", artist: "Saltmarsh", artistID: "ar-10",
            year: 2020, style: .waves, palette: 9, quality: nil,
            tracks: [
                track("Tidewater", 4, 5), track("Samphire", 3, 24), track("Mud Larks", 3, 50),
                track("Creek", 4, 42), track("Wading", 3, 13), track("Spring Tide", 5, 37)
            ]
        ),
        Album(
            id: "al-11", title: "Signal & Noise", artist: "The Quiet Engines", artistID: "ar-11",
            year: 2025, style: .grid, palette: 10, quality: cd,
            tracks: [
                track("Carrier Wave", 3, 34), track("Signal & Noise", 4, 16), track("Shortwave", 3, 3),
                track("Number Station", 4, 52), track("Static Garden", 3, 45), track("Antenna", 4, 29),
                track("Sign Off", 5, 11)
            ]
        ),
        Album(
            id: "al-12", title: "After the Rain", artist: "The Thornbury Lane Quartet", artistID: "ar-12",
            year: 2023, style: .type, palette: 11, quality: hiRes,
            tracks: [
                track("After the Rain", 6, 14), track("Wet Pavement", 5, 2), track("Umbrella Stand", 4, 38),
                track("Petrichor", 7, 21), track("Gutters", 4, 55), track("Clearing", 6, 40)
            ]
        )
    ]

    /// Starred tracks, by album and position.
    static let favouriteTracks: [(album: String, index: Int)] = [
        ("al-1", 1), ("al-3", 0), ("al-2", 6), ("al-7", 3), ("al-9", 6)
    ]

    struct Playlist: Sendable {
        let id: String
        let title: String
        let palette: Int
        /// Album id and track index, in order.
        let tracks: [(album: String, index: Int)]
    }

    static let playlists: [Playlist] = [
        Playlist(id: "pl-1", title: "Morning Coffee", palette: 2, tracks: [
            ("al-3", 1), ("al-3", 7), ("al-5", 1), ("al-12", 0), ("al-1", 0), ("al-6", 5),
            ("al-9", 0), ("al-7", 1), ("al-2", 5), ("al-10", 1), ("al-5", 4), ("al-12", 5)
        ]),
        Playlist(id: "pl-2", title: "Late Night Drive", palette: 1, tracks: [
            ("al-2", 1), ("al-4", 0), ("al-2", 3), ("al-11", 0), ("al-4", 2), ("al-2", 6),
            ("al-11", 3), ("al-4", 6), ("al-9", 6), ("al-1", 6), ("al-11", 6), ("al-8", 2),
            ("al-2", 7), ("al-7", 6), ("al-4", 3), ("al-1", 9)
        ]),
        Playlist(id: "pl-3", title: "Focus", palette: 8, tracks: [
            ("al-9", 0), ("al-9", 1), ("al-9", 2), ("al-9", 4), ("al-9", 5), ("al-12", 3),
            ("al-12", 1), ("al-5", 2), ("al-5", 6), ("al-10", 3), ("al-10", 5), ("al-6", 0),
            ("al-8", 0), ("al-8", 5), ("al-3", 4), ("al-3", 2), ("al-11", 4), ("al-1", 4),
            ("al-1", 8), ("al-7", 4)
        ]),
        Playlist(id: "pl-4", title: "Sunday Kitchen", palette: 6, tracks: [
            ("al-7", 0), ("al-7", 3), ("al-6", 1), ("al-6", 4), ("al-3", 3), ("al-5", 0),
            ("al-2", 0), ("al-1", 1), ("al-12", 4), ("al-10", 0), ("al-7", 5), ("al-4", 1),
            ("al-8", 1), ("al-3", 5)
        ])
    ]

    /// Lines of the one song that has words, written for this purpose.
    static let lyricsTrack = (album: "al-1", index: 1)
    static let lyrics: [(TimeInterval, String)] = [
        (12, "Last boat in, and the engine dies away"),
        (18, "Gulls come down on the edge of the bay"),
        (25, "Somebody's kettle, somebody's door"),
        (31, "The same slow evening as the one before"),
        (39, "Harbour lights, come on one by one"),
        (46, "Tell the dark the day is done"),
        (53, "Harbour lights, along the quay"),
        (60, "Keep a window lit for me"),
        (71, "Rope on the bollard, salt on the stone"),
        (78, "Everyone here is walking home"),
        (85, "Radio low in a kitchen somewhere"),
        (92, "Singing a tune to the cold night air"),
        (100, "Harbour lights, come on one by one"),
        (107, "Tell the dark the day is done")
    ]

    // MARK: - Audiobooks

    struct Book: Sendable {
        let id: String
        let title: String
        let author: String
        let authorID: String
        let hours: Double
        let palette: Int
        let series: (id: String, name: String, sequence: Int)?
        /// Titles only. Lengths are shared out from `hours`.
        let chapters: [String]
    }

    static let books: [Book] = [
        Book(
            id: "bk-1", title: "Treasure Island", author: "Robert Louis Stevenson", authorID: "au-1",
            hours: 7.5, palette: 0, series: nil,
            chapters: [
                "The Old Sea-dog at the Admiral Benbow", "Black Dog Appears and Disappears", "The Black Spot",
                "The Sea-chest", "The Last of the Blind Man", "The Captain's Papers", "I Go to Bristol",
                "At the Sign of the Spy-glass", "Powder and Arms", "The Voyage", "What I Heard in the Apple Barrel",
                "Council of War", "How My Shore Adventure Began", "The First Blow", "The Man of the Island"
            ]
        ),
        Book(
            id: "bk-2", title: "The Wind in the Willows", author: "Kenneth Grahame", authorID: "au-2",
            hours: 6.2, palette: 3, series: nil,
            chapters: [
                "The River Bank", "The Open Road", "The Wild Wood", "Mr. Badger", "Dulce Domum",
                "Mr. Toad", "The Piper at the Gates of Dawn", "Toad's Adventures", "Wayfarers All",
                "The Further Adventures of Toad", "Like Summer Tempests Came His Tears", "The Return of Ulysses"
            ]
        ),
        Book(
            id: "bk-3", title: "Pride and Prejudice", author: "Jane Austen", authorID: "au-3",
            hours: 11.6, palette: 5, series: nil,
            chapters: (1...20).map { "Chapter \($0)" }
        ),
        Book(
            id: "bk-4", title: "A Study in Scarlet", author: "Arthur Conan Doyle", authorID: "au-4",
            hours: 4.4, palette: 1, series: ("se-1", "Sherlock Holmes", 1),
            chapters: [
                "Mr. Sherlock Holmes", "The Science of Deduction", "The Lauriston Gardens Mystery",
                "What John Rance Had to Tell", "Our Advertisement Brings a Visitor",
                "Tobias Gregson Shows What He Can Do", "Light in the Darkness"
            ]
        ),
        Book(
            id: "bk-5", title: "The Sign of the Four", author: "Arthur Conan Doyle", authorID: "au-4",
            hours: 4.1, palette: 7, series: ("se-1", "Sherlock Holmes", 2),
            chapters: [
                "The Science of Deduction", "The Statement of the Case", "In Quest of a Solution",
                "The Story of the Bald-Headed Man", "The Tragedy of Pondicherry Lodge",
                "Sherlock Holmes Gives a Demonstration", "The Episode of the Barrel"
            ]
        ),
        Book(
            id: "bk-6", title: "The Adventures of Sherlock Holmes", author: "Arthur Conan Doyle", authorID: "au-4",
            hours: 11.0, palette: 9, series: ("se-1", "Sherlock Holmes", 3),
            chapters: [
                "A Scandal in Bohemia", "The Red-Headed League", "A Case of Identity",
                "The Boscombe Valley Mystery", "The Five Orange Pips", "The Man with the Twisted Lip",
                "The Adventure of the Blue Carbuncle", "The Adventure of the Speckled Band"
            ]
        ),
        Book(
            id: "bk-7", title: "Frankenstein", author: "Mary Shelley", authorID: "au-5",
            hours: 8.7, palette: 10, series: nil,
            chapters: ["Letter 1", "Letter 2", "Letter 3", "Letter 4"] + (1...12).map { "Chapter \($0)" }
        ),
        Book(
            id: "bk-8", title: "Jane Eyre", author: "Charlotte Brontë", authorID: "au-6",
            hours: 19.2, palette: 8, series: nil,
            chapters: (1...24).map { "Chapter \($0)" }
        ),
        Book(
            id: "bk-9", title: "Three Men in a Boat", author: "Jerome K. Jerome", authorID: "au-7",
            hours: 6.6, palette: 6, series: nil,
            chapters: (1...19).map { "Chapter \($0)" }
        ),
        Book(
            id: "bk-10", title: "Alice's Adventures in Wonderland", author: "Lewis Carroll", authorID: "au-8",
            hours: 2.8, palette: 4, series: nil,
            chapters: [
                "Down the Rabbit-Hole", "The Pool of Tears", "A Caucus-Race and a Long Tale",
                "The Rabbit Sends in a Little Bill", "Advice from a Caterpillar", "Pig and Pepper",
                "A Mad Tea-Party", "The Queen's Croquet-Ground", "The Mock Turtle's Story",
                "The Lobster Quadrille", "Who Stole the Tarts?", "Alice's Evidence"
            ]
        ),
        Book(
            id: "bk-11", title: "Dracula", author: "Bram Stoker", authorID: "au-9",
            hours: 15.5, palette: 11, series: nil,
            chapters: (1...27).map { "Chapter \($0)" }
        ),
        Book(
            id: "bk-12", title: "The War of the Worlds", author: "H. G. Wells", authorID: "au-10",
            hours: 6.3, palette: 2, series: nil,
            chapters: [
                "The Eve of the War", "The Falling Star", "On Horsell Common", "The Cylinder Opens",
                "The Heat-Ray", "The Heat-Ray in the Chobham Road", "How I Reached Home", "Friday Night"
            ]
        )
    ]

    /// Where the listener is part way through, as a fraction of the whole.
    static let bookInProgress = (id: "bk-1", fraction: 0.31)

    // MARK: - Podcasts

    struct Show: Sendable {
        let id: String
        let title: String
        let author: String
        let palette: Int
        let episodes: [Episode]
    }

    struct Episode: Sendable {
        let id: String
        let title: String
        let minutes: Int
        /// How long ago it came out.
        let daysAgo: Int
    }

    static let shows: [Show] = [
        Show(id: "sh-1", title: "The Long Way Round", author: "Slow Roads Radio", palette: 6, episodes: [
            Episode(id: "ep-1", title: "The Sleeper to Inverness", minutes: 42, daysAgo: 1),
            Episode(id: "ep-2", title: "Ferries of the Hebrides", minutes: 38, daysAgo: 8),
            Episode(id: "ep-3", title: "A Week on the Canal", minutes: 51, daysAgo: 15),
            Episode(id: "ep-4", title: "Slow Train Through the Alps", minutes: 47, daysAgo: 22),
            Episode(id: "ep-5", title: "Walking the Old Ridgeway", minutes: 44, daysAgo: 29)
        ]),
        Show(id: "sh-2", title: "Kitchen Table Science", author: "Tabletop Labs", palette: 4, episodes: [
            Episode(id: "ep-1", title: "Why Bread Rises", minutes: 31, daysAgo: 2),
            Episode(id: "ep-2", title: "The Physics of a Cup of Tea", minutes: 28, daysAgo: 9),
            Episode(id: "ep-3", title: "Salt, Explained", minutes: 34, daysAgo: 16),
            Episode(id: "ep-4", title: "What Makes Things Sticky", minutes: 29, daysAgo: 23),
            Episode(id: "ep-5", title: "The Colour of Flames", minutes: 33, daysAgo: 30)
        ]),
        Show(id: "sh-3", title: "Small Hours History", author: "Lamplight Audio", palette: 1, episodes: [
            Episode(id: "ep-1", title: "The Night Mail", minutes: 56, daysAgo: 3),
            Episode(id: "ep-2", title: "Lighthouse Families", minutes: 49, daysAgo: 17),
            Episode(id: "ep-3", title: "The First Weather Forecast", minutes: 53, daysAgo: 31),
            Episode(id: "ep-4", title: "Postcards from 1900", minutes: 45, daysAgo: 45)
        ]),
        Show(id: "sh-4", title: "Signal Path", author: "Signal Path Media", palette: 10, episodes: [
            Episode(id: "ep-1", title: "How Radio Found the Car", minutes: 39, daysAgo: 5),
            Episode(id: "ep-2", title: "The Cassette Years", minutes: 44, daysAgo: 12),
            Episode(id: "ep-3", title: "Vinyl's Second Life", minutes: 41, daysAgo: 19),
            Episode(id: "ep-4", title: "Inventing the Headphone", minutes: 36, daysAgo: 26)
        ])
    ]

    /// The episode the listener is part way through.
    static let episodeInProgress = (show: "sh-1", episode: "ep-2", fraction: 0.44)
}
#endif
