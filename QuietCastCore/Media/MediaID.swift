import Foundation

/// What kind of thing a `MediaID` points at.
///
/// These are three genuinely different domains, not three labels on one type:
/// they have different browse hierarchies, different progress semantics, and
/// different transport controls. The plan deliberately resists collapsing them
/// into a universal `Track`.
public enum MediaKind: String, Codable, Sendable, CaseIterable, Hashable {
    case music
    case audiobook
    case podcast

    /// Whether the user's position in this kind is worth remembering.
    ///
    /// Music is not: nobody resumes a three-minute song. Books and podcasts are,
    /// and it is the whole point of the app for them.
    public var resumesPosition: Bool {
        switch self {
        case .music: false
        case .audiobook, .podcast: true
        }
    }

    /// Books and podcasts get skip/speed/chapter controls; music gets transport.
    public var isSpokenWord: Bool {
        switch self {
        case .music: false
        case .audiobook, .podcast: true
        }
    }
}

/// Identity for anything playable, across any server.
///
/// Replaces the RSS-era `UUID`. Server IDs are opaque strings we do not own —
/// Subsonic hands out things like `tr-1234`, Audiobookshelf uses UUIDs of its
/// own — so identity has to carry the server it came from, or two servers with
/// colliding IDs would silently alias.
///
/// `subID` is the second axis: an Audiobookshelf podcast episode is identified
/// by *both* its library item and its episode. Music tracks and audiobooks leave
/// it `nil`.
public struct MediaID: Hashable, Codable, Sendable {
    /// **`var` for exactly one purpose**: `onServer(_:)` below, which re-files
    /// an id whose server identity no longer exists. Everything else should
    /// treat this as fixed — it is the first field of the key downloads,
    /// positions and saved queues are all stored under, and changing it
    /// anywhere but in a migration is how a listener's library goes missing.
    /// See `DownloadStore.adoptOrphanedServerIdentities` and §3.53.
    public var serverID: UUID
    public let kind: MediaKind
    public let remoteID: String
    public let subID: String?

    public init(serverID: UUID, kind: MediaKind, remoteID: String, subID: String? = nil) {
        self.serverID = serverID
        self.kind = kind
        self.remoteID = remoteID
        self.subID = subID
    }

    /// The same item, addressed through a server whose local id has changed.
    ///
    /// A memberwise copy with one field replaced, not a rebuild: every
    /// hand-written copy in this project has eventually dropped a field added
    /// after it was written, and this one would be dropping part of an
    /// identity.
    public func onServer(_ replacement: UUID) -> MediaID {
        var copy = self
        copy.serverID = replacement
        return copy
    }
}

// MARK: - String encoding

extension MediaID: CustomStringConvertible, LosslessStringConvertible {

    /// A reversible string form, for cache keys and download folder names.
    ///
    /// Fields are joined with `|`. Because a server ID may legitimately contain
    /// that character, `\` and `|` are escaped inside each field — so the
    /// round-trip holds for arbitrary server IDs rather than only the well-behaved
    /// ones. A `nil` `subID` is distinguishable from an empty one.
    public var description: String {
        let fields = [
            serverID.uuidString,
            kind.rawValue,
            Self.escape(remoteID),
            subID.map { "1" + Self.escape($0) } ?? "0"
        ]
        return fields.joined(separator: "|")
    }

    public init?(_ description: String) {
        let fields = Self.split(description)
        guard fields.count == 4,
              let serverID = UUID(uuidString: fields[0]),
              let kind = MediaKind(rawValue: fields[1])
        else { return nil }

        let subField = fields[3]
        let subID: String?
        switch subField.first {
        case "0" where subField.count == 1:
            subID = nil
        case "1":
            subID = Self.unescape(String(subField.dropFirst()))
        default:
            return nil
        }

        self.init(
            serverID: serverID,
            kind: kind,
            remoteID: Self.unescape(fields[2]),
            subID: subID
        )
    }

    private static func escape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "|", with: "\\|")
    }

    private static func unescape(_ value: String) -> String {
        var result = ""
        result.reserveCapacity(value.count)
        var escaping = false
        for character in value {
            if escaping {
                result.append(character)
                escaping = false
            } else if character == "\\" {
                escaping = true
            } else {
                result.append(character)
            }
        }
        return result
    }

    /// Splits on unescaped `|` only.
    private static func split(_ value: String) -> [String] {
        var fields: [String] = []
        var current = ""
        var escaping = false
        for character in value {
            if escaping {
                current.append(character)
                escaping = false
            } else if character == "\\" {
                current.append(character)
                escaping = true
            } else if character == "|" {
                fields.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        fields.append(current)
        return fields
    }
}

/// Mirror of the app's `QuietAccent`, so `QuietCastCore` can express which
/// accent a section uses without importing SwiftUI.
public enum QuietAccentKind: String, Sendable {
    case music
    case audiobook
    case podcast
}

extension MediaKind {
    /// What a collection of this kind is called: "Music", "Audiobooks",
    /// "Podcasts".
    ///
    /// Library, Search and Downloads each carried their own copy of this
    /// table as plain English literals, so all three section headings read
    /// English in every language. One copy, localised.
    public var collectionTitle: String {
        switch self {
        case .music: CoreStrings.text("Music")
        case .audiobook: CoreStrings.text("Audiobooks")
        case .podcast: CoreStrings.text("Podcasts")
        }
    }
}
