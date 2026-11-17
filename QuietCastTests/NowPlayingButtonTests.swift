#if canImport(CarPlay)
import CarPlay
import Testing
@testable import QuietCast
@testable import QuietCastCore

/// C9: the car's shuffle and repeat buttons flickered. First because every
/// press replaced the buttons outright and every value was written again;
/// then, with all of that stopped, because the system's own shuffle and
/// repeat buttons hold no state and were redrawn unlit on every play and
/// pause. They are image buttons now, with their lit state their own.
@MainActor
struct NowPlayingButtonTests {

    private final class FakeTemplate: NowPlayingButtonHost {
        var writes = 0
        var isUpNextButtonEnabled = false { didSet { writes += 1 } }
        var upNextTitle = "" { didSet { writes += 1 } }
        var isAlbumArtistButtonEnabled = true { didSet { writes += 1 } }
        var replacements = 0
        func updateNowPlayingButtons(_ buttons: [CPNowPlayingButton]) { replacements += 1 }
    }

    private final class Delegate: CarPlayNowPlayingDelegate {
        func toggleShuffle() {}
        func cycleRepeat() {}
        func cycleSpeed() {}
        func jumpToQueueSlot(at entryIndex: Int) {}
    }

    @Test("Presses that change no button leave the buttons alone")
    func unchangedButtonsAreNotReplaced() {
        let template = FakeTemplate()
        let controller = TestPlayback.controller()
        let delegate = Delegate()

        for _ in 0..<3 {
            CarPlayTemplates.configure(template, for: controller, delegate: delegate)
        }
        #expect(template.replacements == 1)
        #expect(template.isAlbumArtistButtonEnabled == false, "the rest is still applied every time")
    }

    @Test("Nothing unchanged is written to the car again")
    func unchangedValuesAreNotRewritten() {
        let template = FakeTemplate()
        let controller = TestPlayback.controller()
        let delegate = Delegate()

        CarPlayTemplates.configure(template, for: controller, delegate: delegate)
        let first = template.writes
        CarPlayTemplates.configure(template, for: controller, delegate: delegate)
        CarPlayTemplates.configure(template, for: controller, delegate: delegate)
        #expect(first > 0)
        #expect(template.writes == first, "each write redraws the car's Now Playing")
    }

    @Test("A new coordinator gets buttons that call it")
    func newDelegateReplacesButtons() {
        let template = FakeTemplate()
        let controller = TestPlayback.controller()
        let first = Delegate()
        let second = Delegate()

        CarPlayTemplates.configure(template, for: controller, delegate: first)
        CarPlayTemplates.configure(template, for: controller, delegate: second)
        #expect(template.replacements == 2)
    }

    /// The fourth round of C9. The system's shuffle and repeat buttons held
    /// no state of their own, so each time the car redrew Now Playing, on
    /// every play and pause, it drew them unlit until the reported state
    /// arrived: shuffle went dark for about 150 milliseconds in the
    /// developer's recording, with nothing written by the app at all. Image
    /// buttons carry their lit state themselves.
    @Test("Shuffle and repeat carry their own lit state")
    func buttonsCarryTheirState() {
        let delegate = Delegate()
        let lit = CarPlayTemplates.buttons(
            for: .init(layout: .music, shuffled: true, repeatMode: .one),
            delegate: delegate
        )
        #expect(lit.count == 2)
        #expect(lit.allSatisfy { $0 is CPNowPlayingImageButton })
        #expect(lit.map(\.isSelected) == [true, true])

        let unlit = CarPlayTemplates.buttons(
            for: .init(layout: .music, shuffled: false, repeatMode: .off),
            delegate: delegate
        )
        #expect(unlit.map(\.isSelected) == [false, false])
        // Repeat-all and repeat-one are told apart by their symbol, not by
        // the lit state alone.
        let all = CarPlayTemplates.buttons(for: .init(layout: .music, shuffled: false, repeatMode: .all), delegate: delegate)
        let one = CarPlayTemplates.buttons(for: .init(layout: .music, shuffled: false, repeatMode: .one), delegate: delegate)
        let allImage = (all[1] as? CPNowPlayingImageButton)?.image
        let oneImage = (one[1] as? CPNowPlayingImageButton)?.image
        #expect(allImage != nil && oneImage != nil)
        #expect(allImage?.pngData() != oneImage?.pngData())
    }

