import Foundation
import QuietCastCore
import UIKit
import WidgetKit

/// Keeps the widgets' snapshot up to date, and answers a tap on one (1.3 F6).
///
/// What the widgets show is Core's (`WidgetPublisher`); this writes it, with
/// the covers, into the folder the widget extension can read, and tells
/// WidgetKit to redraw. Written when something changes that a widget shows:
/// what is loaded, whether it is playing, and on the way to the background,
/// which is when a widget is next looked at.
///
/// **A build without the App Group writes nothing and breaks nothing**: the
/// shared folder is nil there (an unsigned build, as the unit tests are),
/// and the widgets say there is nothing to carry on with.
@MainActor
final class WidgetBridge {
    private let services: AppServices
    private var observer: UUID?
    private var pending: Task<Void, Never>?

    init(services: AppServices) {
        self.services = services
    }

    func start() {
        observer = services.observePlayback { [weak self] _ in self?.publish() }
        watchTransport()
        publish()
    }

    /// Playing or paused, re-armed each time it changes.
    private func watchTransport() {
        withObservationTracking {
            _ = services.player.isPlaying
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.publish()
                self?.watchTransport()
            }
        }
    }

    /// Writes soon, once: an item change and its play state arrive together,
    /// and each write asks the system to redraw every widget.
    func publish() {
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            await self?.write()
        }
    }

    private func write() async {
        guard let directory = WidgetSnapshot.sharedDirectory else { return }
        let player = services.player
        let saved = services.lastPlayed.resumables

        // A cover per thing shown, written once and kept.
        var wanted: [MediaID: ArtworkRef] = [:]
        for snapshot in saved { if let entry = snapshot.current { wanted[entry.id] = entry.artwork } }
        if let item = player.item { wanted[item.id] = item.artwork }
        var covers: [MediaID: String] = [:]
        for (id, artwork) in wanted {
            let name = WidgetPublisher.coverFileName(for: id)
            let file = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: file.path) {
                covers[id] = name
            } else if let data = await coverData(artwork, for: id), (try? data.write(to: file, options: .atomic)) != nil {
                covers[id] = name
            }
        }

        var snapshot = WidgetPublisher.snapshot(
            snapshots: saved,
            progress: { [services] in services.progress.progress(for: $0) },
            loaded: player.item.map { ($0, player.itemTime, player.duration) },
            isPlaying: player.isPlaying,
            coverFile: { covers[$0] }
        )
        snapshot.writtenAt = Date()
        snapshot.speed = player.speed.rawValue
        guard (try? snapshot.write(to: directory)) != nil else { return }
        removeUnusedCovers(in: directory, keeping: Set(covers.values))
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// A cover as a small JPEG: a widget has little memory, and the system
    /// refuses to draw an image much larger than the widget itself.
    private func coverData(_ artwork: ArtworkRef, for id: MediaID) async -> Data? {
        let url: URL? = if case .none = artwork {
            services.downloads.manifest(for: id)?.displayArtworkURL
        } else {
            await services.servers.artworkURL(for: artwork, size: 600)
        }
        guard let url, let image = try? await ArtworkCache.shared.image(for: url, maxPixelSize: 480) else { return nil }
        return image.jpegData(compressionQuality: 0.8)
    }

    private func removeUnusedCovers(in directory: URL, keeping names: Set<String>) {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for file in files where file.hasPrefix("cover-") && !names.contains(file) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(file))
        }
    }

    /// A tap on a widget: carry on with that kind's queue. The listener
    /// asked, so this is `AppServices.resume(_:)`, the same call Home's
    /// Continue listening card makes. False for a URL that is not a widget's.
    @discardableResult
    func open(_ url: URL) -> Bool {
        guard let name = WidgetSnapshot.resumeKind(from: url), let kind = MediaKind(rawValue: name) else { return false }
        guard let snapshot = services.lastPlayed.snapshot(for: kind) else { return true }
        Task { [services] in await services.resume(snapshot) }
        return true
    }
}
