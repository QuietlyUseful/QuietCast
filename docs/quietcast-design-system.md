# QuietCast: design system

Rewritten 2026-08-10. Every symbol and line reference checked on that date.

The design system lives in `QuietCast/DesignSystem/`. It is **14 files, all
prefixed `Quiet`** (count re-checked 2026-08-20), and it is the only place layout constants, colours, type,
haptics and glass are allowed to be decided. A value chosen at a call site is a
bug in waiting: this project has already had nine corner radii, seven duration
formatters and two placeholders for the same state.

| File | What it owns |
|---|---|
| `QuietColours.swift` | Palette, `QuietAccent` per media kind, adaptive + contrast variants |
| `QuietTypography.swift` | The type scale, all semantic styles |
| `QuietMetrics.swift` | Radii, spacing, artwork edge lengths, screen inset |
| `QuietGlass.swift` | Liquid Glass helpers, the 44pt floor (`quietHitTarget`, `quietMinimumTarget`), `quietCard`, `quietTappableRow` |
| `QuietArtwork.swift` | Cover art, everywhere. One placeholder |
| `QuietScrubber.swift` | The one scrubber, in two forms |
| `QuietFeedback.swift` | `QuietHaptics` vocabulary, `QuietPressStyle` |
| `QuietRoutePicker.swift` | AirPlay / output picker (`AVRoutePickerView`) |
| `QuietMarquee.swift` | The scrolling title label. **Read state-of-the-app §3.23 and §3.55 before touching it**: it is `.fixedSize(horizontal:)` by necessity and that has broken the mini player's layout four times, and its scroll phase is `@State` that outlives the title it was measured for unless `phase(offset:owner:current:distance:)` refuses it. The moving part is `MarqueeTrack`, which takes its phase as a parameter so it can be rendered at a chosen point in the cycle: that seam is the only way to see a marquee frame, and it is what ruled out three wrong diagnoses |
| `QuietSkeleton.swift` | Loading skeletons, `shimmering()` |
| `QuietButtons.swift` | `CompactActionButton` |
| `QuietBadges.swift` | Kind and status badges |
| `QuietEmptyStates.swift` | The shared empty state |
| `QuietEntryMenu.swift` | The long-press menu for any entry |
| `QuietChrome.swift` | Misc chrome helpers |
| `QuietCoverGrid.swift` | The one grid of covers (albums, books, series, artists, authors). Owns the column rule; a view never builds its own `LazyVGrid` of covers. Added 2026-09-26 after two grids were found hard-coding three columns beside `gridMinimum` (forensic audit V3), and `CoverGridTests` now refuses `adaptive(minimum:` in any feature view |

---

## 1. Liquid Glass: the rule that gets broken

**Glass is for the control layer only.**

- **Control layer**: tab bar, mini player, player transport, floating buttons,
  toolbar items. These float *above* content and refract whatever scrolls
  beneath. They have no fixed colour.
- **Content layer**: cards, rows, grid cells, artwork tiles. These *are* the
  content. They stay opaque. Glass on content reads as noise, hurts text
  contrast, and is not what the material is for.

```swift
// Control layer, a circular transport button
Button(action: skip) { Image(systemName: "forward.end.fill") }
    .buttonStyle(.plain)
    .quietGlassControl(in: Circle())

// Control layer, a non-interactive chip (a chapter name)
Text(chapter.title)
    .padding(.horizontal, 12).padding(.vertical, 5)
    .quietGlassControl(interactive: false)

// Content layer, never glass
VStack { … }.quietCard()          // opaque surface + hairline separator
TextField("Password", text: $p).quietWell()   // inset well inside a card
```

### Colour over glass

**Never a fixed hex, and never `.primary` in the tab-view accessory.**

A fixed hex gets no vibrancy treatment and washes out over bright artwork. But
`.primary` inside the bottom accessory resolves *light* in light mode, which
made the mini player's title white on the app's near-white ground, and the whole
bar vanished. Use the adaptive tokens:

```swift
.foregroundStyle(QuietColours.textPrimary)     // near-black light / near-white dark
.foregroundStyle(QuietColours.textSecondary)
```

`QuietColours.adaptive(light:dark:lightContrast:darkContrast:)` supplies the
increased-contrast variants automatically.

---

## 2. Colour

Three accents, **by media kind, never by tab**. Search spans every server, so a
music row can be on screen with Audiobooks selected: answering "what colour is
this" from the tab is how the favourites bug happened.

| Kind | Light | Dark | Symbol |
|---|---|---|---|
| Music | `#1E6CCB` | `#3D8AE8` | `opticaldisc` |
| Audiobook | `#5B4FE0` | `#7D71FF` | `book.closed` |
| Podcast | `#7B34BE` | `#9D4EDD` | `headphones` |

