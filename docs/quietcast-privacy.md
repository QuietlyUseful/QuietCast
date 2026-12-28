# QuietCast Privacy

Rewritten 2026-08-10. The previous version described the RSS-era app, directory
search, publisher feeds, a Quietly Useful search proxy, none of which exists
any more. **Every claim below should be re-checked against the code before
submission**, because this document is what App Store copy is drawn from.

**Amended 2026-10-02** for QuietCast Pro (the in-app purchase), and checked
against the tree on that date. The public version of this document is live at
`quietlyuseful.co.uk/quietcast/privacy`; its source is
`docs/website/quietcast-privacy-page.html`, and the two must say the same
thing.

QuietCast is a client for servers the listener already runs. It has no catalogue,
no directory, and no backend of its own.

## Where data goes

**Only to the user's own servers, with one exception since 1.3.** Navidrome for
music, Audiobookshelf for audiobooks and podcasts, at addresses the user types
in. Quietly Useful operates no service this app talks to.

**The exception: covers in Add a podcast** (the developer's decision,
2026-11-15). A server's admin searching for a show to add is shown each
result's real cover. The search itself is made by their server; the pictures
are fetched by the phone from the podcast directory's image servers (Apple's,
`*.mzstatic.com`) or, for a feed typed in by its address, from that podcast's
own host. HTTPS only (`PodcastArtwork.url`), no credential (a request is signed
only for a URL on one of the listener's servers), no cookie kept (the session
is ephemeral), and only on that screen. What those hosts learn is what any web
server learns from a request for a picture: the phone's address and that
QuietCast asked. **The live privacy page, the in-app Privacy page and Help
must all say this before 1.3 ships**; the in-app two do (state-of-the-app
§3.97), the website source does, and the live page has since 2026-12-26.

| Data | Where it lives |
|---|---|
| Server addresses, usernames | On device (`ServerStore`, in `UserDefaults`). An address with a password in it is refused, so none of them holds one |
| Passwords and tokens | **Keychain**, keyed by server id: never in app storage. True since 2026-10-03; before that, copies sat in saved cover URLs, the system's URL cache and its cookie jar (state-of-the-app §3.73) |
| Request headers a listener adds for a server behind an access gateway (1.4) | **Keychain**, in a service of their own beside the sign-in. Sent only to that server's main address, never to its address at home, and taken off a request that a redirect sends elsewhere (state-of-the-app §3.115) |
| Playback positions | On device, and pushed to Audiobookshelf |
| Downloaded audio | App container, Application Support, excluded from iCloud backup |
| Browse results | On-device cache (Caches), discardable |
| Settings | `UserDefaults` |
| Whether Pro was owned at the last check, and free downloads used | `UserDefaults` (`quietcast.pro.lastKnownOwned`, `quietcast.pro.freeDownloadsUsed`). On device only |

**Music Assistant, since 1.3.2 and only if connected** (§3.101): a third server
the listener runs, at an address they type or accept: `MusicAssistantFinder` browses for
`_mass._tcp` while its settings page is open. The password is exchanged for a
token and not kept. It is sent the item's id on their
own server, the ids queued after it, the position and the speed, when a speaker
is chosen; it is asked for its list of speakers when the player's sheet or its
settings page or the Servers page opens, and what the speaker is on while
something handed over is playing there. With the speaker's controls open
(§3.110) it is also asked how loud that speaker is, and it is sent a volume, a
skip or a change of track when the listener makes one. The token has a Keychain service of its own
(`PlatformCredentials.speakers()`) and goes only to that address. Plain HTTP is
used only where iOS lets it through: an address it counts as local or, from
1.4, a tailnet's name or address (state-of-the-app §3.116).

**Positions leave the device**, to Audiobookshelf only, because resuming a book
on another device is the point of the feature. Music positions do not: Subsonic
has no per-track resume position, so music resume is local-only.

Audiobookshelf's own server records what its user played: that is the user's
server, under the user's control, and outside this app's reach.

## QuietCast Pro

Added 2026-10-02. One optional, non-consumable in-app purchase, made through
StoreKit 2 (`StoreKitPurchases`, `QuietCastCore/Store/Purchases.swift`).

- **Apple takes the payment.** The app never sees a card, a name or an email
  address, and there is no account of ours to attach a purchase to.
