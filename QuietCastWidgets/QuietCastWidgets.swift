import SwiftUI
import UIKit
import WidgetKit

/// QuietCast's widgets (1.3 F6): Continue listening, and Now Playing.
///
/// Both draw `WidgetSnapshot`, a small file the app writes into the folder
/// the two share. Nothing here asks a server anything, so a widget draws with
/// no signal and costs no request; and nothing here plays audio. A tap opens
/// the app, which carries on with what was tapped.
@main
struct QuietCastWidgetBundle: WidgetBundle {
    var body: some Widget {
        ContinueListeningWidget()
        NowPlayingWidget()
    }
}

// MARK: - Timeline

struct SnapshotEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
    let directory: URL?
}

/// One entry, replaced when the app says something changed
/// (`WidgetCenter.reloadAllTimelines`). A bar that moves while something
/// plays is drawn over a stretch of clock time, so it needs no entries of
/// its own.
struct SnapshotProvider: TimelineProvider {
    func placeholder(in context: Context) -> SnapshotEntry {
        SnapshotEntry(date: Date(), snapshot: WidgetSnapshot(), directory: nil)
    }

    func getSnapshot(in context: Context, completion: @escaping (SnapshotEntry) -> Void) {
        completion(current())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<SnapshotEntry>) -> Void) {
        completion(Timeline(entries: [current()], policy: .never))
    }

    private func current() -> SnapshotEntry {
        let directory = WidgetSnapshot.sharedDirectory
        return SnapshotEntry(date: Date(), snapshot: WidgetSnapshot.load(from: directory), directory: directory)
    }
}

// MARK: - Continue listening

struct ContinueListeningWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetSnapshot.continueKind, provider: SnapshotProvider()) { entry in
            ContinueListeningView(entry: entry)
                .containerBackground(.background, for: .widget)
        }
        .configurationDisplayName("Continue listening")
        .description("Pick up the book, podcast or album you were last listening to.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct ContinueListeningView: View {
    let entry: SnapshotEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        let items = entry.snapshot.continueListening
        if items.isEmpty {
            EmptyWidgetView()
        } else if family == .systemSmall {
            // One item, and the whole widget is its link.
            ItemTile(item: items[0], directory: entry.directory, coverSide: 76)
                .widgetURL(items[0].url)
        } else {
            HStack(alignment: .top, spacing: 12) {
                ForEach(items.prefix(3)) { item in
                    Link(destination: item.url) {
                        ItemTile(item: item, directory: entry.directory, coverSide: 76)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

/// A cover, a title, and how much is left or who it is by.
struct ItemTile: View {
    let item: WidgetSnapshot.Item
    let directory: URL?
    let coverSide: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            CoverView(item: item, directory: directory)
                .frame(width: coverSide, height: coverSide)
            Text(verbatim: item.title)
                .font(.caption.weight(.semibold))
                .lineLimit(2)
            DetailLine(item: item)
        }
        .accessibilityElement(children: .combine)
    }
}

/// "8 min left" for something part way through, else who it is by.
struct DetailLine: View {
    let item: WidgetSnapshot.Item

    var body: some View {
        if let left = item.secondsLeft {
            Text("\(Self.length(left)) left")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        } else if let subtitle = item.subtitle, !subtitle.isEmpty {
            Text(verbatim: subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    /// Hours and minutes in the reader's own language. Under a minute is
    /// still something left, and "0 min" reads as finished.
    static func length(_ seconds: Double) -> String {
        Duration.seconds(max(60, seconds.rounded()))
            .formatted(.units(allowed: [.hours, .minutes], width: .narrow))
    }
}

struct CoverView: View {
    let item: WidgetSnapshot.Item
    let directory: URL?

    var body: some View {
        Group {
            if let image = cover {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                // No cover, or not fetched yet: the kind's own symbol.
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(.quaternary)
                    .overlay {
                        Image(systemName: symbol)
                            .font(.title2)
                            .foregroundStyle(.secondary)
                    }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityHidden(true)
    }

    private var cover: UIImage? {
        guard let directory, let name = item.coverFile else { return nil }
        return UIImage(contentsOfFile: directory.appendingPathComponent(name).path)
    }

    private var symbol: String {
        switch item.kind {
        case "audiobook": "book.closed"
        case "podcast": "headphones"
        default: "music.note"
        }
    }
}

struct EmptyWidgetView: View {
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "play.circle")
                .font(.title)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Nothing started yet")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }
}

// MARK: - Now Playing

struct NowPlayingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetSnapshot.nowPlayingKind, provider: SnapshotProvider()) { entry in
            NowPlayingView(entry: entry)
                .containerBackground(.background, for: .widget)
        }
        .configurationDisplayName("Now Playing")
        .description("What is playing, or what you last listened to.")
        .supportedFamilies([.systemSmall, .accessoryRectangular])
    }
}

struct NowPlayingView: View {
    let entry: SnapshotEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        if let item = entry.snapshot.headline {
            Group {
                if family == .accessoryRectangular {
                    lockScreen(item)
                } else {
                    home(item)
                }
            }
            .widgetURL(item.url)
        } else {
            EmptyWidgetView()
        }
    }

    /// Whether `item` is the one playing right now.
    private func isPlaying(_ item: WidgetSnapshot.Item) -> Bool {
        entry.snapshot.isPlaying && entry.snapshot.nowPlaying == item
    }

    private func home(_ item: WidgetSnapshot.Item) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                CoverView(item: item, directory: entry.directory)
                    .frame(width: 64, height: 64)
                Spacer(minLength: 0)
                Image(systemName: isPlaying(item) ? "waveform" : "play.fill")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.tint)
                    .accessibilityLabel(isPlaying(item) ? Text("Playing") : Text("Paused"))
            }
            Text(verbatim: item.title)
                .font(.caption.weight(.semibold))
                .lineLimit(2)
            if let subtitle = item.subtitle, !subtitle.isEmpty {
                Text(verbatim: subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            bar(item)
        }
    }

    private func lockScreen(_ item: WidgetSnapshot.Item) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label {
                Text(verbatim: item.title).lineLimit(1)
            } icon: {
                Image(systemName: isPlaying(item) ? "waveform" : "play.fill")
            }
            .font(.headline)
            if let subtitle = item.subtitle, !subtitle.isEmpty {
                Text(verbatim: subtitle).font(.caption).lineLimit(1)
            }
            bar(item)
        }
    }

    /// How far through: moving by the clock while it plays, still otherwise.
    /// Nothing for music, which keeps no place.
    @ViewBuilder
    private func bar(_ item: WidgetSnapshot.Item) -> some View {
        if isPlaying(item), let interval = entry.snapshot.playingInterval {
            ProgressView(timerInterval: interval, countsDown: false) { EmptyView() } currentValueLabel: { EmptyView() }
                .progressViewStyle(.linear)
        } else if let fraction = item.fraction {
            ProgressView(value: fraction)
                .progressViewStyle(.linear)
                .accessibilityHidden(true)
        }
    }
}