**Hue is never the only signal.** Every surface that colours by kind also carries
that kind's SF Symbol, so the distinction survives colour-blindness. The same
goes for state: shuffle and repeat show a dot under the symbol when on, not
only the accent (state-of-the-app §3.71).

**Every text colour reaches 4.5 to 1** against every ground it is set on, in
light mode and with Increase Contrast in both modes. `PaletteContrastTests`
resolves the real tokens and measures them, so a new value is measured the
moment it is written; the light music blue moved from `#1F6FD0` for this, and
tertiary text, warning and success with it. Dark mode's accents are a
recorded trade, not yet settled: as text on a card, two fall short, and
lightening them takes white on a filled button further below. The cover
wash goes entirely when Increase Contrast is on (`QuietArtworkBackground`).

```swift
let accent = QuietAccent(entry.id.kind)     // from a MediaKind
accent.colour        // adaptive Color
accent.softColour    // .opacity(0.15), for a filled container behind an icon
accent.symbolName
```

**One global tint, set once** at the root (`QuietCastApp.swift:34`):

```swift
RootView().tint(QuietColours.accent)
```

Without it every system control, tab bar selection, filter chips, `.glassProminent`
buttons, the search cancel, takes iOS blue, which sits a few degrees off
`QuietColours.accent` and reads as a mistake.

Semantic tokens: `background`, `surface`, `elevated`, `skeleton`,
`separator`, `textPrimary/Secondary/Tertiary`, `success`, `warning`,
`destructive`.

> `skeleton` exists because the obvious token, `elevated` (`#F7F7FA`), is
> *lighter* than the `#F2F2F7` page ground it was drawn on: placeholders were
> nearly invisible in light mode.

---

## 3. Metrics

```swift
QuietMetrics.screenInset            // 20, every screen's horizontal inset
QuietMetrics.Spacing.tight          // 6
QuietMetrics.Spacing.row            // 12
QuietMetrics.Spacing.section        // 18
QuietMetrics.Spacing.shelf          // 26

QuietMetrics.Radius.small           // 8  , thumbnails, up to ~48pt
QuietMetrics.Radius.medium          // 12 , grid tiles, shelf covers
QuietMetrics.Radius.large           // 18 , headers, player artwork
QuietMetrics.Radius.card            // 16
QuietMetrics.Radius.container       // 22 , matches QuietGlass.containerRadius
QuietMetrics.Radius.forArtwork(edge:)   // proportional; use this

QuietMetrics.Artwork.thumbnail      // 44
QuietMetrics.Artwork.thumbnail(for: typeSize)  // 64 at accessibility sizes
QuietMetrics.Artwork.shelf          // 138
QuietMetrics.Artwork.gridMinimum    // 150, two columns on a phone, not three
QuietMetrics.Artwork.header         // 190
QuietMetrics.Artwork.player         // 320, the now-playing cover, at most
QuietMetrics.Artwork.playerMinimum  // 120, and at least
```

**Radius is proportional to what it rounds.** A 42pt row thumbnail and a 320pt
cover rounding at the same rate makes the same object look like two objects.

**Hit targets are floored at 44pt**, `QuietGlass.minimumHitTarget`, **for
VoiceOver as well as for a finger.** A `.frame(width: 44, height: 44)` round a
symbol takes taps across the square but leaves VoiceOver framing the glyph
alone (state-of-the-app §3.71), so:

```swift
Image(systemName: "shuffle").quietHitTarget()     // 44 square, both kinds of shape
Text("See all").quietMinimumTarget()              // at least 44 each way, layout unchanged
row.quietTappableRow()                            // the whole row, not only what it draws
```

`quietMinimumTarget()` is for a short text button in a row whose height is
not its own to set; it grows the target about its middle without growing the
row. **A grown target takes taps from whatever is under it**: grow it only
where nothing else takes taps, or make two neighbours one target, as the
player's title and artist are (`PlayerTitles`, state-of-the-app §3.72). A `Spacer` in an `HStack` otherwise leaves a dead zone, which is what
`quietTappableRow()` is for.

---

## 4. Artwork: the trap

`QuietArtwork` is built on `Color.clear.aspectRatio(1, contentMode: .fit)`. That
is deliberate: `.aspectRatio` on the *image* resolves against the proposed size,
and a `LazyVGrid` proposes a fixed width with unbounded height, so one portrait
audiobook cover grew its whole grid row. `Color.clear` has no ideal size to fall
back to, so the ratio always resolves from the width.

