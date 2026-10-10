# QuietCast CarPlay

Rebuilt against the domain model, 2026-08-10. What this replaced was RSS-era:
`CarPlayDataProvider` read `PodcastShow` and `LibraryStore`, neither of which the
app produces from a server any more, so the car showed an empty library however
much was on the phone.

**Driven in the CarPlay simulator, 2026-08-10.** Seven faults came out of that
first hour and are recorded in
[`state-of-the-app`](quietcast-state-of-the-app.md) §3: every one of them
invisible to the unit tests, which is the point that document keeps making. See "What is
owed" for what is still unproven.

**Since amended, 2026-08-20:** this document said "Never in a car" for a week
after it stopped being true. The developer confirmed on 2026-08-17 that the
`com.apple.developer.carplay-audio` entitlement is approved, the App ID and
provisioning profiles are configured, and the app has been tested on an actual
CarPlay head unit, not only Simulator. See state-of-the-app §5.5, which also
records why this went stale: nothing here ever checked the claim against the
person who would be doing that testing. Do not re-list head-unit validation as
outstanding without a specific new reason to doubt it.

---

## 1. Why there is an `AppServices`

CarPlay is a **second scene**, and that is the fact everything here is shaped by.

The stores used to be `@State` on the SwiftUI `App`, so they came into existence
when the phone's window did. A CarPlay scene can connect before that window
exists, a phone that went straight into a cradle, or instead of it entirely. A
car reaching for its own `ServerStore` would authenticate separately, keep its
own positions, and show a library that disagreed with the one in your hand.

`AppServices.shared` owns `ServerStore`, `PlaybackController`,
`ProgressCoordinator` and `DownloadManager`, and `bootstrap()` does the wiring
that used to sit in `QuietCastApp`'s `.task`. Whichever scene arrives first runs
it; the other joins the same task. This is the `DownloadManager.shared` lesson
one level up: **anything two scenes both need cannot belong to either.**

`UIApplicationSupportsMultipleScenes` had to become `true`. Left `false`, the
CarPlay scene cannot be created while the app is on screen, which is exactly
when someone plugs the phone in.

## 2. What the car shows

A tab bar, only those tabs with something behind them
(`CarPlayContent.availableTabs`):

| Tab | Source | Needs a server | Needs QuietCast Pro |
|---|---|---|---|
| Resume | `ProgressCoordinator` positions | No | **No** |
| Books | Categories → `LibraryFilter` targets | Yes | Yes |
| Podcasts | Categories → `LibraryFilter` targets | Yes | Yes |
| Music | Categories → `LibraryFilter` targets | Yes | Yes |

Resume is first because it is how most drives start.

**Since 2026-10-02 the three browse tabs are part of QuietCast Pro**
(state-of-the-app §3.67). Carrying on with whatever was playing is free and
always there; browsing the library from the car is what is bought.
`availableTabs` takes `browsingUnlocked`, from `ProStore.isUnlocked(.carPlayLibrary)`.
Three things follow, and each is tested:

- **The car re-roots itself when ownership changes**
  (`CarPlayCoordinator.watchPro`), so a purchase made on the phone while the
  car is connected shows its tabs without a reconnect, and a refund removes
  them.
- **What the car says about it states a condition and names no device.**
  CarPlay's guidelines do not allow a message that asks the driver to do
  something on the phone. The Resume tab carries a footnote, "Library
  browsing is part of QuietCast Pro"; with no server at all the root says
  "No server is connected yet". The old text, "Connect a server in QuietCast
  on your iPhone.", was exactly what the guideline forbids
  (forensic-audit A17). `CarPlayContentTests` holds every message to it.
- **Ownership is known before anything is asked.** The last answer from the
  App Store is kept on the device, so a car that connects before the phone's
  window exists draws the right tabs at once.

**There is no Downloads tab**, and that is deliberate. Every browse tab opens on
a "Downloaded" category (`CarPlayContent.categories`), scoped to the kind the
driver is already looking at and read from the manifests at the moment it is
pushed. The tab duplicated it and was the worse copy: built once when the car
connects, it still read "No downloads on this device" after a podcast had
finished downloading mid-drive. Dropping it also brings the count to four, which
is what a real head unit reports, so no tab has to be sacrificed.

A browse tab opens on its **categories** rather than a flat list: Albums,
Artists, Playlists, Favourites for music; the same `LibraryFilter` set the phone
draws as chips, so the car and the phone cannot disagree about what a category
asks the server for. Opening an album or playlist offers Play all and Shuffle
above the rows (`CarPlayContent.actions`); a shelf of books offers neither,
because "play all" over an author's works is days of audio behind one tap.

Three rules drive the rest:

1. **A driver is not reading.** Rows are capped at `maximumRows` and titles cut
   at `maximumTitleLength`, at a word boundary where there is one.
2. **The connection is not to be trusted.** Resume and Downloads work with no
   server at all: a downloaded item's row is built from its manifest. Every
   browse tab says "Loading…" or its own empty message, never a blank list: a
   driver cannot tell those apart unless it is said.
3. **Nothing blocks.** Templates are created and set as root immediately, then
   filled in through `updateSections` as servers answer. Replacing a template
   would throw away the driver's place in the tab bar mid-drive.

The decisions live in `QuietCastCore/CarPlayContent.swift` and are unit-tested;
`CarPlayTemplates` only translates them into `CPListTemplate`, because that type
cannot be built in a test.

**Shuffle and repeat are image buttons** (C9, 2026-10-03). The system's
`CPNowPlayingShuffleButton` and `CPNowPlayingRepeatButton` hold no state of
their own; the car draws them from what the app reports, and redraws them
unlit whenever Now Playing redraws, which a press of play or pause causes.
`CPNowPlayingImageButton` carries `isSelected` itself, so shuffle and repeat
are image buttons lit from the player (`CarPlayTemplates.ButtonState`),
replaced only when shuffle or repeat really changes. The command centre is
still told (`RemoteCommandBridge.syncModes`). Unverified in a car until the
developer has looked.

## 3. Entitlement and scene setup

Already in place, unchanged:

- `QuietCast/QuietCast.entitlements` has `com.apple.developer.carplay-audio`.
- `Info.plist` points `CPTemplateApplicationSceneSessionRoleApplication` at
  `$(PRODUCT_MODULE_NAME).CarPlaySceneDelegate`.
- Background audio is enabled; no team ID or profile UUID is hard-coded.
- The Xcode project is generated, and the generator preserves both
  `CODE_SIGN_ENTITLEMENTS` and `INFOPLIST_FILE`.

## 4. What is owed

### Proven in the simulator, 2026-08-10

- The tab bar appears, with only the tabs that have content
  (`Tabs: resume,books,podcasts,music`).
- `CPListTemplate.updateSections` fills a tab in after the root is already set.
- A browse tab opens on its categories; a category loads and lists rows with
  real cover art.
- The "Downloaded" category lists what is on the device, including a download
  that finished during the session.
- Playback of a **downloaded** item, and of a **streamed** one from a playlist.
- Progress from the car reaches Audiobookshelf: `PATCH /api/me/progress/…`
  followed by `Pushed 1 progress update(s)`.
- Now Playing shows the right transport state, the right metadata, and its
  buttons.

### Proven on a real head unit

The developer has run the app on a real CarPlay head unit since 2026-08-17,
with the entitlement approved. That is settled; do not list it as owed.

### Never checked one by one

These have run in a real car as part of ordinary use, but nobody has checked
each deliberately and recorded the result:

- **Row count limits.** `maximumRows` is our own number; vehicles impose their
  own and truncate silently.
- **Steering-wheel controls**, and a phone call interrupting playback.
- **Disconnect mid-playback.** The coordinator drops on disconnect and audio is
  meant to continue, which has not been observed.
- **Up Next.** Enabled and wired to `PlaybackQueue`, but only appears when the
  queue is non-empty and has not been opened.
- **Play all / Shuffle** on an album or playlist, added after the last run.
- **iOS 27.** The developer reported CarPlay on iOS 27 as "very messed up"
  (forensic audit C0). Nobody has seen it yet.
- **With and without QuietCast Pro**, added 2026-10-02: Resume alone and its
  footnote for a free listener; the browse tabs appearing when Pro is bought
  on the phone with the car connected. Unit-tested and never seen on a head
  unit or in the CarPlay simulator.

### Running it

The CarPlay simulator display exists (`xcrun simctl io <device> enumerate` shows
a second display, class 1, 720×480) but has no surface until CarPlay is enabled
from Simulator's **I/O → External Displays → CarPlay**, which is a GUI action.
Once enabled, `xcrun simctl io <device> screenshot --display <uuid>` captures it.

**Read the log while doing it.** Every fault found in the first session showed up
on screen and not in a test, a Play button on playing audio, a metadata line
rendered twice, a blank cover, and several were only diagnosable because the
adapter logged what it had asked for.

App Store copy may say CarPlay is supported: the entitlement is approved and the
app has run on a real head unit (developer, 2026-08-17). This paragraph used to
recommend "pending head-unit validation", which was untrue from the day it was
written; corrected 2026-09-26. What the copy must not promise is a custom car
interface: Now Playing is Apple's template.

Podcast directory search remains intentionally excluded from CarPlay.