    @Test("Play, pause and a new track leave the buttons alone; a change of shuffle or repeat replaces them once")
    func onlyAChangeOfModeReplacesTheButtons() {
        let template = FakeTemplate()
        let delegate = Delegate()
        let off = CarPlayTemplates.ButtonState(layout: .music, shuffled: false, repeatMode: .off)

        for item in ["track-1", "track-1", "track-2"] {
            CarPlayTemplates.configure(template, state: off, hasUpNext: true, item: item, delegate: delegate)
        }
        #expect(template.replacements == 1)

        let shuffled = CarPlayTemplates.ButtonState(layout: .music, shuffled: true, repeatMode: .off)
        CarPlayTemplates.configure(template, state: shuffled, hasUpNext: true, item: "track-2", delegate: delegate)
        CarPlayTemplates.configure(template, state: shuffled, hasUpNext: true, item: "track-3", delegate: delegate)
        #expect(template.replacements == 2)

        let repeating = CarPlayTemplates.ButtonState(layout: .music, shuffled: true, repeatMode: .all)
        CarPlayTemplates.configure(template, state: repeating, hasUpNext: true, item: "track-3", delegate: delegate)
        #expect(template.replacements == 3)
    }

    @Test("A mode changing under a book is no reason to redraw")
    func modesDoNotMatterForSpokenWord() {
        #expect(
            CarPlayTemplates.ButtonState(layout: .spokenWord, shuffled: true, repeatMode: .all)
                == CarPlayTemplates.ButtonState(layout: .spokenWord, shuffled: false, repeatMode: .off)
        )
        #expect(
            CarPlayTemplates.ButtonState(layout: .music, shuffled: true, repeatMode: .off)
                != CarPlayTemplates.ButtonState(layout: .music, shuffled: false, repeatMode: .off)
        )
    }

    @Test("Speed for spoken word, shuffle and repeat for music, nothing when empty")
    func layoutFollowsTheKind() {
        #expect(CarPlayTemplates.ButtonLayout(nil) == .none)
        #expect(CarPlayTemplates.ButtonLayout(.audiobook) == .spokenWord)
        #expect(CarPlayTemplates.ButtonLayout(.podcast) == .spokenWord)
        #expect(CarPlayTemplates.ButtonLayout(.music) == .music)
    }
}
/// The titles on a tab's list started at a different place on every row,
/// because the car sets a small image at its own width and the symbols differ
/// (seen in the CarPlay simulator, 19 Oct 2026). Each is drawn on one square.
@MainActor
struct CarRowSymbolTests {

    private var names: [String] {
        let categories = CarPlayTab.allCases.flatMap { CarPlayContent.categories(for: $0).map(\.symbolName) }
        return Array(Set(categories + CarPlayListAction.allCases.map(\.symbolName))).sorted()
    }

    @Test("Every row symbol in the car is drawn on the same square")
    func oneSquare() throws {
        #expect(names.count > 5)
        for name in names {
            let image = try #require(CarPlayTemplates.rowSymbol(name), "\(name)")
            let side = CarPlayTemplates.rowSymbolSide
            #expect(image.size == CGSize(width: side, height: side), "\(name): \(image.size)")
        }
    }

    @Test("No row symbol is shrunk to fit the square")
    func noneShrunk() throws {
        for name in names {
            let natural = try #require(UIImage(systemName: name, compatibleWith: CarPlayTemplates.carTraits)).size
            #expect(max(natural.width, natural.height) <= CarPlayTemplates.rowSymbolSide, "\(name): \(natural)")
        }
    }
}
#endif