**The consequence: it has no intrinsic size.** In a grid that is correct. In a
height-constrained `VStack` it becomes the one child with no claim on space, and
it will collapse to **zero height**: silently, with no warning and nothing in
the log. This is exactly what removed the album cover from the music player.

```swift
// Grid: the parent proposes a width, so `edge` may be omitted.
QuietCoverGrid {
    QuietArtwork(url: url, title: entry.title, kind: entry.id.kind,
                 cornerRadius: QuietMetrics.Radius.medium)
}

// VStack, ALWAYS pass an edge.
QuietArtwork(url: url, title: item.title, kind: item.kind,
             edge: artworkEdge, cornerRadius: QuietMetrics.Radius.large)
```

Where an edge must adapt to the screen, compute it: see
`PlayerView.artworkEdge(in:typeSize:)` (`PlayerView.swift:206`), which clamps
between `playerMinimum` and `player` and yields at accessibility text sizes.

**One placeholder**, the title-derived one: a coloured ground with the item's
initial. There used to be two (a title initial from `ArtworkImage`, a kind symbol
from every feature view), and which you saw depended on whether the item had *no*
artwork or artwork that had not loaded: a distinction no listener can see. The
kind-symbol version made a grid of twelve albums twelve identical violet squares.

The initial is two fifths of the cover it is drawn on
(`ArtworkImage.monogramSize`), never one fixed size: at 22 points it was lost
on the header of a page.

`QuietArtwork` also draws: a progress bar across the foot (`progress:`), a
downloaded badge (`isDownloaded:`), and a now-playing waveform (`isPlaying:`).

**Every cover has an edge**: a one point hairline inside its shape, white at a
tenth on the dark page and black at 7% on the light one, about three times
stronger under Increase Contrast. A black cover on the dark page and a white
one on the light page had no shape without it. It belongs to `QuietArtwork`;
do not draw a second one round a cover.

A grid's cells are aligned to the top (`QuietCoverGrid`), so a tile with one
line under its cover does not sit lower than its neighbour with two.

---

## 5. Motion and touch

```swift
QuietHaptics.toggle.play()      // a state the user changed: play/pause, download
QuietHaptics.selection.play()   // picking one of several
QuietHaptics.success.play()
QuietHaptics.failure.play()
QuietHaptics.removal.play()     // destructive
```

**The rule:** haptics fire for state changes the user caused: *not* for
navigation, which the push animation already confirms.

`QuietPressStyle` (`.buttonStyle(.quietPress)` / `.quietPressRow`) keeps plain
rendering, `buttonStyle(.plain)` is used throughout to stop SwiftUI tinting
artwork blue, while putting the press response back. Without it every grid tile,
shelf card and row is visually inert under the finger.

Symbol changes use `.contentTransition(.symbolEffect(.replace))` so play/pause
morphs rather than cutting.

---

## 6. Scrubber

One control, two forms, both in `QuietScrubber.swift`:

- **Plain** (`:130`): a slim capsule with a white thumb. Music, and the chapter
  scrubber.
- **Labelled** (`:152`): the tall bar with a name inside the track. Only where a
  name has nowhere else to go.

Rules learned the hard way:

- **Drag relatively.** `dragFraction` starts from `dragOrigin` (`:78`), not from
  `value.location.x`. Absolute dragging means touching the middle of a
  three-hour chapter throws playback into the middle of it.
- **The track grows under the finger** (`trackHeight`), which is the only
  confirmation the gesture was received.
- **Seek on release**, not on every frame, dragging hammers a streaming server.
- **`detail:` is one short line between the two times** (a book's own place
  while the scrubber spans a chapter). It moves under the times where it
  will not fit, and is its own accessibility element.
- **The accessibility step is proportional**, `min(max(span / 20, 5), 300)`
  (`:122`). A fixed ±15s is 8% of a track and 0.1% of a long chapter.
- **`minimumDistance` matters.** With `0` the scrubber claimed every touch that
  started on it, so scrolling the player scrubbed the book.

---

## 7. Players

Both players share one layout, one cover-sizing calculation, one scrubber, one
transport treatment and one control row. They are two files only because the
*controls* differ, not because the design does.

```
bar         Queue · "Playing from …" · Output · Close
cover       what the bands leave (QuietCoverStack)
titles      PlayerTitles
status      "Streaming" / "Downloaded" · a book's chapter, as text
scrubber    QuietScrubber; a book's own place between the two times
transport   five buttons, the play disc in the middle
actions     at most four, a word under each, the last is More
```