- **Ownership is asked of the App Store, on the device**
  (`Transaction.currentEntitlements`, and `Transaction.updates` for a
  purchase made elsewhere, a parent's approval or a refund). The last answer
  is remembered in `UserDefaults`, so a car that connects before anything has
  asked draws the right tabs.
- **Nothing about a purchase is sent anywhere by this app.** There is no
  receipt validation server, because there is no server.
- The developer receives Apple's ordinary sales reports: totals by country
  and date, nothing that identifies a buyer. That is Apple reporting to a
  developer, not the app collecting anything.

**The "Data Not Collected" answer is unchanged.** Apple's "Purchases" data
type means purchase history *collected by the developer or its partners*;
this app transmits none, and holds only a yes or no on the device.

## Android (added 2026-10-23)

Checked against `android/` and the 1.2 (7) release build on that date. The
public page says all of this; the rest of this document still describes iOS.

| Data | Where it lives on Android |
|---|---|
| Server addresses, usernames, settings, Pro's last answer | `FileKeyValueStore` (`preferences.plist` in the app's files): Foundation's `UserDefaults` keeps nothing past the process on Android |
| Passwords and tokens | One file per server in `noBackupFilesDir/credentials`, sealed with AES-256-GCM by a key generated inside the Android Keystore (`KeystoreSealing`). The key cannot be exported; uninstalling deletes it |
| Downloads, caches, positions, queues | The app's private storage |

- **Backup:** `android:allowBackup="false"` in the release manifest, so nothing
  goes to the Google account's backup. From Android 12 a device-to-device
  transfer may still copy app files; the sealed sign-ins cannot open on the
  new phone, so the listener signs in again.
- **Code in the APK:** AndroidX, Media3, OkHttp, Skip's runtime; Play Billing
  when it lands. No analytics, crash reporting, advertising ID or Google Play
  services (checked in the 23 Oct release APK).
- **Permissions:** `ACCESS_LOCAL_NETWORK` (asked at Connect, local addresses
  only), `POST_NOTIFICATIONS` (asked when new-episode alerts are turned on),
  and install-time: internet, network state, media-playback foreground
  service, user-initiated jobs, boot completed, wake lock. No `AD_ID`.
- **Surfaces:** the media session (notification, lock screen, Bluetooth),
  Android Auto (lists and covers through `CoverProvider`, whose URIs carry no
  credential), Google Assistant voice requests (`onSearch`).
- **Pro:** Google Play Billing (not in the 23 Oct build). The page says Google
  gives developers an order record for refunds and tax, and makes no narrower
  claim about what that record holds.
- **User-Agent** reads `QuietCast/1 (Android; …)` until Core can read the
  version on Android (shared-code.md §14); the page says only "its version".

## Credentials

- Audiobookshelf exchanges the password for a token during login, and **the
  password is discarded** at that point rather than kept for a session it can no
  longer be used to establish.
- Subsonic re-salts a token per request, so the password must be kept. It is in
  the Keychain.
- **Cover URLs carry no credential.** A cover is signed by the server it is on
  at the moment it is fetched (`PinnedURLSession.data(from:)`): Navidrome's in
  the query, Audiobookshelf's as a header, and only for a URL on that server's
  own address. So nothing that keeps a cover URL, a download record, the saved
  queue or the artwork cache, keeps a credential, and anything written to disk
  is redacted whoever wrote it (`CredentialRedaction`).
- Streaming and download URLs carry authentication **in the query string**,
  because `AVURLAsset` has no supported way to send headers. They are held in
  memory while an item plays or downloads; the one copy on disk is a
  part-finished download's resume record, which the system writes, which sits
  in the download folder that is excluded from backup, and which is deleted when
  its server is removed. **URLs are never logged whole**, only their path, and an
  error is logged by its shape and code: a `URLError`'s description is its whole
  URL. Anything added to logging must keep that rule.
- **No connection keeps anything on disk.** The server connections and cover
  fetches are ephemeral sessions with no URL cache, and downloads take no
  cookies. Audiobookshelf's sign-in sets its refresh token as a cookie as well
  as returning it; that cookie lives in memory only.
- **An address with `user:password@` in it is refused.** Foundation sends one as
  HTTP Basic, and an address is stored as plain text.
- A self-signed certificate can be pinned by SHA-256 (`ServerTrust`), for home
  servers without a public certificate.

## Network use

Only these, and all to addresses the user supplied:

- Authentication, browse and search against the user's servers.
- Cover art.
- Audio streaming and downloads.
- Playback position sync to Audiobookshelf.

