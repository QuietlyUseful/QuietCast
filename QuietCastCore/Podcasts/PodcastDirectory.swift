import Foundation

// Subscribing to a podcast from QuietCast (1.3 F10).
//
// **Subscribing adds the show to the listener's Audiobookshelf server.**
// QuietCast keeps no feeds of its own: the server searches the directory,
// reads the feed and fetches the audio, so the phone still talks to nothing
// but the listener's own servers, and a subscription is on every device at
// once. These are the things that pass between the app and the server to do
// it; the calls are `MediaServer`'s, the flow is `PodcastSubscribing`.

/// Where a podcast can be added: a podcast library on the server, and the
/// folders it keeps its shows in.
public struct PodcastLibrary: Hashable, Sendable, Identifiable {
    public struct Folder: Hashable, Sendable, Identifiable {
        public let id: String
        /// The folder's path **on the server**, which a new show's own
        /// folder is made inside.
        public let path: String

        public init(id: String, path: String) {
            self.id = id
            self.path = path
        }
    }

    public let id: String
    public let name: String
    public let folders: [Folder]
    /// The country the library searches the directory for, as the server's
    /// owner set it; nil for the server's own default.
    public let searchRegion: String?

    public init(id: String, name: String, folders: [Folder], searchRegion: String? = nil) {
        self.id = id
        self.name = name
        self.folders = folders
        self.searchRegion = searchRegion
    }
}

/// What this account may do about podcasts on its server, and where.
public struct PodcastAccess: Hashable, Sendable {
    /// Adding a show is the server admin's to do: Audiobookshelf refuses
    /// everyone else.
    public var canAdd: Bool
    /// Removing one needs the account's delete permission.
    public var canRemove: Bool
    public var libraries: [PodcastLibrary]

    public init(canAdd: Bool = false, canRemove: Bool = false, libraries: [PodcastLibrary] = []) {
        self.canAdd = canAdd
        self.canRemove = canRemove
        self.libraries = libraries
    }

    /// Nothing may be added, and nowhere to add it.
    public static let none = PodcastAccess()

    /// Libraries a show can actually be put in: one with no folder has
    /// nowhere to make the show's own.
    public var addableLibraries: [PodcastLibrary] {
        canAdd ? libraries.filter { !$0.folders.isEmpty } : []
    }
}

/// One show found in the podcast directory, as the server reported it.
public struct PodcastDirectoryResult: Hashable, Sendable, Identifiable {
    public var title: String
    public var author: String?
    public var feedURL: URL
    /// The show's cover, on the directory's own image servers. Handed to the
    /// server when subscribing, which keeps a copy; drawn in the Add a
    /// podcast sheet through `artworkURL`.
    public var coverURL: String?
    public var directoryID: String?
    public var directoryArtistID: String?
    public var pageURL: String?
    public var releaseDate: String?
    public var genres: [String]
    public var isExplicit: Bool
    public var episodeCount: Int?
    public var summary: String?

    public var id: String { feedURL.absoluteString }

    /// The cover as something to fetch (`PodcastArtwork.url`).
    public var artworkURL: URL? { PodcastArtwork.url(coverURL) }

    public init(
        title: String,
        author: String? = nil,
        feedURL: URL,
        coverURL: String? = nil,
        directoryID: String? = nil,
        directoryArtistID: String? = nil,
        pageURL: String? = nil,
        releaseDate: String? = nil,
        genres: [String] = [],
        isExplicit: Bool = false,
        episodeCount: Int? = nil,
        summary: String? = nil
    ) {
        self.title = title
        self.author = author
        self.feedURL = feedURL
        self.coverURL = coverURL
        self.directoryID = directoryID
        self.directoryArtistID = directoryArtistID
        self.pageURL = pageURL
        self.releaseDate = releaseDate
        self.genres = genres
        self.isExplicit = isExplicit
        self.episodeCount = episodeCount
        self.summary = summary
    }
}

/// A show already in a library, by the two things a search result can be
/// matched on.
public struct SubscribedPodcast: Hashable, Sendable {
    public let title: String
    public let directoryID: String?
    public let itemID: String

    public init(title: String, directoryID: String?, itemID: String) {
        self.title = title
        self.directoryID = directoryID
        self.itemID = itemID
    }
}

/// A feed as the server read it: what the show says about itself, and its
/// episodes, newest first.
public struct PodcastFeed: Hashable, Sendable {
    public struct Episode: Hashable, Sendable, Identifiable {
        public let title: String
        public let publishedAt: Date?
        public let duration: TimeInterval?
        /// The episode exactly as the server sent it, which is what it asks
        /// for back when told to fetch one. Not interpreted here.
        public let raw: Data

        public var id: Data { raw }