**Five bands under the cover, and a budget of four actions** (1.4, the quiet
player; state-of-the-app §3.118). A band is a kind of thing, not a row: the
actions may be two rows at a large text size. At the accessibility sizes
`PlayerBandStack` tells them the height that is left, and they take two rows
of two with full-size words where that fits and one narrower row of four
where it does not; a word is never put beside its symbol, which made four
rows of it. Which four, and what is behind More, is Core's
(`PlayerActions`); a new action goes into `more` unless it displaces one of
the four for that kind. Nothing is reachable only by a long press. The
volume is in the Output sheet, which the bar opens: the phone's own buttons
set the volume, and a slider was a row of the player spent on a second way
to do it.

- **Music transport:** shuffle · previous · **play** · next · repeat.
- **Spoken transport:** previous chapter · skip back · **play** · skip forward ·
  next chapter, with intervals read from `ListeningSettings` (never hard-coded:
  that is how Settings drifted out of agreement with the buttons).
- **The play button is the kind's accent as a filled disc, white glyph, 72pt**,
  with a `ProgressView` in place of the glyph while `status == .loading`. It was
  neutral glass on a pale wash in one player and a black disc in the other.
- **Skip glyphs are `backward.end.fill` / `forward.end.fill`.** `backward.fill`
  is the *scan* arrow and means rewind.

The row is `PlayerActionsBand` (`PlayerControls.swift`), which draws Core's
answer with `PlayerAction.icon` and `PlayerCaption`. The circles scale with
Dynamic Type via `@ScaledMetric`, so the `ViewThatFits` fallback to two rows
is reachable. A band is marked with `playerBand("player.actions")`: an
accessibility container, which the UI tests measure
(`assertPlayerIsUsable`).

**A sheet that hugs its content** takes its height from
`QuietSheetHeight`, never from its own safe-area insets: those change with
the sheet's height, and a sheet sized from them resizes itself for ever
(§3.120). Content, the window's bottom inset from the presenter, and the
bar from the top inset only, kept at the smallest value seen.

---

## 8. Deliberate overrides of the original mock

The Claude Design project predates iOS 26 and specified a flat dark chrome.
Overridden, with reasons:

1. **Poppins/Inter → the system face.** Fixed pixel sizes do not respond to
   Dynamic Type, and SF Pro carries the optical sizing and tabular figures the
   mock was approximating.
2. **Flat `#12141a` chrome → Liquid Glass**, for anything in the control layer.
3. **24pt icon buttons → 44pt minimum**, per `QuietGlass.minimumHitTarget`.
4. **Nine ad-hoc corner radii → a proportional scale.**
5. **Fixed hex text over chrome → semantic/adaptive colours**, so the system can
   vibrancy-adjust.
6. **A "Done" button on the player → a chevron.** "Done" is what a form says when
   you have finished filling it in; nothing in a player is being confirmed.
7. **Three-column album grid → two.** At three, nine of twelve visible titles
   truncated.

---

## 9. Checklist for a new screen

- [ ] Colours from `QuietColours`; accent from `QuietAccent(kind)`, not the tab
- [ ] Type from `QuietTypography`, no `.font(.system(size:))` for content
- [ ] Radii and spacing from `QuietMetrics`
- [ ] `QuietArtwork` for every cover, **with an `edge`** unless it is in a grid
- [ ] Glass only on the control layer; `quietCard()` for content
- [ ] Every tap target ≥ 44pt, to VoiceOver too (`quietHitTarget()`,
      `quietMinimumTarget()`); whole rows tappable via `quietTappableRow()`
- [ ] No state told by colour alone: a dot, a symbol or a word as well
- [ ] `.buttonStyle(.quietPress)` on anything tappable that is not a system button
- [ ] A haptic for state the user changed, none for navigation
- [ ] A skeleton, not a spinner, where content is coming
- [ ] Empty states offer an action, never just an explanation
- [ ] Accessibility labels describe the *result*, not the gesture
- [ ] **Never** `.accessibilityElement(children: .combine)` on anything containing
      a button, it discards their actions
- [ ] Check it at `accessibility-extra-large` and in dark mode before calling it
      done, and run `qc uitest audit 27` once it is on a screen the audit
      visits
- [ ] A page's main action has its word and the rest of the row; secondary
      controls beside it are fixed circles (`headerCircle`), not
      `.buttonStyle(.glass)`, whose padding grows with the text size
- [ ] An empty state's action is `quietEmptyStateAction()`
- [ ] Rows of a page sit on the page at `QuietMetrics.screenInset`; a card is
      for a group that is one thing
- [ ] A symbol inside a control of fixed size has a fixed size
- [ ] Photographed at `large` as well as the usual size, beside the picture
      it replaces