One more, which is not the app talking to anyone of ours: **StoreKit talks to
the App Store** for the price and ownership of QuietCast Pro. Apple's
framework, Apple's servers, the buyer's own Apple Account.

The app asks for **local network access** (`NSLocalNetworkUsageDescription`,
translated into every language the app ships in since 2026-10-02), because a
home server is usually on the LAN, and for **notifications**, only at the
moment the listener turns on new-episode alerts. Nothing else: no location,
contacts, photos, microphone, camera or tracking. There is no directory
search, no RSS fetching from publishers, and no third-party analytics or
crash reporting.

## Cover art and certificate pinning

Added 2026-08-20. Cover art is fetched from the user's own server, and, since
that date, **through a session that honours a pinned self-signed
certificate**, the same one the server connections use. Before that, the three
artwork paths (lock screen/CarPlay, Watch, in-app cache) used
`URLSession.shared` and simply failed for anyone on a self-signed certificate.
No image is fetched from anywhere but the server that owns it.

## Other surfaces the app publishes to

Added 2026-08-20. All three existed before this section did: the document was
written before them and never caught up, which matters because this is what App
Store copy is drawn from. **None of them changes the "Data Not Collected"
answer**: every one is a system framework on the user's own devices, with no
network hop and no third party.

| Surface | What is sent | Where it goes |
|---|---|---|
| **Apple Watch** (`PhoneWatchConnectivityCoordinator`) | Title, subtitle, chapter title, position, duration, rate, and a downsized JPEG of the cover | To the paired Watch over `WCSession`, device to device. Only when a Watch is paired *and* the Watch app is installed: see state-of-the-app §3.32 |
| **Lock screen / CarPlay** (`NowPlayingPresenter`) | The same now-playing fields, plus artwork | `MPNowPlayingInfoCenter`, an on-device system service |
| **Siri and Shortcuts** (`QuietCastIntents`, `MediaItemEntity`) | Transport commands, and since 2026-09-27 "play <title> in QuietCast": titles and "Album · Artist" lines from the listener's own library, found by searching their own servers when Siri asks, and the current item of each saved queue as suggestions | Handled in-process on the device. Nothing is indexed into Spotlight and nothing is sent anywhere; Siri reads the titles from the app when it asks. "Data Not Collected" is unchanged. Told to the developer before shipping, as the brief asks |

Worth stating plainly for the listing: **cover art sent to the Watch is fetched
from the user's own server** and re-encoded on the phone. It is not sourced from
anywhere else and does not pass through any service of ours.

## App Store privacy answers

Expected, assuming nothing above changes:

- Data collected: **none**.
- Tracking: **no**.
- Third-party advertising: **no**.

Revisit before submission if analytics, crash reporting, accounts or any
Quietly Useful service is added. The in-app purchase did not change them (see
QuietCast Pro above): re-checked 2026-10-02.

The privacy manifest declares `UserDefaults` access for settings. Before upload,
run Xcode's Privacy Report and confirm whether the file-size metadata used for
storage summaries triggers a required-reason API declaration.

## Deletion

- Removing a server clears its Keychain credential, any request headers kept
  with it, its live connection, its
  cached browse results, and the resume records of its part-finished downloads,
  each of which holds a signed request (from 2026-10-03).
- From 2026-10-03, each launch also empties the system's shared URL cache and
  cookie jar, where earlier builds left signed URLs and Audiobookshelf's
  refresh token, and the first launch deletes the cache's files outright.
- **Keychain items outlive the app**, so from 2026-08-20 QuietCast also sweeps
  orphans at launch: any stored secret with no configured server behind it is
  deleted. That covers a credential left by a deleted install, iOS does not
  remove them when an app is deleted, and any that a failed removal left
  behind. The sweep reads attributes only and never the secrets themselves.
- Removing a download deletes its audio and its manifest together, so no orphan
  files are left addressable-but-invisible.
- The storage limit deletes only completed downloads, never a part-finished one,
  anything marked Keep, or whatever is playing.
- "Unidentifiable files" under Settings → Storage removes downloaded audio left
  behind by an earlier build's folder naming. It is reported and deleted only
  when the user asks, never on sight.

## Copy that is safe to use

> Your library stays on your own server. QuietCast talks to it and nothing else.

Avoid any claim about blocking or skipping advertisements: publisher audio may
contain sponsor messages, and the app does not alter audio content.