        public init(title: String, publishedAt: Date?, duration: TimeInterval?, raw: Data) {
            self.title = title
            self.publishedAt = publishedAt
            self.duration = duration
            self.raw = raw
        }
    }

    public var title: String
    public var author: String?
    /// Plain text; the feed's own markup is left behind.
    public var summary: String?
    public var feedURL: URL
    public var imageURL: String?
    public var language: String?
    public var type: String?
    public var isExplicit: Bool
    public var categories: [String]
    public var episodes: [Episode]

    public init(
        title: String,
        author: String? = nil,
        summary: String? = nil,
        feedURL: URL,
        imageURL: String? = nil,
        language: String? = nil,
        type: String? = nil,
        isExplicit: Bool = false,
        categories: [String] = [],
        episodes: [Episode] = []
    ) {
        self.title = title
        self.author = author
        self.summary = summary
        self.feedURL = feedURL
        self.imageURL = imageURL
        self.language = language
        self.type = type
        self.isExplicit = isExplicit
        self.categories = categories
        self.episodes = episodes
    }

    /// The newest episode, by its date where the feed gives one: a feed is
    /// usually newest first, and not always.
    public var latestEpisode: Episode? {
        let dated = episodes.filter { $0.publishedAt != nil }
        return dated.max { ($0.publishedAt ?? .distantPast) < ($1.publishedAt ?? .distantPast) } ?? episodes.first
    }
}

/// Everything the server is told when a show is added.
public struct PodcastSubscription: Hashable, Sendable {
    public var libraryID: String
    public var folderID: String
    /// The show's own folder on the server (`PodcastFolder.path`).
    public var path: String
    public var title: String
    public var author: String?
    public var summary: String?
    public var releaseDate: String?
    public var genres: [String]
    public var feedURL: URL
    public var imageURL: String?
    public var pageURL: String?
    public var directoryID: String?
    public var directoryArtistID: String?
    public var language: String?
    public var isExplicit: Bool
    public var type: String
    /// Whether the **server** goes on fetching new episodes as they come
    /// out. Nothing to do with QuietCast Pro, whose automatic downloads put
    /// episodes on the phone.
    public var fetchesNewEpisodes: Bool

    /// What to send for `feed`, found as `result` in the directory (nil for
    /// a feed address typed in), into `folder` of `library`. Nil when the
    /// show's name leaves nothing to call its folder.
    ///
    /// Field for field what Audiobookshelf's own web page sends
    /// (`NewModal.vue`): the directory's word first, the feed's where the
    /// directory has none.
    public init?(
        feed: PodcastFeed,
        result: PodcastDirectoryResult?,
        library: PodcastLibrary,
        folder: PodcastLibrary.Folder,
        fetchesNewEpisodes: Bool
    ) {
        let title = Self.first(result?.title, feed.title) ?? ""
        guard let path = PodcastFolder.path(in: folder.path, forShowTitled: title) else { return nil }
        libraryID = library.id
        folderID = folder.id
        self.path = path
        self.title = title
        author = Self.first(result?.author, feed.author)
        summary = Self.first(result?.summary, feed.summary)
        releaseDate = Self.first(result?.releaseDate)
        genres = result?.genres ?? feed.categories
        feedURL = result?.feedURL ?? feed.feedURL
        imageURL = Self.first(result?.coverURL, feed.imageURL)
        pageURL = Self.first(result?.pageURL)
        directoryID = Self.first(result?.directoryID)
        directoryArtistID = Self.first(result?.directoryArtistID)
        language = Self.first(feed.language)
        isExplicit = (result?.isExplicit ?? false) || feed.isExplicit
        type = Self.first(feed.type) ?? "episodic"
        self.fetchesNewEpisodes = fetchesNewEpisodes
    }

    private static func first(_ candidates: String?...) -> String? {
        candidates.compactMap { $0 }.first { !$0.isEmpty }
    }
}

/// A cover in the Add a podcast sheet, before the listener's server has a
/// copy of it.
///
/// **The one thing in the app fetched from somewhere that is not the
/// listener's server** (the developer's decision, 2026-11-15: the sheet
/// without real covers "does NOT look good at all"). So it is one rule in
/// one place, and narrow: HTTPS only, which is all App Transport Security
/// lets through anyway, and nothing else about the listener goes with it.
/// The privacy page and Help say that this screen does this.
public enum PodcastArtwork {
    public static func url(_ address: String?) -> URL? {
        guard let address, let url = URL(string: address),
              url.scheme?.lowercased() == "https", let host = url.host(), !host.isEmpty else { return nil }
        return url
    }
}

/// The folder a new show is kept in on the server.
///
/// **Audiobookshelf's own rule, copied** (`$sanitizeFilename` in its web
/// client, `init.client.js`): the server makes whatever folder it is given,
/// refuses one outside the library's, and its own page names the folder
/// this way. A show added from QuietCast must land where the same show added
/// from the server's page would, or the two would be one show in two folders.
public enum PodcastFolder {

