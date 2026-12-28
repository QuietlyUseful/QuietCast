# QuietCast: architecture

## The one rule

**Everything that makes a decision lives in `QuietCastCore`. The app target
holds views.** A view asks Core what to show and tells Core what was tapped. So
almost all of the app's behaviour can be tested without a simulator screen or a
view, and it is: more than 1,700 tests, most of them against Core.

## Layout

```
QuietCastCore/            the framework: every decision
  Servers/                the MediaServer protocol, with one adapter per server
                          (NavidromeServer over the Subsonic API,
                          AudiobookshelfServer over its REST API); ServerStore
                          (which servers you have added); the HTTP client,
                          certificate pinning and credential redaction; a
                          server's two addresses (ServerRoute, AddressProbe)
                          and its request headers; SpeakerStore (your Music
                          Assistant); the library, search and Home stores;
                          LibraryCache
  Network/                the transport every request to a server is made
                          through, and the watch for a change of network
  Playback/               PlaybackController (the transport, over AVQueuePlayer),
                          PlaybackQueue, TimelineCursor, the audio session,
                          PinnedStream (audio from self-signed servers),
                          ResumeRule (what may start playing on its own)
  Downloads/              DownloadManager (background URLSession), DownloadStore,
                          manifests, OfflineLibrary (what plays with no network),
                          the podcast auto-downloader
  Sync/                   positions and "finished", pushed to Audiobookshelf
  Store/                  ProStore (the only place that decides what QuietCast
                          Pro unlocks), Purchases (StoreKit 2 behind a protocol)
  Media/                  MediaID, Timeline, PlaybackItem, artwork and lyrics
  Podcasts/               new-episode detection and notifications
  Watch/                  what the phone tells the Watch, and when
  Widgets/                what the widgets show, as a file both processes read
  Showcase/               an invented library used for the App Store pictures
                          (debug builds only)
  CarPlayContent.swift    what the car screen offers, as plain data
  AppServices.swift       the wiring, owned in one place

QuietCast/                the iPhone app: views
  App/                    the root, tabs and routing
  DesignSystem/           the shared visual components
  Features/               Home, Library, Search, Player, Downloads, Settings,
                          ServerSetup, Onboarding, Pro
  CarPlay/                the CarPlay scene and templates
  AppIntents/             Siri and Shortcuts
  Services/               artwork caches, notifications, background refresh

QuietCastWatch/           the Apple Watch app: a remote for the phone's player
QuietCastWidgets/         the Home Screen and Lock Screen widgets
QuietCastTests/           unit, integration and snapshot tests
QuietCastUITests/         drives the real app against public demo servers
tools/                    the Xcode project generator; localisation tooling
```

## Decisions worth knowing

**`AppServices` exists because CarPlay is a second scene.** The car can connect
before the phone's window exists, or instead of it when the phone is locked in a
cradle. Stores owned by a SwiftUI `App` would mean the car signing in
separately and keeping its own idea of what is playing. `AppServices` owns them,
and whichever scene arrives first starts it.

**`Timeline`: every item is a list of parts**, even a three-minute song (the
one-part case). A multi-file audiobook is therefore not a special case: the
transport, the scrubber and resume all speak *item time*, and
`TimelineCursor` maps it to a part and an offset within it.

**`MediaID` is the identity of everything**: the server's id, the kind, the
server's own id for the item, and an optional sub-id (a podcast episode inside
its show). Downloads, saved positions and saved queues are all filed under it,
which is why `ServerStore` takes care never to give the same server a new id
when you sign in again.

**One choke point per rule.** What Pro unlocks is decided in one function
(`ProStore.isUnlocked`) and asked in one place per way a download can begin.
Every request to a server that needs a credential is signed in one place
(`PinnedURLSession`), for that request only. Anything that resolves artwork goes
through one resolver. When a rule lived in two places, the copies drifted, and
that is recorded in [CLAUDE.md](../CLAUDE.md) more than once.

**A server may have two addresses, and it is still one server.** Since 1.4 a
server can have an address at home beside its main one. The live object moves
between them; nothing builds a second server or gives it a new id, so
downloads, positions and queues stay where they are. A URL written down names
the address it was made at, so anything fetched later is asked for again at
the address in use.

**Downloaded means downloaded.** Anything on disk plays from disk without asking
the server first, because a slow connection does not fail a request, it holds
it for up to two minutes. A download captures everything needed to play the
item, chapters included.

**Nothing already on the phone is ever locked.** Playing, removing and resuming
downloads are never asked about Pro, so a refund cannot strand audio you
already have.

## The Xcode project is generated

`tools/generate_xcode_project.rb` writes `QuietCast.xcodeproj` and its three
schemes from the folders on disk. A new file that is not in the generated
project fails with `cannot find 'X' in scope`. The generated output is
committed, so building needs only Xcode.

## Languages

English (with a separate US English), Dutch, French, German, Italian,
Portuguese (Brazil), Spanish and Turkish: the app, Core, the Watch app, Siri's
phrases and the permission prompt. String Catalogs throughout; `tools/l10n/`
keeps them in step and refuses a translation that would crash at runtime (a
format specifier dropped or misnumbered).
