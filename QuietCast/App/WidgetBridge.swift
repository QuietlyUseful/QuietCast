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
    /// The folder the widgets read. The App Group's, but for a test.
    private let directory: URL?
    private let files = WidgetFiles()
    /// Called after each write that got as far as asking for a redraw.
    var onWritten: (() -> Void)?

    init(services: AppServices, directory: URL? = WidgetSnapshot.sharedDirectory) {
        self.services = services
        self.directory = directory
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
    ///
    /// **One write at a time, in the order they were asked for.** A write
    /// suspends now (its files are another actor's), so the one before it is
    /// waited for: left to overlap, an older write's tidying deleted the
    /// cover a newer one had just installed and was about to name.
    func publish() {
        pending?.cancel()
        let before = pending
        pending = Task { [weak self] in
            await before?.value
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            await self?.write()
        }
    }

    /// For a test: until the write asked for last has finished or given up.
    func settled() async {
        await pending?.value
    }

    /// **Nothing here touches a file or encodes a picture on the main
    /// actor** (1.4, FI3): it did all of it, once for each new item, as the
    /// item started. What must be read here is read here (the player, the
    /// saved queues, places); each step with a file is `WidgetFiles`'s, and
    /// awaited in turn, so the order is the one it always was: every cover
    /// installed, then the snapshot that names them, then the covers nothing
    /// names deleted, then the redraw.
    private func write() async {
        guard let directory else { return }
        let player = services.player
        let saved = services.lastPlayed.resumables

        // A cover per thing shown, written once and kept.
        var wanted: [MediaID: ArtworkRef] = [:]
        for snapshot in saved { if let entry = snapshot.current { wanted[entry.id] = entry.artwork } }
        if let item = player.item { wanted[item.id] = item.artwork }
        var covers: [MediaID: String] = [:]
        for (id, artwork) in wanted {
            let name = WidgetPublisher.coverFileName(for: id)
            if await files.has(name, in: directory) {
                covers[id] = name
            } else if let image = await coverImage(artwork, for: id), await files.install(image, as: name, in: directory) {
                covers[id] = name
            }
        }
        // Superseded while the covers were fetched: the write that replaced
        // this one publishes, and this one must not publish over it.
        guard !Task.isCancelled else { return }

        var snapshot = WidgetPublisher.snapshot(
            snapshots: saved,
            progress: { [services] in services.progress.progress(for: $0) },
            loaded: player.item.map { ($0, player.itemTime, player.duration) },
            isPlaying: player.isPlaying,
            coverFile: { covers[$0] }
        )
        snapshot.writtenAt = Date()
        snapshot.speed = player.speed.rawValue
        guard await files.write(snapshot, to: directory) else { return }
        await files.removeUnusedCovers(in: directory, keeping: Set(covers.values))
        WidgetCenter.shared.reloadAllTimelines()
        onWritten?()
    }

    /// A cover, decoded small: a widget has little memory, and the system
    /// refuses to draw an image much larger than the widget itself. **Not
    /// encoded here**: that is `WidgetFiles.install`, off the main actor.
    private func coverImage(_ artwork: ArtworkRef, for id: MediaID) async -> UIImage? {
        let url: URL? = if case .none = artwork {
            services.downloads.manifest(for: id)?.displayArtworkURL
        } else {
            await services.servers.artworkURL(for: artwork, size: 600)
        }
        guard let url else { return nil }
        return try? await ArtworkCache.shared.image(for: url, maxPixelSize: 480)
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

/// The widget folder's files, off the main actor: looked for, encoded and
/// written, listed and deleted (1.4, FI3).
///
/// An actor, so its steps run one at a time in the order `WidgetBridge`
/// awaits them, on no thread the interface is drawn from.
actor WidgetFiles {
    func has(_ name: String, in directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path)
    }

    /// Encodes `image` as a small JPEG and writes it. The encode is the
    /// cost, and it is here, not before the hop.
    func install(_ image: UIImage, as name: String, in directory: URL) -> Bool {
        guard let data = image.jpegData(compressionQuality: 0.8) else { return false }
        return (try? data.write(to: directory.appendingPathComponent(name), options: .atomic)) != nil
    }

    func write(_ snapshot: WidgetSnapshot, to directory: URL) -> Bool {
        (try? snapshot.write(to: directory)) != nil
    }

    func removeUnusedCovers(in directory: URL, keeping names: Set<String>) {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for file in files where file.hasPrefix("cover-") && !names.contains(file) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(file))
        }
    }
}
