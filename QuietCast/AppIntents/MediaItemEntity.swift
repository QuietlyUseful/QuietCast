import AppIntents
import QuietCastCore

/// Something in the listener's library Siri can be asked to play by name: an
/// album, a playlist, an artist, a song, a book, a show or an episode.
///
/// The identifier carries the role, id and title (`MediaLookup.identifier`),
/// so a shortcut saved yesterday is rebuilt with no network: Navidrome has no
/// way to look one entry up by id.
///
/// Everything here stays on the device. Siri and Shortcuts read these titles
/// from the app itself; nothing is sent anywhere, so "Data Not Collected" is
/// unchanged (see `docs/quietcast-privacy.md`).
struct MediaItemEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Media"
    static let defaultQuery = MediaItemQuery()

    let id: String
    let title: String
    let detail: String

    init(_ entry: MediaEntry) {
        id = MediaLookup.identifier(for: entry)
        title = entry.title
        detail = SearchLayout.detail(for: entry)
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: "\(detail)")
    }
}

struct MediaItemQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [MediaItemEntity] {
        identifiers.compactMap(MediaLookup.entry(fromIdentifier:)).map(MediaItemEntity.init)
    }

    @MainActor
    func entities(matching string: String) async throws -> [MediaItemEntity] {
        let services = AppServices.shared
        await services.prepareForBackgroundWork()
        let found = await MediaLookup.find(
            string,
            servers: services.servers.serversByKind,
            downloads: services.downloads.manifests
        )
        return found.map(MediaItemEntity.init)
    }

    /// What was playing recently, one entry per saved queue: what Siri and
    /// Shortcuts offer before anything is typed, from disk, with no network.
    @MainActor
    func suggestedEntities() async throws -> [MediaItemEntity] {
        AppServices.shared.lastPlayed.resumables
            .compactMap { $0.entries.indices.contains($0.index) ? $0.entries[$0.index] : nil }
            .map(MediaItemEntity.init)
    }
}
