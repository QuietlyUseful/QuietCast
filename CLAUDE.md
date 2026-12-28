> **About this file.** These are the standing instructions the AI coding
> agent (Claude Code) reads at the start of every session on QuietCast,
> published as they are. They refer to internal documents and to a
> simulator-driving tool that are not part of this repository; see
> [HOW-IT-WAS-BUILT.md](docs/HOW-IT-WAS-BUILT.md) for what those are.

# QuietCast

iOS 26 client for **self-hosted** media: music from Navidrome (Subsonic API),
audiobooks and podcasts from Audiobookshelf. No accounts, no ads, no third-party
services, no dependencies beyond Apple frameworks. Since 1.3.2 it can hand what is
playing to a speaker through the listener's own Music Assistant (§3.101). **1.4
is under way on `ios/1.4`** (§3.111 on): a server's address at home, a speed
for each book, captions under the player's buttons, Audiobookshelf by API key,
request headers for a server behind an access gateway, and plain http to a
server reached over Tailscale.

**Free to stream; QuietCast Pro is bought once.** Pro adds unlimited
downloads, automatic episode downloads and library browsing in CarPlay; the
first three downloads are free; nothing already on the device is ever locked.
`ProStore.isUnlocked` is the only place that decides (state-of-the-app.md
§3.67). Eight languages: English (en-GB source, plus en-US), Dutch, French,
German, Italian, Portuguese (Brazil), Spanish and Turkish. **Arabic is not
wanted** (see the rule below). The website pages are live (§3.69).

It was once an RSS podcast player. **That app is entirely gone**: no feeds, no
OPML, no subscriptions, no Discover. Anything in `docs/archive/` describes it and
is misleading about the present. Since 1.3 "Subscribe" exists again and means
something else: **the show is added to the listener's Audiobookshelf server**,
which does the searching and the fetching (§3.94). The app still keeps no feed.

## Read before working

1. **[`docs/quietcast-state-of-the-app.md`](docs/quietcast-state-of-the-app.md)**
   architecture, every bug fixed with file and line, what is outstanding, the
   traps. Start here.
2. [`docs/quietcast-design-system.md`](docs/quietcast-design-system.md): the
   design language, with code.
3. [`docs/README.md`](docs/README.md): index of everything else.

## Build and test

```bash
xcodebuild build -project QuietCast.xcodeproj -scheme QuietCast \
  -destination 'platform=iOS Simulator,id=<SIM_ID>' CODE_SIGNING_ALLOWED=NO

xcodebuild test -project QuietCast.xcodeproj -scheme QuietCast \
  -destination 'platform=iOS Simulator,id=<SIM_ID>' \
  -parallel-testing-enabled NO -collect-test-diagnostics never \
  CODE_SIGNING_ALLOWED=NO

ruby tools/generate_xcode_project.rb     # after adding or deleting ANY file

QC=.claude/skills/run-quietcast/qc
$QC uitest journey 27    # the App Review path, for real, on a scratch simulator
$QC uitest tour 27       # photograph every screen (also: 26, se, max; a language)
$QC uitest tour:player 27 # only the stops named like "player": after a change to one screen
$QC uitest round         # journey + tour, beside the German tour: one build; before a commit
$QC release              # Release for a device, and what must (not) be in it
$QC uitest showcase max  # the App Store screenshots, over a library made for them
$QC uitest tour ipad      # the iPhone app in its window on an iPad, as App Review may run it
tools/appstore/watch-screenshot.sh  # the Apple Watch screenshot App Store Connect requires
$QC uitest tour 27 en large   # (or dark) at accessibility-extra-large text

# After adding or rewording ANY string: build with -derivedDataPath <dir>, then
tools/l10n/sync.sh <dir> # keys from the build, translations, Siri phrases, checks
```

1783 tests in 226 suites on 2026-12-28 (the real count is whatever the last run prints). The
Xcode project is **generated**, not hand-edited: a new file that is not in it
fails with `cannot find 'X' in scope`. **Without `-collect-test-diagnostics
never`, `xcodebuild test` sits in `simctl diagnose` for ten minutes after the
tests pass**, which reads as a hang.

**Look at the app before reasoning about it.** `qc uitest tour` signs in to
the two public demo servers and photographs every screen, on iOS 27 and on
iOS 26.0, with no Simulator window. The first afternoon it existed it found
seven faults nobody had seen, three of them P1, in code that had passed 939
tests. Run it after any change to a view, and read the pictures. **Run it in
another language too** (`$QC uitest tour 27 de`): beside each picture it
writes every label the system says is on screen, and English left in a German
run is a string that never reached a catalogue. That found about forty, and
an Arabic crash on the way (§3.68).

## Rules that are not obvious

- **No Arabic.** The developer decided on 2026-12-26 that QuietCast is not
  made in Arabic, and repeated it the same day: it was never launched on the
  App Store in that language. Do not add or translate Arabic strings, listing
  copy, captions or screenshots, do not run an Arabic tour, and do not count
  it as a language anywhere new. The listings and the website source no
  longer name it. The strings went on the same day (branch `ios/1.4`): no
  catalogue, translation table, caption, Siri phrase or Android resource
  holds an `ar` entry, `verify.py` no longer asks for one, and
  `FormatArgumentTests` fails if a bundle carries the language again.
  `docs/listing/ar.md` stays as a retired record. The notes below about
  Arabic plurals and digits are history: the rules they taught (number the
  specifiers a plural form keeps, assert the value and not its rendering)
  hold for every language.

- **Commit `project.pbxproj` and every `.xcscheme` file together, always**
  (there are three: `QuietCast`, `QuietCastWatch`, `QuietCastUITests`).
  The generator mints fresh object IDs on every run, so the schemes name the
  targets by IDs from the same run as the project; a commit that takes one
  without the others pairs IDs from two runs. Making the IDs deterministic was
  tried on 2026-09-26 and `predictabilize_uuids` does not get there
  (forensic audit T1).

- **Everything with logic goes in `QuietCastCore`**, so it is reachable without
  a simulator and without a view. The app target holds views. Do not put a
  decision in a view. **But `swift test` no longer builds the test target**:
  `MiniPlayerBarSnapshotTests` does `@testable import QuietCast`, the app
  module, which SwiftPM has no way to produce, so the whole target fails with
  `no such module 'QuietCast'`. Use `xcodebuild test` (or `qc test`) as above.
  `swift build` still works and is a fast syntax check for Core alone.
- **An unsigned build cannot use the keychain; a signed simulator build
  can.** `CODE_SIGNING_ALLOWED=NO` strips entitlements, so signing in to a
  server fails with `errSecMissingEntitlement`. That is what the unit suite
  builds, and it is fine there. A simulator build made with **no signing flags
  at all** is signed ad hoc with its simulated entitlements, exactly as ⌘R
  does, and can sign in: this is what `qc uitest` runs, on scratch simulators
  it creates itself (found 2026-10-02; every document said "⌘R only" until
  then). Never `simctl install`/`uninstall` over a simulator someone has
  configured, signed build or not: it invalidates their keychain items and
  deletes their servers.
- **Check which simulator is booted** (`xcrun simctl list devices booted`) before
  driving one. There is usually more than one on this machine. If you're using
  `.claude/skills/run-quietcast/qc`, run `qc devices` first, it tells you
  outright which are signed in (never install), which merely hold test
  leftovers (safe), and which are clean, rather than leaving you to infer it.
  Running `xcodebuild test` **directly**, bypassing `qc test`'s own guard,
  against a signed-in device has already invalidated a real user's
  credentials once, `qc test`/`qc install` refuse that device; the bare
  `xcodebuild` commands above do not. **Confirmed a second time, 2026-08-18,
  after being told directly that reinstalling onto a signed-in device was
  fine:** it was not: `qc install` with its own guard overridden broke both
  servers' sign-in on the next launch, the exact symptom this rule already
  named. Trust the rule over an in-the-moment assurance that this one time
  is different, from anyone, including the developer; verify by asking
  rather than by trying it. The actual workflow for driving code changes
  against a signed-in device's real data: build (`qc build` or plain
  `xcodebuild build`) to confirm it compiles, then **ask the person to
  install and run it themselves from Xcode with ⌘R** rather than doing it
  yourself, and drive the result with `qc launch` / `qc shot` / `qc touch`
  only: never `qc install`, never a `simctl install` worked around some
  other way. This costs a round trip per change, which is real friction
  against a device holding real data, not a reason to skip it.
- **`@ObservationIgnored` on anything a view's `body` derives from is a bug**,
  however indirectly. This emptied the entire Library tab.
- **`QuietArtwork` has no intrinsic size** by design. In a grid that is correct;
  in a `VStack` it collapses to zero height unless you pass `edge:`.
