import Foundation

public enum ServerKind: String, Codable, Sendable, CaseIterable, Hashable {
    case navidrome
    case audiobookshelf

    public var displayName: String {
        switch self {
        case .navidrome: "Navidrome"
        case .audiobookshelf: "Audiobookshelf"
        }
    }

    /// What this server is the source of truth for.
    ///
    /// Podcasts come from Audiobookshelf, not Navidrome — settled in the plan,
    /// because ABS gives real per-episode progress sync and Subsonic does not.
    /// The port the server listens on as it is installed: what an address
    /// at home most often ends in. One place, for the example in the At home
    /// field and for the address suggested there (`HomeAddressAdvice`).
    public var usualPort: Int {
        switch self {
        case .navidrome: 4533
        case .audiobookshelf: 13378
        }
    }

    public var providedKinds: [MediaKind] {
        switch self {
        case .navidrome: [.music]
        case .audiobookshelf: [.audiobook, .podcast]
        }
    }
}

/// What a given server can actually do.
///
/// This type exists to keep the UI honest about a real asymmetry: **Navidrome
/// has no per-track resume position.** Subsonic offers `scrobble`, which records
/// that you played something, not where you stopped. Audiobookshelf has genuine
/// two-way progress sync.
///
/// So rather than pretending both servers behave alike and quietly losing a
/// user's place, the capability is explicit and the UI branches on it: music
/// resume is local-only, while play counts and favourites still sync.
public struct ServerCapabilities: Hashable, Codable, Sendable {
    /// The server stores and returns a playback position per item.
    /// Audiobookshelf: yes. Navidrome: no.
    public let syncsResumePosition: Bool
    /// The server can record that an item was played, without a position.
    public let recordsPlayCounts: Bool
    /// The server can re-encode on the fly, so a quality setting is meaningful.
    public let supportsTranscoding: Bool
    /// User-created marks within an item, stored server-side.
    public let supportsBookmarks: Bool
    /// Stars, hearts, favourites — whatever the server calls them.
    public let supportsFavourites: Bool
    /// Playlists can be created, and tracks added to or removed from them,
    /// with the change visible to every other client. Distinct from
    /// `supportsPlaylists`, which was deleted along with three other flags
    /// nothing read: reading playlists is gated by whether the server provides
    /// music at all.
    public let supportsPlaylistEditing: Bool
    /// This account may add a podcast to the server (1.3 F10): on
    /// Audiobookshelf, its admin. A fact about the *account*, read at every
    /// sign-in, since an admin can change it.
    public let canAddPodcasts: Bool
    /// This account may remove one: Audiobookshelf's delete permission.
    public let canRemovePodcasts: Bool
    /// What the server called itself — the Subsonic envelope's `type`, or `nil`
    /// for a server that does not say. Diagnostic only: the behaviour above is
    /// decided by the protocol version, not by the name.
    public let serverType: String?
    /// The server's own build version, as it reported it. Diagnostic.
    public let serverVersion: String?
    /// OpenSubsonic extensions the server advertised, for adapter-specific
    /// behaviour that has no cross-server meaning.
    public let extensions: Set<String>

    public init(
        syncsResumePosition: Bool,
        recordsPlayCounts: Bool,
        supportsTranscoding: Bool,
        supportsBookmarks: Bool,
        supportsFavourites: Bool,
        supportsPlaylistEditing: Bool,
        canAddPodcasts: Bool = false,
        canRemovePodcasts: Bool = false,
        serverType: String? = nil,
        serverVersion: String? = nil,
        extensions: Set<String> = []
    ) {
        self.syncsResumePosition = syncsResumePosition
        self.recordsPlayCounts = recordsPlayCounts
        self.supportsTranscoding = supportsTranscoding
        self.supportsBookmarks = supportsBookmarks
        self.supportsFavourites = supportsFavourites
        self.supportsPlaylistEditing = supportsPlaylistEditing
        self.canAddPodcasts = canAddPodcasts
        self.canRemovePodcasts = canRemovePodcasts
        self.serverType = serverType
        self.serverVersion = serverVersion
        self.extensions = extensions
    }

    /// Baseline Subsonic. `syncsResumePosition` is `false` and that is the
    /// single most consequential field in this file.
    /// A Subsonic-speaking server, described by **what it said it is**.
    ///
    /// The name is historical: any Subsonic implementation reaches this, which
    /// is exactly the problem it now takes parameters to solve. `authenticate()`
    /// carried a comment saying a server identifying itself as something other
    /// than Navidrome "will mostly work, so this is not fatal, but capabilities
    /// may be wrong" — and then never read `type`, so Gonic, Ampache, Astiga and
    /// LMS all received this struct verbatim, `supportsPlaylistEditing: true`
    /// included, on nothing but the adapter's own class name.
    ///
    /// - Parameters:
    ///   - serverType: the envelope's `type`, e.g. `navidrome`. Diagnostic.
    ///   - protocolVersion: the envelope's `version` — the Subsonic protocol
    ///     level, which is what actually decides `supportsPlaylistEditing`.
    ///     See `SubsonicVersion`.
    public static func navidrome(
        serverType: String? = nil,
        protocolVersion: String? = nil,
        serverVersion: String? = nil,
        extensions: Set<String> = []
    ) -> ServerCapabilities {
        ServerCapabilities(
            syncsResumePosition: false,
            recordsPlayCounts: true,
            supportsTranscoding: true,
            supportsBookmarks: false,
            supportsFavourites: true,
            supportsPlaylistEditing: SubsonicVersion.supportsPlaylistEditing(protocolVersion),
            serverType: serverType,
            serverVersion: serverVersion,
            extensions: extensions
        )
    }

    public static func audiobookshelf(
        canAddPodcasts: Bool = false,
        canRemovePodcasts: Bool = false
    ) -> ServerCapabilities {
        ServerCapabilities(
            syncsResumePosition: true,
            recordsPlayCounts: true,
            supportsTranscoding: false,
            supportsBookmarks: true,
            supportsFavourites: false,
            supportsPlaylistEditing: false,
            canAddPodcasts: canAddPodcasts,
            canRemovePodcasts: canRemovePodcasts
        )
    }

    /// Whether positions for this kind are worth queueing, decided without a
    /// live connection.
    ///
    /// This matters for offline listening: if the decision depended on a
    /// connected server, a position recorded on a plane would never be marked as
    /// owed, and would silently fail to reach the server on landing. Which
    /// server owns a kind is a fixed property, so it can be answered offline.
    public static func syncsResumePosition(for kind: MediaKind) -> Bool {
        guard kind.resumesPosition else { return false }
        guard let owner = ServerKind.allCases.first(where: { $0.providedKinds.contains(kind) })
        else { return false }

        return switch owner {
        case .audiobookshelf: true
        // Subsonic has no per-track resume position at all.
        case .navidrome: false
        }
    }

    /// Whether a resume position for this kind survives leaving the device.
    ///
    /// Call this rather than reading `syncsResumePosition` directly — music is
    /// local-only even on a server that could sync it, because nobody resumes a
    /// three-minute song.
    public func resumePositionIsShared(for kind: MediaKind) -> Bool {
        kind.resumesPosition && syncsResumePosition
    }
}