    /// `folder` + "/" + the title made safe, or nil when nothing of the
    /// title survives: sent as it is, that would be the library's folder
    /// itself.
    public static func path(in folder: String, forShowTitled title: String) -> String? {
        let name = safeName(title)
        guard !name.isEmpty, !folder.isEmpty else { return nil }
        return folder.hasSuffix("/") ? folder + name : folder + "/" + name
    }

    /// A title as a folder name. Each step is a line of the original, in
    /// its order, because the order shows: the first colon becomes " - "
    /// before the rest are dropped, and trailing dots and spaces go before
    /// runs of white space are closed up.
    public static func safeName(_ title: String) -> String {
        var scalars = Array(title.unicodeScalars)

        // .replace(':', ' - '): the first colon only.
        if let colon = scalars.firstIndex(of: ":") {
            scalars.replaceSubrange(colon...colon, with: Array(" - ".unicodeScalars))
        }
        // illegalRe, controlRe and lineBreaks.
        scalars.removeAll { illegal.contains($0) || isControl($0) }

        var name = String(String.UnicodeScalarView(scalars))
        // reservedRe: a name that is only dots.
        if !name.isEmpty, name.allSatisfy({ $0 == "." }) { name = "" }
        // windowsReservedRe: CON, PRN, AUX, NUL, COM1, LPT1, alone or with
        // an extension.
        if isWindowsReserved(name) { name = "" }
        // windowsTrailingRe: dots and spaces at the end.
        while let last = name.last, last == "." || last == " " { name.removeLast() }
        // /\s+/g to one space.
        name = collapsingWhiteSpace(name)

        return limited(name)
    }

    private static let illegal: Set<Unicode.Scalar> = ["/", "?", "<", ">", "\\", ":", "*", "|", "\""]

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value <= 0x1F || (0x80...0x9F).contains(scalar.value)
    }

    private static func isWindowsReserved(_ name: String) -> Bool {
        let stem = name.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map { $0.lowercased() } ?? ""
        if ["con", "prn", "aux", "nul"].contains(stem) { return true }
        guard stem.count == 4, stem.hasPrefix("com") || stem.hasPrefix("lpt") else { return false }
        return stem.last.map { $0.isASCII && $0.isNumber } ?? false
    }

    /// JavaScript's `\s`, less the control characters already removed.
    private static func isWhiteSpace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF: true
        default: false
        }
    }

    private static func collapsingWhiteSpace(_ name: String) -> String {
        var out = String.UnicodeScalarView()
        var inRun = false
        for scalar in name.unicodeScalars {
            if isWhiteSpace(scalar) {
                if !inRun { out.append(" ") }
                inRun = true
            } else {
                out.append(scalar)
                inRun = false
            }
        }
        return String(out)
    }

    /// At most 255 bytes of UTF-16, the extension kept: most file systems
    /// count a name in bytes.
    private static func limited(_ name: String) -> String {
        let maximum = 255
        let (stem, ext) = splitExtension(name)
        let extBytes = ext.utf16.count * 2
        guard stem.utf16.count * 2 + extBytes > maximum else { return name }

        var kept = String.UnicodeScalarView()
        var bytes = 0
        for scalar in stem.unicodeScalars {
            bytes += UTF16.width(scalar) * 2
            if bytes > maximum - extBytes { break }
            kept.append(scalar)
        }
        return String(kept).trimmingCharacters(in: .whitespacesAndNewlines) + ext
    }

    /// Node's `Path.extname`: from the last dot, unless that dot starts the
    /// name or ends it with nothing before it.
    private static func splitExtension(_ name: String) -> (stem: String, ext: String) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex,
              name[..<dot].contains(where: { $0 != "." }) else { return (name, "") }
        return (String(name[..<dot]), String(name[dot...]))
    }
}

/// Whether a show found in the directory is one the library already has.
public enum PodcastMatching {
    /// By the directory's id where both have one, else by title, whatever
    /// its capitals: the rule Audiobookshelf's own search page marks a result
    /// by, so the two agree about what "already here" means.
    public static func subscribed(_ result: PodcastDirectoryResult, among shows: [SubscribedPodcast]) -> SubscribedPodcast? {
        if let id = result.directoryID, !id.isEmpty,
           let match = shows.first(where: { $0.directoryID == id }) {
            return match
        }
        let title = result.title.lowercased()
        return shows.first { $0.title.lowercased() == title }
    }

    /// The feed address in what was typed, when it is one: a search field
    /// that is given a link reads that feed rather than searching for it.
    public static func feedURL(in text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains(" "), let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host(), !host.isEmpty else { return nil }
        return url
    }
}