- **Never `.accessibilityElement(children: .combine)` on anything containing a
  button**, it discards their actions.
- **Several `.sheet(isPresented:)` on one view silently keeps only one.** Use
  `.sheet(item:)` over a route enum.
- **`ForEach(..., id: \.element.id)` silently drops a row whenever the data
  legitimately repeats an id**, a playlist can hold the same track twice,
  a queue can too, and Subsonic never forbids it. SwiftUI just renders the
  first occurrence and skips the rest, with nothing in the UI to say so. If a
  list is built from `.enumerated()` for a position anyway, identify rows by
  `\.offset`, not `\.element.id`.
- **A `NavigationStack` with no `path:` binding can't be popped from outside
  it.** Right for a tab that should resume exactly where it was left; wrong
  the moment something elsewhere needs to say "go here now": a stale pushed
  screen stayed on top even after the filter underneath it had genuinely
  changed. Give it an explicit `NavigationPath` and reset that, not the tab
  selection alone.
- **Before estimating a feature as new work, grep Core for it.** Nine times now,
  the thing was already built and simply unreachable from the UI. Its twin:
  **a value copied by hand where the compiler would have copied it**: a
  `MediaEntry` rebuilt field by field silently dropped every field added since.
- **Checking whether a simulator holds app data has now been got wrong twice**,
  both times reporting every device clean. `simctl get_app_container` fails on a
  *shutdown* device; `ls .../Application/*/ | grep -l quietlyuseful` never sees
  the bundle identifier, which is in a **binary** plist beside each container.
  Read it with `plutil -extract MCMMetadataIdentifier raw`, see the runbook for
  the loop, or you will reinstall over someone's servers.
- **A `.frame(maxWidth:)` cap only helps if it's tighter than what's actually
  available, merely *finite* is not the same as *small enough*.** A view
  built `.fixedSize(horizontal: true)` (`QuietMarquee`'s scrolling label,
  which needs it to measure itself and to reveal the whole string as it
  slides) reports its full natural width to whatever contains it, and no
  wrapping `.frame` can shrink that report back down, only choose where the
  resulting overflow gets clipped. Inside an `HStack` with fixed-size
  siblings, that inflated report is what the `HStack` negotiates with: cap it
  at "the whole screen" and it is still bigger than the row has room for once
  the siblings are accounted for, so the siblings don't shrink, they vanish
  from layout entirely, not shrunk, absent. `.layoutPriority` doesn't help
  either; it only changes negotiation order, and a rigid view's minimum
  already exceeding the space leaves no order that satisfies it. The only fix
  that holds is computing the row's actual remaining width by hand and
  passing it down explicitly, see `MiniPlayerBar.titleMaxWidth(for:)` and
  state-of-the-app.md §3.23, which cost four rebuild-and-report cycles with a
  real user, one of them a visible regression, before this was understood.
  **`.inline` placement is never alone in its row**, the minimized tab bar's
  own icon and this app's separately-pinned `role: .search` icon both flank
  it, real width the reserve has to account for on top of the capsule's own
  edge inset (state-of-the-app.md §3.28).
- **A closure written inside a `@MainActor` method is main-actor isolated,
  and Swift 6 checks that on entry: a system framework calling it from its
  own thread traps** (`_dispatch_assert_queue_fail`, the same trap as
  `assumeIsolated` above). `MPMediaItemArtwork`'s image handler is one:
  built inline in a main-actor method, it crashed the app the moment a car
  asked for the cover (2026-10-04). Make such handlers in a `nonisolated`
  function (`NowPlayingPresenter.artwork(showing:bounds:)`), and test them
  from a background queue: the first test called it on the main actor, where
  it passes. state-of-the-app.md §3.74.
- **A car that connects to a phone already playing has been told nothing.**
  Everything the car's Now Playing shows, its buttons and its cover, was
  handed over when it changed, and with music started on the phone that was
  before the car existed: no shuffle or repeat buttons, a placeholder cover
  (2026-10-04). The system also shows Now Playing by routes this app never
  sees. So the coordinator brings it up to date at `start()` and on
  `templateWillAppear` for Now Playing, and the cover goes again as a new
  `MPMediaItemArtwork`, since the same object written again is what had not
  reached the car. state-of-the-app.md §3.74.
- **Without `MPNowPlayingInfoPropertyExternalContentIdentifier`, every Now
  Playing write is a new item, and a car caches a cover it failed to fetch
  by the hash of the image.** A play landing 0.3s before CarPlay asked for
  the cover gave "Got nil items for artwork request" and a placeholder for a
  whole drive (2026-10-20); no republish could clear it, since the key is the
  picture. `update` names the item. Android's twin: Media3 remembers a cover
  by its URI, failure included, so a failed one gets a new URI
  (`CoverFailures`). state-of-the-app.md §3.81.
- **Two `.navigationDestination(for:)` registrations of different types on one
  `NavigationStack` is the push-navigation version of the `.sheet(isPresented:)`
  trap above, a single tap produced six duplicate pushes.** Push one enum
  wrapping every destination type through a single registration instead.
  state-of-the-app.md §3.28.
- **A value pushed with `NavigationLink(value:)` must not embed data that
  mutates for reasons unrelated to the navigation.** `NavigationStack`
  rebuilds a destination, `.task` and all, whenever the value at its path
  position changes, even if what should be on screen hasn't. `DownloadGroup`
  embeds its `[DownloadManifest]`, and `DownloadManager.recordProgress`
  reassigns the whole `manifests` array on every byte of progress from *any*
  download anywhere in the app, so a pushed `DownloadGroup` was rebuilt
  dozens of times a second the instant anything was downloading, unrelated to
  what was actually on screen. Push a stable key or a value built only from
  fields that don't change after the tap. state-of-the-app.md §3.28.
- **`List(selection:)` must not be bound while any visible row has no valid
  tag for the selection type**: a real, documented SwiftUI rough edge that
  can double-fire a `NavigationLink`'s own push from inside that row. The
  console line to recognise it by: `NavigationRequestObserver tried to update
  multiple times per frame`. Bind selection only to the `List` shown during
  the mode that actually uses it. state-of-the-app.md §3.28.
- **`MainActor.assumeIsolated` is an assertion, not a hop, when it is wrong
  it kills the process.** It calls `dispatch_assert_queue`, which traps. So
  every use is a load-bearing claim about which queue a callback arrives on,
  and it is only as good as the *registration* that produced the callback.
  Legitimate uses pass `queue: .main` at registration time
  (`addPeriodicTimeObserver`, `NotificationCenter.addObserver`): the fact is
  guaranteed, not assumed. **`BGTaskScheduler.register(…, using: nil)` is not
  one of them**: the header says `nil` means "a default *background* queue",
  a comment in this repo claimed it meant the main queue, and the first
  TestFlight build died on `EXC_BREAKPOINT` half a second into every
  background launch: a path that never runs in the foreground, never in the
  Simulator, and so ships untested by default. Pass `.main` explicitly.
  **`AVPlayer.seek(…, completionHandler:)` is not one of them either**: it
  has no queue parameter, and the SDK declares it `NS_SWIFT_NONISOLATED` with
  an `NS_SWIFT_SENDABLE` block, meaning any thread. Before writing
  `assumeIsolated`, find the registration that guarantees the queue; if there
  isn't one, dispatch to main instead. state-of-the-app.md §3.29.
- **A closure stored *on* an object must not capture that object**, and
  `URLSession.shared` does not honour the user's certificate pins: anything
  fetching from their server outside `ServerHTTPClient` needs
  `PinnedURLSession` or it fails for every self-signed setup. Both found in
  the 2026-08-20 sweep; see state-of-the-app.md §3.38 for the full list,
  including two `while !Task.isCancelled` loops that outlived their owners and
  keychain items that outlive the app.
- **A URL that carries a credential must never be kept, so do not hand one
  out.** Cover URLs were signed when resolved, and every place that kept one
  kept the credential: download records (77 of 77 on one simulator), the saved
  queue (backed up), the artwork cache's file *names* (base64, which reads
  back), and the shared `Cache.db`, because both sessions were `.default`;
  Audiobookshelf's `/login` also sets a 30-day `refresh_token` cookie, which
  `.default` writes to the shared jar. `MediaServer.artworkURL` is unsigned;
  fetch through `PinnedURLSession.data(from:)`, the one place a URL is signed,
  by the server whose address it is, for that request; build any session
  `.ephemeral` with `urlCache = nil`; write a URL to disk only through
  `CredentialRedaction.redacting`. **A `URLError`'s description is its whole
  URL**, so one is never logged `.public`, and neither is `ServerError`'s
  values (it describes itself by shape for that reason). state-of-the-app.md
  §3.73.
- **Music's playback position exists in exactly one place: the last-played
  snapshot file.** `resumesPosition` is false for `.music`, so
  `ProgressCoordinator.record` stores nothing and Navidrome never will. Any
  code that overwrites, trims or clears that file is deleting the only copy.
  It was a single slot, so playing a podcast destroyed the album a listener
  was part way through: position and queue together. It is now one slot per
  `MediaKind`; keep it that way, and treat anything that writes
  `last-played.json` as touching user data rather than a cache.
  state-of-the-app.md §3.34.
- **`AVQueuePlayer.currentItem` has not advanced yet when
  `didPlayToEndTimeNotification` fires**: measured with real files through a
  real player, not merely undocumented. `handlePartEnded` and `adopt` both read
  it there, so the controller latched onto the file that had just *finished*;
  the next boundary's `ended === playingPlayerItem` guard then rejected
  everything and the screen froze one track behind the audio, pinned at that
  track's full duration by `TimelineCursor`'s clamp. Music stopped after track
  2. Hold the `AVPlayerItem` you inserted and adopt *that* object. The general
  rule: when a callback's correctness depends on what a framework object has
  already done by the time it fires, hold the fact yourself rather than reading
  it back, same shape as the `assumeIsolated` trap above.
  state-of-the-app.md §3.31.
- **A defaulted parameter turns a dropped argument into a silent behaviour
  change, not a build error.** Threading a new flag through `MediaTile`'s
  `MediaArtwork` call dropped `progress:` and compiled clean, it would have
  removed the progress bar from every cover in the library. Same shape as the
  hand-written `MediaEntry` copy. When editing a call site, diff the argument
  list, don't just check it builds. state-of-the-app.md §3.42.
- **Cache staleness is not one number.** `LibraryCache.defaultStaleness` (an
  hour) assumes a library changes only when its owner adds files: false for
  anything *computed*: smart playlists, Favourites, In progress, Recently
  played, Recently added all move because of what the listener just did. Use
  `LibraryCache.staleness(for:)`; a short window costs one background request,
  because the cached page is shown while it refreshes. state-of-the-app.md §3.42.
- **Anything a finger can touch must be idempotent, and the guard belongs at
  the choke point, not at each caller.** `retry` and `retryStalledDownloads`
  each guarded against starting a second task for a part already in flight;
  `download(_:)`, the one a *tap* calls, guarded not at all. One tap on a row
  that looked stuck produced six tasks fetching one 106MB file over each
  other. Worse, each start spends an attempt from a budget of three, so the
  duplicates stamped the part `failed("Couldn't start after 3 attempts.")`:
  an error no amount of retrying could clear, because retrying spawned the
  duplicates again. Reserve **before** the first `await`: an in-flight map
  cannot answer "already running?" during the network round trip that is
  exactly when the second tap lands. state-of-the-app.md §3.40.
- **`DownloadStore.persist()` writes every manifest, so it must never be
  called on a progress tick.** `didWriteData` fires many times a second per
  transfer; persisting there turned the store actor into a continuous writer
  and starved everything else needing it: deleting a different, already
  downloaded episode mid-download simply did nothing. Persist state
  *transitions*; keep counters in memory. state-of-the-app.md §3.40.
- **A Navidrome smart playlist reports `songCount: 0` until someone asks for
  its contents: once, ever.** The rules are evaluated on demand; the count
  then sticks, and **`validUntil` passing does not send it back to 0**
  (measured 19 minutes past expiry: still correct). So the zero means "never
  evaluated", which is exactly the state a freshly imported `.nsp` set is in,
  and resolving it costs one fetch per playlist rather than one per visit.
  `readonly: true` is the discriminator (also meaning: the server
  will refuse edits, so hide them per *playlist*, not per server kind). Never
  render that 0 as "0 tracks", `childCount: nil` means unknown, `0` means
  empty, and 15 of 24 playlists on a real library were the former.
  state-of-the-app.md §3.41.
- **A queue of downloads kept in memory stops when the phone locks.** With
  nothing playing, iOS suspends the app moments after the screen goes off;
  only tasks already handed to the background session carry on, and a task
  created later, from a background wake, is discretionary and may wait for a
  charger. So the queue is handed over as the scene goes *inactive*
  (`DownloadManager.handOverQueue()`), not at `.background`. And **never judge
  background behaviour from a run under Xcode**: the debugger keeps the app
  from being suspended, so downloads look fine in exactly the log that was
  meant to show them failing. Launch from the Home Screen with Xcode
  detached, and read the log in Console. state-of-the-app.md §3.79.
- **A background `URLSession`'s identifier is a cache key, so it can never be
  rebuilt or reconfigured.** Asking for one with an identifier Foundation
  already knows returns the *same object* and silently discards the
  configuration you handed it, and `invalidateAndCancel()` does not free the
  identifier, so the "replacement" is that same session, now dead, for the
  rest of the process. `setAllowsCellular` did exactly this, which meant
  "Download over mobile data" never allowed mobile data *and* left every
  later download creating a task on an invalidated session. Anything that
  must vary per transfer belongs on the `URLRequest`
  (`request.allowsCellularAccess`), not on the session. state-of-the-app.md
  §3.39.
- **A snapshot test's own probe fails silently in exactly the shape of the bug
  it is looking for.** Two in one sitting: `CGContext(data: &buffer, …)` keeps
  a pointer that dies when the initializer returns, so every band read back
  empty; and pixel bands guessed rather than measured put the leading one at
  0 to 0.10 when the track number starts at 0.099. Both say "nothing is drawn
  here", which is indistinguishable from the layout genuinely starving.
  **Write the PNG and look at it**: the images showed a correct row while the
  assertions insisted otherwise. Also: the narrowest iPhone running iOS 26 is
  **375pt**, not 320; testing 320 invents a constraint and then designs around
  it. state-of-the-app.md §3.46.
- **A change that turns one `ArtworkRef` case into another must be checked
  against every `switch` over the enum, and grepping the *construction*
  sites is not that check.** Making `DownloadManifest.artwork` return
  `.local` instead of `.url` was swept by grepping `ArtworkRef.` and
  `artworkURL.map(...)`, which finds where refs are built and misses where
  they are consumed. `HomeStore.artworkURL` and `MusicLibraryStore.artworkURL`
  what every Home card and Library row resolves through: had
  `case .none, .local: return nil`, so the change made a downloaded cover
  *worse* than before it: `.url` at least drew while the server was
  reachable. Grep for the enum's **case names** (`case .local`, `case .none,`)
  and for `switch` over anything of that type, and assert the property across
  every resolver at once rather than the ones that were wrong.
  state-of-the-app.md §3.58.
- **Two resolvers for one reference type is two behaviours, and the incomplete
  one will be the one nobody is looking at.** `ArtworkRef.remote` is an opaque
  cover token; the in-app player resolved it through a server, and
  `NowPlayingPresenter` logged "left unresolved by the adapter" and gave up,
  so a downloaded playlist showed its cover in the app and a blank grey square
  on the lock screen. Worse, the *previous* fix caused it:
  `PlaybackController.filling(_:from:)` turns an offline item's `.none` artwork
  into the queue entry's `.remote`, which fixed the in-app tile and moved the
  blank somewhere less visible. When a fix converts one case of an enum into
  another, check every switch over that enum, not just the one that was
  complained about. Resolution now lives once, in
  `ServerStore.artworkURL(for:size:)`. state-of-the-app.md §3.45.
- **When a server has a setting for a decision, the app must not have a second
  copy of that decision.** "Finished" was computed twice, a hardcoded five
  seconds in `ProgressStore` and, separately, whatever the Audiobookshelf
  library's `markAsFinishedTimeRemaining` said, so the two copies disagreed for
  anyone who had changed it. Worse, Audiobookshelf applies that rule **from the
  request payload, not from the library**: only its play-session endpoints fill
  the field in, so `PATCH /api/me/progress/…` silently fell back to its built-in
  ten seconds and the server disagreed with its own configured library. Read the
  setting (`GET /api/libraries` carries it), apply it at one choke point, and
  send it on every push. Related, in the same server function: it *un*-finishes
  anything whose `currentTime` changed without clearing the threshold, so
  marking played with an unknown duration sent `currentTime: 0` and was undone
  inside the same request. state-of-the-app.md §3.44.
- **`waitsForConnectivity` means an offline request does not fail: it waits, up
  to 120s.** Anything a finger triggers and then `await`s is therefore a
  two-minute stall on exactly the offline device the feature exists for.
  `setFinished` awaited its own flush, so the "Marked as played" toast trailed
  the tap by two minutes. Update local state, return, and let the push run
  unstructured; the wait then becomes the feature it was meant to be.
  state-of-the-app.md §3.44.
- **A download that "succeeded" is not a download that is complete, and a
  file that arrives short still declares its full length.** A
  `URLSessionDownloadTask` reports success for any response that reached a
  clean end: a server-side transcode that died half way, a connection the
  server closed tidily. What lands keeps its container header, so it opens,
  reports the right duration and draws a full scrubber; only the audio is
  missing. **AVFoundation then posts `failedToPlayToEndTime` ("Invalid sample
  cursor") where a boundary would post `didPlayToEndTime`**: measured with a
  real truncated `.m4a` through a real `AVQueuePlayer`. Treating that as "this
  source will not play" froze an album a minute short of the end of a track
  with nowhere to go. Check the installed size against the server's
  `Content-Length` (from a `200` only: a `206` is a resumed range), and
  never let a playback failure that had a real chance dead-end the queue.
  **A truncated WAV, AIFF or CAF will not reproduce any of this**: those
  derive their duration from the file's own size, so they report themselves
  short and end cleanly, and a test built on one passes against the unfixed
  code. state-of-the-app.md §3.50.
- **Downloaded means downloaded: never wait on the server for something
  already on disk.** `waitsForConnectivity` means a weak connection does not
  *fail* a request, it holds it for up to two minutes, so "ask the server,
  fall back to disk on error" is silence on exactly the device the download
  existed for. Both resolve paths prefer disk now. The corollary: **a
  download has to capture everything needed to play the item**, or
  preferring disk quietly loses it: chapters come only from the server, and
  `offlineItem` had none. state-of-the-app.md §3.51.
- **`MPNowPlayingInfoCenter` extrapolates; it never polls.** It advances the
  lock screen and CarPlay scrubber from the last position at the last *rate*
  it was given, so any state that stops audio without publishing a new rate
  leaves them playing on without you. A stall did exactly that, and the tell
  was the in-app scrubber, which reads the player's clock, disagreeing with
  the lock screen. Publish on the way *in* to every such state, not just on
  the way out. state-of-the-app.md §3.51.
- **Every scrubber spans the same window: `PlaybackItem.scrubWindow`.** The
  player showed a book's chapter while the lock screen, the car and the Watch
  were handed the whole book: 22:46 on the phone, 4:39:37 in the car beside it
  (2026-10-04). A chapter-relative publish then owes two things, because of
  the extrapolation above: republish when the chapter changes in playback
  (`handleTick`), and map a scrub from the car back through the window that was
  published (`seek(toNowPlayingPosition:)`). state-of-the-app.md §3.76.
  And anything that writes the dictionary again, a cover arriving, writes
  a position too: the one it holds was true when it was first written
  (§3.77).
- **A `@State` phase outlives the content it was measured for.** `QuietMarquee`
  kept its scroll offset across a new `text`, SwiftUI reuses the view, and
  `.task(id:)` reset it only *after* the render that changed the text, so the
  new title got a frame at the old one's phase. Long title near the end of its
  scroll, replaced by a shorter one, put the whole of it off the leading edge:
  the mini player's title line was simply empty, then fine. Refuse a phase that
  belongs to another cycle in the same render pass, and clamp what is left,
  **cancelling the task that started a `withAnimation` does not stop the
  animation**, so an offset past the end of the cycle really occurs.
  state-of-the-app.md §3.55.
- **Reach for the renderer before reasoning about a SwiftUI layout.** Three
  plausible mechanisms for that bug were wrong before one was right, and two
  facts that took minutes to measure, the scroll never empties the window, the
  loop point is seamless, are what made the fourth findable. Split the moving
  part out so its phase is a parameter rather than `@State`; an offset driven by
  `withAnimation` is a thing no renderer can step, and while the layout and the
  phase are one expression there is no way to look at the frame being reported.
  One fix shipped from reading alone (`.contentTransition(.opacity)`) was
  plausible, well-argued, and not the cause. state-of-the-app.md §3.55.
- **Clearing the player is not the same as the listener putting something
  away.** Home's Continue listening draws its leading cards from the *saved
  queues*, not the transport, so `stop()`, an interruption, a route change,
  anything that merely ends audio, must leave them alone, and only a
  deliberate dismissal (`PlaybackController.dismiss()`) forgets one. Two traps
  inside it: `stop()` reports a durable position on its way out and that write
  saves the snapshot again, so forgetting *before* stopping is silently undone
  and looks like no fix; and forgetting must never touch `LocalProgress`, which
  is real user data synced to the server: Mark as played is the action that
  means that, and it says so. state-of-the-app.md §3.54.
- **A `ServerDescriptor.id` is not a connection's identity, it is the
  *library's*.** `MediaID` embeds it, so that `UUID` is the first field of the
  key every download manifest, every locally-recorded position and every saved
  queue is filed under. `ServerStore.test` minted a fresh one on every call and
  `commit` replaces the descriptor of that kind wholesale, so **signing in
  again renamed every track on the server**, and a phone holding 4.61 GB of
  downloaded music streamed all of it while the Downloads tab went on listing
  the lot. Nothing failed; the lookup simply never matched. Two screens
  disagreeing about one album, Downloads showing 28 completed tracks, Library
  offering to download them, is the signature. Anything that mints or replaces
  a descriptor must preserve the id for the same server, and
  the three `adoptOrphanedServerIdentities` migrations are the only things
  allowed to re-file what was orphaned before it did: **three**, because
  downloads, local positions and saved queues are all keyed this way and one
  sign-in detached all of them. state-of-the-app.md §3.53.
- **Nothing may start playing on its own without asking two questions: what
  was the listener actually doing, and is anything else playing.** Both were
  missing. Auto-resume picked the newest saved queue *that was not finished*,
  which sounds harmless and has a trapdoor: **music can never be finished**:
  `resumesPosition` is false, so no position is recorded, so it is never in
  the finished set, so it is permanently eligible. One spoken-word queue
  looking finished for any reason handed a car to the last album played, over
  an audiobook paused three minutes earlier. And `isPlaying` meant *this
  app's* transport, so another app holding the session was invisible and got
  played over. `ResumeRule` is now the only thing that decides, the loaded
  item outranks any snapshot, the newest queue wins outright with no hunting
  across kinds, another app's audio downgrades a play to a silent cue, and
  `AppServices.resume(for:)` is the only thing that acts on it, serialised.
  Corollary worth knowing: **publishing `MPNowPlayingInfoCenter` does not make
  an app the one a steering wheel talks to**, that follows the active audio
  session, which a cued item deliberately has none of, so cueing in a car
  calls `claimAudioSession()`. state-of-the-app.md §3.56.
- **A car that connects does not launch the CarPlay scene: it says "play".**
  The scene connects when the driver opens the app on the car's screen, and a
  route change reaches only a running process, so neither starts audio from a
  pocket. What Spotify answers is the remote play command, which iOS wakes or
  launches the last-playing app to deliver, with no window. It went to
  `resume()`, which does nothing with no item, and was answered `.success`
  (2026-11-14). A remote command goes through
  `PlaybackController.remotePlay()`; anything it needs is wired in
  `AppServices.init`, never in a view or a scene. And an interruption takes
  the audio session: clear `hasActiveSession` so the next play takes it back.
  Seen in the developer's car on 2026-12-26: Play half a second after CarPlay
  connected, sound under three seconds later. state-of-the-app.md §3.92.
- **An app sent Play that is not playing five seconds later loses the car.**
  iOS keeps a stack of now-playing apps; the one on top gets Play, and one
  that answers without sound is popped, so the next Play starts whatever was
  underneath (Apple Music, on the developer's drive). `.success` does not
  count, a cue does not put the app on the stack, and only playing puts it
  back. Declining a finished book and waiting for a server both end there,
  so a button on a finished book plays the newest book or podcast part way
  through (`ResumeRule.partHeardOnDevice`, §3.107).
  The system's log says where a Play went (`mediaremoted`, `audiomxd`) long
  after the app's own info lines are gone. state-of-the-app.md §3.106.
- **Nothing is "playing" without the audio session.** iOS refuses it to a
  process with no window once its remote command's moment has passed; a rate
  set anyway left `status` saying `.playing` over silence, and the next
  resume was declined as "already playing". `activateSession` answers, and a
  refusal leaves the item loaded and paused. state-of-the-app.md §3.107.
- **A car's scene connects every time the driver comes back to the app**, and
  each is `carConnected`: it restarted what they had paused. A car carries on
  once (`carHasHadItsResume`), and playing or pausing in a car spends the
  turn too. state-of-the-app.md §3.107.
- **A cue is not listening, so it reports no position.** The player's
  periodic observer fires as any item loads, and `ProgressStore.record`
  writes `isFinished` afresh each time: opening the app moved a book back by
  the resume rewind, on the server too, and wrote a finished episode back as
  unplayed. `PlaybackController.isOnlyCued`. state-of-the-app.md §3.106.
- **A rendered relative date is true only at the instant it is drawn, so it
  must never be stored.** `browsePodcastEpisodes` put `"2 hr ago"`, formatted
  against `Date()` at fetch time, into a `MediaEntry.subtitle`, which
  `LibraryCache` keeps, `DownloadManager.download` copies onto the manifest,
  and `DownloadGrouping` uses to title a show's whole group. An episode
  downloaded two hours after it was published was captioned "2 hr ago" days
  later, and so was the show's row on the Downloads tab. Carry the date
  (`publishedAt`); format it in `body` (`Date.relativeDescription`). And
  because the fix cannot reach what is already on disk, a source fix to
  anything a manifest *captured* needs a repair pass for the devices holding
  the old value, `DownloadManager.repairPodcastMetadata`.
  state-of-the-app.md §3.57.
- **A value assembled from two fields updated at different moments describes
  a state that never existed.** `PlaybackController.snapshot` pairs `queue`
  assigned synchronously at the top of `play(entries:)`, with `itemTime`,
  which catches up only after the resolve `await`. In between it saved the
  newly-tapped queue at the *previous* item's position, and
  `PlaybackSnapshotStore` files by the queue's kind: tapping a track while
  eight hours into an audiobook wrote `29426s` into the **music** slot,
  which is the only record music has. A second, deterministic instance sat
  inside `play(_:)`, where `onActiveItemChanged` fired eight lines before
  `itemTime` was set. Refuse to answer while the parts disagree
  (`item.id == queue.current?.id`), and fire "the item changed" *after* the
  cursor, not before. state-of-the-app.md §3.59.
- **A timeline may hold only some of an item, and then its end is not the
  item's end.** `offlineItem` builds from the files on disk; reaching the
  last of them reported position = duration, which is "finished", pushed to
  the server. `PlaybackItem.wholeDuration` says so; anything that reads
  "the end" asks `isMissingAudio` first, and nothing is queued across a
  hole (`Timeline.contiguousPart`). The fix before it (§3.90) caused this:
  when a resolver starts answering for more cases, read every consumer of
  its answer. state-of-the-app.md §3.91.
- **Next and Previous on spoken word never seek to the end or to zero.**
  Either is the loss of a listener's place, synced. Android offers both
  buttons for everything. §3.91.
- **A playlist's rows are positions, so a playlist is never de-duplicated**
  (`fullBrowse` keeps repeats for `.playlist`): Remove and Reorder send
  those positions to the server. §3.91.
- **A download's parts are indexes into the server's files as they were.**
  Compare `DownloadManifest.matches(_:)` before fetching or swapping by
  index. §3.91.
- **`.accessibilityElement(children: .combine)` is dangerous outside a
  button, not merely near one.** The rule above says never apply it to
  anything *containing* a button, and an audit that grepped for the modifier
  got two of its three accusations wrong, because `MediaTile` and `ServerRow`
  apply it **inside** the button's label, where combined content wrapped by a
  button keeps the action. Only `HomeCard` had it on the `Group` containing
  its `Button`. Read which side of the modifier the `Button` is on before
  filing it. The durable fix is not to depend on the answer: expose a context
  menu's contents as `.accessibilityActions` **from the same function that
  builds the menu**, so the rotor and the long press cannot drift apart, and
  because in a grid layout the context menu is the only route to those
  actions and has no visible affordance at all. state-of-the-app.md §3.60.
- **A test suite that only ever runs in one language is asserting that
  language.** Nine tests failed the first time the suite was run on a German
  simulator and **not one was a code fault**: each asserted English text or
  English formatting. `PlaybackSpeed.label` is deliberately locale-aware, so
  German renders "1,5x"; pinning the decimal separator was still wrong,
  because Arabic renders the *digits* natively too and `x2` is "٢x" there.
  Write the assertion against the property the test names, the value, or the
  count of fraction digits, not its rendering. Related: **`String(localized:
  locale:)`'s `locale` selects formatting rules, not the language.** The
  strings still come from whichever localisation the bundle prefers, so
  passing `en` to pin a test looks like it works and does nothing; choosing a
  language means resolving its `.lproj` bundle by hand (`CoreStrings`).
  state-of-the-app.md §3.61.
- **A string that is missing from the String Catalog is invisible, because the
  key is the English text.** Three ways to produce one, all found by
  photographing the app in German rather than by reading it: a Core string
  looked up without `bundle:` resolves against `Bundle.main`, which from
  inside a framework is the *app*, so it silently falls back to its key;
  `Text(aString)` is the verbatim initialiser, which neither localises nor
  gets seen by the extractor: fix that at the *type* (`LocalizedStringKey`),
  which localises every call site at once; and a `-> String` helper is
  invisible to it too. `tools/l10n/verify.py` now refuses a dropped format
  specifier (a crash, and invisible in the language you develop in) and any
  string missing a locale. **Editing an `.xcstrings` does not reliably
  rebuild it**: `touch` it first, or you will test the previous strings.
  state-of-the-app.md §3.61.
- **Check a fix against the report, not against the diff.** A finding named
  two call sites hardcoding a 30-second threshold where the shared constant is
  5. One was changed and the commit said the item was done: the fix was right,
  the test was real, the build was clean, the suite was green, and half the
  bug was still there: the Resume tab offering an episode whose own row
  showed a full duration instead of what was left. A diff can only tell you
  what you changed; only the report knows what needed changing, so re-read its
  file-and-line list against the tree before closing it. The corollary from
  the same round: a finding can also be *wrong*, and reading it properly is
  how you find that out. state-of-the-app.md §3.60.
- **A staleness guard (a generation/epoch counter) checked after only the
  *first* `await` in a multi-await function protects nothing past that
  point.** `PlaybackController.prepareNext()` awaited twice and only checked
  once; the second, unchecked suspension let a stale task insert a duplicate
  of the already-playing track into the queue, desyncing the UI from what was
  actually playing. Re-check after *every* suspension point, and audit for
  this shape specifically when adding a second `await` to code that already
  has one staleness check. state-of-the-app.md §3.28.

- **An error thrown while decoding is not necessarily a decoding failure.**
  Subsonic refuses a request with HTTP 200 and a `failed` envelope, so its
  refusals are thrown from inside `init(from:)`, and a `catch` around
  `decoder.decode` that wraps everything as `.decoding` told a listener "The
  server's response couldn't be read. credentialsRejected". The tests of the
  mapping decoded with a bare `JSONDecoder` and never went through the client.
  Rethrow a `ServerError` as it is; test a mapping through the layer that
  catches. forensic audit A16.
- **Anything done as a fallback has to be undone when the reason goes.**
  `MusicLibraryStore.attach` runs once per server as each one connects at
  launch. Its "this tab's server is missing, show another" fallback fired while
  Navidrome was merely a moment behind Audiobookshelf, and the Library opened
  on the wrong tab for the whole launch, decided by which server was quicker.
  Nothing was persisted wrongly, so no test of the stored value could see it.
  Remember what was displaced, and put it back unless the listener has since
  made a choice of their own. forensic audit A1.
- **A share of the screen is a guess about every other row.** The player's
  cover took a fixed 36% of the height; a volume slider was added underneath
  months later and both players ran 41pt off the bottom of a 6.3 inch phone,
  on the screen the app is for. Measure what is left instead
  (`QuietCoverStack`, a `Layout`: one pass, no state), and check a layout
  claim with `assertPlayerFits` on a real screen, not by reading. forensic
  audit A10.
- **A test suite with one test fewer than it has may not have been
  compiled.** Building a `String.LocalizationValue` by hand in a test made
  the compiler use 8.5 GB and be killed with no error printed ("Build
  operation failed without specifying any errors"); the next build linked
  the previous object, without that test, and the run passed. Count the
  tests in a new suite's result. **A test that crashes the process does the
  same**: Xcode relaunches the rest ("Restarting after unexpected exit") and
  the summary can read "3 tests passed" for a suite of 7 with a failure in
  it. Never index an array in an assertion without checking its size first.
  docs/android/shared-code.md §14.
- **A `List` gives every `NavigationLink` inside it a disclosure chevron,
  including the ones in a grid sitting in one of its rows**, and a custom
  button style does not remove it. `navigationLinkIndicatorVisibility(.hidden)`
  does. forensic audit A9.
- **A `List` row fires every `NavigationLink` in it.** A series page drew its
  books as a grid in one row, and one tap pushed all three books, so Back
  walked through the other books before it reached the series (reported
  2026-10-10); an author's books and an artist's albums the same. A custom
  button style does not stop it. Never put more than one link in a `List`
  row: a page whose children open is a `ScrollView`
  (`CollectionDetailView.page`). `SeriesNavigationUITests` counts the Backs.
- **What QuietCast Pro means lives in one function, and the question is
  asked in one place.** `ProStore.isUnlocked` decides; `DownloadManager`
  asks, once, for each of the three ways a download can begin, not each
  screen with a button. A new way to start a download that does not go
  through `admits` is free for everyone. The other direction matters as much:
  **never gate anything already on the device**: playing, removing, retrying
  and resuming are not asked about, so a refund cannot strand audio a
  listener already has. `AppServices(pro:)` has no default on purpose (a
  defaulted store would spend the test host's real allowance), and the
  stand-in App Store (`-quietcastPro owned|free`) is debug only; `qc release`
  checks the Release binary for it. The price is set in App Store Connect,
  never in the app. state-of-the-app.md §3.67.
- **A sentence about money must not claim what the app cannot know.** A first
  draft of the failed-purchase message said "nothing was charged", which is
  false for a purchase whose receipt did not verify. Say what happened and
  what to do next. Likewise Family Sharing is said only when the App Store
  says the product has it. §3.67.
- **A plural form that drops its number must number the specifiers it
  keeps, or it crashes.** Arabic says "one track" with no numeral, so the
  `one` and `two` forms of `%lld tracks · %@` had no `%lld`; unnumbered, the
  `%@` read the *count* as an object pointer. SIGSEGV for 1 and for 2, on any
  screen that drew it, in one language nobody on the project reads. Three
  shipping strings, and `verify.py` had explicitly allowed it. Write `%2$@`.
  `apply.py` does when it writes the catalogue, `verify.py` refuses anything
  that would misbind, and `FormatArgumentTests` formats every plural in every
  language from the compiled bundles. §3.68.
- **A literal handed to a `String` parameter is verbatim, and invisible.**
  `navigationTitle(aString)`, `accessibilityHint(aString)`, a helper that
  returns `String`, a noun with `"s"` glued on: not localised, and never seen
  by the extractor, so the catalogue does not even list it as missing.
  Reading found a handful. The German tour found about forty, including the
  first heading on Home. Use `String(localized:)` or `CoreStrings.text`, with
  a real plural key, and fix a helper at its type. §3.68.
- **A Siri phrase is not a `Text`.** Nothing extracts an `AppShortcutPhrase`,
  and without `AppShortcuts.xcstrings` the build trains Siri on the English
  phrase in every language, with no warning. The evidence is
  `Metadata.appintents/root.ssu.yaml` in the built app. The phrases live in
  `tools/l10n/siri-phrases.json`; change one in `QuietCastShortcuts.swift`
  and `shortcuts.py` refuses until that file agrees. The same goes for the
  permission prompt: `Info.plist` holds one English sentence and needs
  `InfoPlist.xcstrings`. §3.68.
- **Text an adapter writes and a cache keeps is in the language it was
  fetched in.** "3 albums" is rendered when the page is fetched and stored as
  a string, so a phone switched to German kept reading it for an hour.
  `LibraryCache` pages now carry their language and are stale in another.
  The same shape as the relative date above. §3.68.
- **A bar whose height is the system's does not grow with its text.** At an
  accessibility text size the mini player's title rose out of the top of the
  tab view's fixed accessory capsule and its second line fell out of the
  bottom. Cap the Dynamic Type of anything inside a fixed-height system
  container and give the full size somewhere else. And a row of fixed-size
  circles needs a `ViewThatFits` second row: the player's five buttons ran off
  both edges. Run the tour at `large` after any change to a player. §3.70.
- **Screenshots come from the showcase library, never from a real one.**
  `-quietcastShowcase` (debug only) runs the real app over invented music,
  public-domain books and covers the app draws itself. The developer's library
  and both demo servers carry artwork nobody here may publish. §3.70.
- **A bundle that does not list English cannot be matched to it.** The Watch
  app is a bundle of its own; given a catalogue, it built with eight `.lproj`
  folders and no `en.lproj`, because a catalogue compiles one folder per
  language with something written and none of its three strings spelled its
  English out. An English listener whose second language is French would
  have been given the Watch app in French. `apply.py` writes the source
  language where a catalogue would otherwise have none; `qc release` checks
  the app, Core and the Watch app. There are **three** catalogues now, plus
  `AppShortcuts` and `InfoPlist`. §3.68.
- **`xcstringstool sync` calls a string stale when it was not handed the
  extractor that found it**, and `apply.py` now deletes stale strings, so the
  inputs matter. The App Intents processor writes its own
  `ExtractedAppShortcutsMetadata.stringsdata`; derived data also keeps the
  `.stringsdata` of source files deleted since. `tools/l10n/sync.sh` gets
  both right: use it, not the tools by hand. §3.68. **And a build that
  failed extracted only what compiled**: synced from one, the rest was
  "stale" and 18,000 lines left the app's catalogue (2026-10-18, restored
  from git). `sync.sh` now refuses while any source file has no
  `.stringsdata`; read the build's result before syncing anyway.

- **Replacing a `NavigationPath` with another value at the same depth can
  keep the page that was there**, with its `@State` and a `.task` that does
  not run again: the new entry's title over the old entry's contents. Seen
  on 2026-10-03 when the player's "Go to artist" replaced an album page; the
  rule about `DownloadGroup` above describes the opposite case, a value
  changing in place. Give a destination its value's identity
  (`.id(entry.id)`). state-of-the-app.md §3.72, forensic audit A33.
- **A target grown past its frame takes taps from whatever is under it.**
  The player's artist line grown to 44 points reached the "Streaming" line
  below, and a tap on the author revealed the server. Grow a target only
  where nothing else takes taps, or make two neighbours one target.
  state-of-the-app.md §3.72.
- **Three accessibility traps, all found by Apple's audit or its criteria
  (state-of-the-app §3.71).** A `.frame(width: 44, height: 44)` round a
  symbol makes the *tap* 44 points but leaves VoiceOver framing the glyph:
  Next track was 22 by 18 to VoiceOver. Use `quietHitTarget()`, or
  `quietMinimumTarget()` where the layout must not grow. `legibilityWeight`
  is **Bold Text**, not Increase Contrast, which is `colorSchemeContrast`:
  the cover wash read the wrong one for a month, so the setting that asks for
  it to go left it in place. And the audit's contrast check is not a gate: it
  reported text measuring 9.8 to 1 as failed. `PaletteContrastTests`
  measures the real tokens by the WCAG formula; a new colour goes through it.

- **Subscribing to a podcast is done by the listener's server, and the one
  thing the phone fetches from anywhere else is a cover.** The server searches
  the directory and reads the feed. The Add a podcast sheet draws each
  result's real cover from the directory's image servers (the developer's
  decision, 2026-11-15, after a sheet of lettered squares "does NOT look good
  at all"): through `PodcastArtwork.url` only, HTTPS only, and the in-app
  Privacy page, Help, `docs/quietcast-privacy.md` and the website say so.
  Anything else fetched from a third party is a new promise broken, not an
  extension of this one. The sheet still searches when asked, never per
  keystroke, and asks `ProStore` nothing. §3.94, §3.97.
- **A new screen is made of the design system's pieces or it is not
  finished.** The first Add a podcast sheet had its own header, its own
  squares for covers, a hand-filled capsule for a button and
  `.font(.system(size:))`; it worked and was rejected on sight. A sheet has
  a navigation bar; a cover is `QuietArtwork`; a group of rows is
  `quietCard()`; the main action is `.glassProminent`; a page about one
  thing is laid out as `CollectionDetailView`'s header is. And **a primary
  action is never a bare symbol in the bar**: Add a podcast is the first
  tile of Shows, as New Playlist leads Playlists in Apple Music. Go down
  design-system §9 before photographing, not after. §3.97.
- **Audiobookshelf answers 403 to someone signed in and not allowed, and
  `ServerHTTPClient.refusal` reads a 403 from it as a sign-in that failed.**
  Right for every call any user may make; wrong for an admin-only one, where
  a non-admin would be told their password was rejected, after a token
  renewal. Wrap such a call in `AudiobookshelfServer.asAdmin`, which asks
  `/api/me` who they are before deciding what to say. §3.94.
- **A new case of a Core enum is not found by the compiler in a `switch` that
  ends in `default`.** `CollectionDetailView.target()` would have told a
  genre "nothing to open", and `MediaEntry.actions` would have starred a
  genre by its name. After adding a role, a filter or a target, read every
  switch that names the case added before it. §3.95.
- **A tour whose tests all pass may have photographed nothing.** Twice on
  2026-11-15: a scratch simulator's saved Audiobookshelf session had been
  forgotten by the demo server, so every book and podcast stop was an empty
  screen; and Settings' rows are buttons, not cells, on iOS 27, so its loop
  photographed one page and stopped. Count the pictures and read them; a
  stop that must find something should assert that it did. §3.96.
  **A third time, 2026-12-28:** three of the App Store's pictures had been
  the Add a podcast sheet, or missing, since 1.3 put that tile first in
  Shows, in a showcase test that passed. A stop ends in
  `guard … else { return XCTFail(…) }` before `record`, so a failed stop
  leaves no picture. And a swipe does not close a sheet whose contents have
  scrolled: tap its Done. §3.122.

- **A player does not outlive the audio service that made it, and a play
  that failed is not a file that is bad.** iOS restarted `audiomxd` under a
  paused book (2026-11-17). The reset handler loaded the part again into the
  same `AVQueuePlayer`, which was orphaned: nothing played, downloaded or
  not, until the app was closed. And the item's error (`-11819`, media
  services were reset) went down the "file would not open" path, which
  deleted a whole 71 MB part of the book. Make the player again
  (`AudioEngine.rebuild()`); never delete a download without looking at the
  file (`DownloadManager.FileVerdict`). The earlier fix's test passed against
  a fake engine, which cannot die. state-of-the-app.md §3.98.

- **A stream refused part way through is a stall, not a failure.** `AVPlayer`
  answers a mid-file 401 by buffering for ever and posts nothing, so code that
  recovers from a failed item never runs (measured 2026-12-25). Audiobookshelf
  3.0 signs streams with a one-hour token, so this is every long book. Ask the
  server about the URL (`watchForRefusal`), and act only on a refusal. And
  **a failure nobody draws has not been reported**: `Status.failed` carried a
  reason for months that no screen read. state-of-the-app.md §3.99.
- **A task group is not a time limit.** It waits for every child before it
  returns, and `await task.value` does not hear cancellation, so racing a sleep
  against joined work waits for the work. Use `AppServices.answer(within:)`.
  And **after the last item ends the player holds nothing**: a rate or a seek
  does nothing until the file is loaded again (`reachedEnd`), and pausing
  there still sends one last tick. state-of-the-app.md §3.100.

- **A mode that carries from one queue to the next must not act where nothing
  shows it.** Repeat all, chosen for an album, stayed on for every book after
  it; the book player has no repeat button, a book is a queue of one, and so a
  finished book was its own next item and started again a minute back
  (2026-12-21). Ask `PlaybackQueue.repeatInEffect`, never `repeatMode`, before
  moving through a queue. It took the phone's own saved queue to see it: read
  the device's records before auditing the code for a third time.
  state-of-the-app.md §3.102.
- **The player's clock is not the listener's place while a seek is in flight.**
  A book loads at zero and seeks; a pause in between read the zero and reported
  it to the server. Ask `isSeeking` before reading `engine.currentTime`. A test
  over real files passes against the fault; hold the seek with `FakeEngine`.
  state-of-the-app.md §3.103.
- **A server's id is the library's; its object is the session.** Signing in
  again keeps the id and makes a new object, so anything that keeps a server
  compares by object (`holdsTheSameServers`) and re-attaches on
  `ServerStore.attachment`, never on `connectedKinds` alone. And there is
  **one live object for each saved server**: two share one rotating
  Audiobookshelf refresh token and one of them is refused later.
  `connect(at:)` checks a live server; it does not build another.
  state-of-the-app.md §3.105.
- **A server may have two addresses, and it is still one object with one
  id** (1.4, `ServerRoute`). The live server moves between its main address
  and its home one (`follow`); nothing builds a second object or mints an id.
  **A URL written down names the address it was made at**, so anything
  fetched later goes through `SigningServers.request(for:)` or an adapter's
  `signedRequest`, which ask at the address in use, and what is playing is
  moved by `PlaybackController.serverMoved`. Home is used when an
  unauthenticated question is answered there (`AddressProbe`), never because
  of a network's name: reading one needs location permission. And **Foundation
  parses `:4533443` as a port**: an address goes through
  `ServerStore.parseBaseURL`. state-of-the-app.md §3.111.
- **A task that waits and then sends must not be the handle anything
  cancels.** `ProgressCoordinator.scheduleFlush` replaced its timer by
  cancelling it, and the timer's task was the one sending: a save had five
  seconds, and on a weak signal none arrived for eleven minutes at a time (82
  cancelled in one day, read off the phone on 2026-12-27). Send from a task
  nothing holds, one at a time. And **a retry on a timer does not happen in
  a suspended app**: what is owed at a pause is tried again inside the same
  background time (`flushBeforeSuspension`). state-of-the-app.md §3.113.
- **Anything that talks to a listener's server sends their headers, or it
  reaches a server behind an access gateway as a stranger** (1.4,
  `RequestHeaders`). A transport is made by `HTTPTransports.make`, never
  `PlatformHTTP.makeTransport`; a request made any other way (a stream, a
  download) goes through `RequestHeaders.shared.applied(to:)`. They are for
  the main address only, never the one at home, and a redirect off the origin
  drops them (`RedirectPolicy.stripped`). And **an Audiobookshelf API key is
  typed with no username**: the server is asked whose it is before the
  library's id is matched (`ServerStore.test`), or the sign-in mints a new
  one. It is kept as the bearer token it is sent as, so anything that words
  a sign-in or a refusal asks `ServerStore.signsInByAPIKey` first: the
  developer's phone, signed in by a key, was shown a password field and
  told its "username or password" was rejected. state-of-the-app.md §3.114,
  §3.115.
- **Plain http is let through to three places and no more: the home
  network, a tailnet's names (`ts.net`) and its addresses
  (`100.64.0.0/10`).** The last two are App Transport Security exceptions
  the developer decided on 2026-12-27, and Apple asks for each to be
  justified: the sentence is in `docs/quietcast-review-notes.md`, which has
  four characters to spare. Another exception is a new decision, with
  `settingsAreTheDecidedOnes` and that sentence changed together.
  `PlaintextPolicy` predicts what iOS will do from the same `Info.plist`,
  ranges included, and `TransportSecurityTests` measures that it is right.
  state-of-the-app.md §3.116.
- **A `where` after several `case` patterns guards only the last of them.**
  `case .a, .b, .c where x:` takes `.a` and `.b` always. A first draft told
  every listener whose server timed out to check Tailscale; the test that
  asked about a server that is not on Tailscale caught it. §3.116.
- **A text field over a secure field is a sign-in to iOS**, whatever
  `textContentType(nil)` says: Passwords on the keyboard, and "Save
  Password?" when the secure field goes away, over whatever is on screen
  (it took a UI test's taps). A secret that is not a password is
  `.oneTimeCode`, and its field is not made again after saving. §3.115.
- **A view that rewrites its own field has not been edited by the listener.**
  Saving the address at home puts the saved form back in the field, and an
  `onChange` that cleared "Saved…" on any change cleared it as it appeared.
  Found only in the picture. §3.111.
- **A button is not words.** A steering wheel's Play is
  `ResumeTrigger.remoteCommand`, which never starts a finished book over;
  `listenerAsked` (Siri's "play") does. And something asked for with no
  window has a time limit: it is cancelled with its caller, and it does not
  start later by itself except through `serverCameBack`. §3.105.
- **A cue is the phone's guess, made before any server is attached.**
  `bootstrap()` hands the servers to nothing, so a launch cue comes from the
  phone's own record, and a pull that leaves out "the active item" left out
  the cue for ever: another device's place never arrived and Play wrote the
  old one over it. A pull may replace anything not playing
  (`ProgressCoordinator.takesRemote`), and the cue or the paused item
  follows (`moveCue`), **and is a cue from then on**: left "listened to",
  an episode finished elsewhere was put at its start and reported zero,
  not finished, as the player moved on (seen on the phone, past a green
  suite). What is playing is never moved. Two things keep a
  paused listener where they are: **the server's echo of the phone's own
  pause is not another place** (same position, later date; moving to it
  costs the resume rewind at every pull), and a place the server has not
  been sent is the phone's, whatever the dates say.
  state-of-the-app.md §3.108, §3.109.
- **A pause with no window is the last thing the process does.** iOS
  suspends it seconds later; anything owed to a server goes now, under
  `runInBackground`, not on a timer (`onPaused`, as for a finish). §3.108.
- **Two samples that differ in one way you noticed differ in others you
  did not.** A car screen dead to touches (the system's
  `CarPlayTemplateUIHost` spinning, 500 log lines a second) was put down
  first to Now Playing pushed 107 ms after the root, then to a list
  arriving while the screen was still opening, and a fix was written for
  each. The phone disproved both: every late run that was fine had Now
  Playing over the list by then. Vary one thing on the device, in turn on
  one build, before writing the fix. §3.108.
- **Cards over a list that scrolls hang a car's screen.** Four cards and
  two rows handed over while Resume was showing: three times of three, and
  the same build with rows alone never in six. So
  `CarPlayContent.resumeLayout` draws cards with at most one row under
  them and anything longer as a plain list. **The line under Resume is a
  row to the car** ("Can't reach your server", or the one about QuietCast
  Pro): it takes that one place, which is why `hasFootnote` has no
  default. Do not put a
  `CPListImageRowItem` of cards over rows that may not fit. No simulator
  has a car's screen: launch the phone's debug build with
  `devicectl … launch … -- -quietcastMuted` and drive CarPlay Simulator.
  §3.108.
- **A tour's label file is not what VoiceOver says.** `app.snapshot()`
  lists elements hidden from accessibility and images inside a button that
  is read as one element: an audit written from the files named a dozen
  "decorative icons read aloud" that never were. `qc uitest audit` is the
  check. And **a tab's safe area ends at the tab bar, not at the mini
  player above it**: anything drawn at the foot of a tab asks
  `AppRouter.miniPlayerTop`. state-of-the-app.md §3.117.
- **A cover's picture can change under the name it already has.** A
  Navidrome playlist's cover is `pl-<id>` empty and still `pl-<id>` with
  songs in it, and the server hands the old picture out once more after the
  change. The artwork cache is keyed by URL. Whatever changes a playlist's
  songs goes through `AppServices.renewCover`; a fix that waited for a new
  name passed its tests and left the blank disc on screen. §3.117.
- **A value worked out in `body` from a phase set inside `withAnimation` is
  worked out for the end of the animation**, and SwiftUI blends towards it
  over the whole duration. The marquee's edge fade stayed square for the
  first seconds of a thirty-second scroll, and a render at a chosen offset
  passed. Make the view `Animatable` so it is given the phase on each
  frame (`MarqueeTrack.EdgeFade`). §3.117.
- **Anything that can read the shared cookie jar or URL cache calls
  `LegacyHTTPState.ensurePurged()` first.** The launch purge runs off the
  main thread (1.4), so its order is by construction, not by timing. Every
  session here is ephemeral and cannot see what it removes; the one thing
  that can is a remote `AVURLAsset`, made in one place
  (`PinnedStream.playerItem`), which makes the call. A second one made
  without it sends an old build's refresh-token cookie.
  state-of-the-app.md §3.120.
- **An edit to a saved server keeps its id; only a sign-in that is not an
  edit may mint one.** `ServerStore.test(…replacing:)`, passed by the form
  from the descriptor it was made from. And **a view's form is filled once**,
  not on every appearance: a pushed page popping threw an unsaved edit
  away. §3.119.
- **A sheet sized from its own safe-area insets resizes itself for ever**:
  they change with its height. `QuietSheetHeight`. And
  **`.buttonStyle(.glass)` pads its label by an amount that grows with the
  text size**, so a "fixed" button beside a flexible one is not fixed. §3.120,
  §3.121.
- **Glass goes on a `Menu`, never inside its label**: a menu draws glass of
  its own round a label that has some, and the player's More was a capsule
  the width of its column with no circle in it. And **to a UI test a menu is
  two buttons in one frame, and its items have no identifier**: find an item
  by the symbol of the image in it (`QuietCastRobot.moreItem`). **At an
  accessibility text size the system draws a menu with no images at all**,
  so there an item is found by its words, in English only
  (`canFindMoreItems`). §3.118.
- **A `VStack` cannot tell a row how much height is left, so
  `ViewThatFits` inside one always takes its first form.** The player's
  actions took four full-width rows at the largest text and ran 119 points
  off the screen, worse than the six controls they replaced.
  `PlayerBandStack` measures the other bands and offers the last what
  remains. And **a quick lane at one text size proves that size**: the
  Output sheet's speakers were under the fold at large text, found only by
  the full tour. §3.118.
- **A Music Assistant command that acts is never sent twice.** A question
  may be asked again on a fresh connection; `play_media` may not, or a
  speaker and the phone both play. `SpeakerStore.repeatable`. §3.120.
- **Music Assistant's 401 looks like a gateway's.** It answers with
  `WWW-Authenticate: Bearer realm=…`, which `ServerHTTPClient.refusal` reads as
  a sign-in page in front of the server, so `SpeakerStore` has a transport of
  its own. state-of-the-app.md §3.101.

## The standing warning

Unit coverage has never been this project's problem. **Every serious bug here
shipped past a green suite**: downloads saving error pages as audio, a progress
outbox that never drained, a Library tab empty over a full library, an album
cover collapsing to zero height, an end-of-track observer firing for every item
in the process. None of them are visible to a test that does not run a real
server, a real clock or a real screen.

When you add a regression test, **confirm it fails against the unfixed code**
rather than assuming it covers the fault.

Run it. Then read the log.

That includes a snapshot or rendering test, and it is not automatic just
because it renders something real. `MiniPlayerBarSnapshotTests` (state-of-
the-app.md §3.23) passed with the actual fix deliberately reverted, because
its harness wraps the view in an explicit `.frame(width:height:)` that hands
`HStack` an unambiguous size proposal, not the ambiguous one the real
`tabViewBottomAccessory` container apparently gives it, which was the entire
bug. A passing test proves the fix only once you have watched it fail first.

**And a test that reads the built app can pass against a fix that has been
taken out.** `PermissionPromptTests` reads `InfoPlist.strings` from the app
bundle. Run with the translations removed, it passed: removing a resource
from the project does not remove what the last build already copied into the
products. It failed, eight times, only once those stale files were deleted
too. To watch such a test fail, delete the product as well as the source.

**An unreachable URL is not a neutral stand-in for a real audio file.**
`AVQueuePlayer` discards an item it cannot load and advances by itself, which
is indistinguishable from a track boundary at the controller's level. Tests
using `https://example.test/…` passed only because they yielded for
microseconds and the load had not failed yet; one 30ms wait and the whole album
ran through with nothing playing. It also hid a real fault (§3.37). Anything
exercising queue transitions uses `TestAudio.makeFiles`: real local WAVs.

A test that decides for itself the very ordering the bug is about proves
nothing. §3.31's first attempt posted the end-of-item notification for
`playingPlayerItem`, which makes the handler's own identity guard true by
construction, and **passed against the unfixed code**. The version that
worked posts for the head of the *player's* queue, and the one that settled it
plays real files through a real `AVQueuePlayer` and lets AVFoundation choose
the timing. When the bug is a race, own neither side of it in the test.

**Confirm a UI fix against the specific input that broke, not a convenient
one.** Two "fixed" reports in §3.23 were each verified against a short title
when the bug only manifested with a long one: the report said which title
broke; testing a different one and generalising from it is how the same bug
shipped twice more.

The same discipline applies to a diagnosis, not only a fix: **reasoning from
the code alone can be confidently wrong.** A "42-track playlist showing 14"
report was first diagnosed as a `ForEach` identity bug: a real fault, fixed,
and *not* the cause. Querying the real Navidrome server directly (read-only,
`getPlaylists.view` vs `getPlaylist.view`) found the true cause, a stale
`songCount` from the server's own `.m3u` import, in minutes. When a report
doesn't reproduce from reading the code, check the real server or device
before writing up a cause, not instead of it.

**A clean compile is not evidence a fix works, and a number moving in the
right direction is not the same as the bug being gone.** state-of-the-app.md
§3.28 shipped two "fixed" reports for a navigation bug, each a real,
correctly-implemented change, neither the actual cause: one cut a
six-times-duplicated action down to twice, which is progress, not zero, and
was reported as done anyway. A third attempt then shipped a plain typo (a
`NavigationLink` left pushing the old type after the destination registration
was changed to a new one) *past a clean build*, because `NavigationLink`
is generic over any `Hashable` and the mismatch is a runtime failure, not a
compile-time one: the same shape of blind spot the type checker always has
for anything resolved dynamically. The standard that actually closed it,
applied from the first attempt rather than the fourth: when a report comes
with concrete evidence, a call count, a specific console line, a
reproducible tap sequence, re-check *that exact evidence* after every fix,
not just whether the change compiles or sounds right; assume more than one
independent cause can be stacked behind one visible symptom, so finding a
real bug is not license to stop looking; and when asked to investigate "line
by line," read the *whole* path fresh rather than re-inspecting whatever was
already fixed last.
