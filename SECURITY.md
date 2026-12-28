# Security

## Reporting a problem

Please use GitHub's **private vulnerability reporting**: the "Report a
vulnerability" button on this repository's Security tab. It reaches the
developer privately. Please do not open a public issue for anything that could
put someone's server or password at risk.

## How QuietCast treats your server and your password

QuietCast talks to the servers you add: Navidrome, Audiobookshelf and, if you
connect one, your own Music Assistant. There is one stated exception: when an
Audiobookshelf admin searches for a podcast to add, each result's cover is
fetched from the podcast directory's image servers, over HTTPS, with no
credential and no cookie kept (`PodcastArtwork` in
`QuietCastCore/Podcasts/PodcastDirectory.swift`). There is no backend of its
own, no account, no analytics, no crash reporter and no third-party code: the
only frameworks it links are Apple's. Where to look for each claim:

| Claim | Where it is in the code |
|---|---|
| Passwords, API keys, tokens and any request headers you add live in the **Keychain**, marked **this device only**: never synced to iCloud Keychain and never restored onto another device | `QuietCastCore/Servers/KeychainCredentialStore.swift` |
| Server addresses and usernames are kept in app settings; an address with a password inside it is refused, so none of them holds one | `QuietCastCore/Servers/ServerStore.swift` |
| **HTTPS everywhere**, with three exceptions and no more: plain HTTP to addresses on your local network and, since 1.4, to a Tailscale name (`ts.net`) or a Tailscale address (`100.64.0.0/10`), where Tailscale encrypts what passes between your devices. Arbitrary insecure loads are not allowed, and the app works out what iOS will allow from the same settings, so it can say so as you type | `QuietCast/Info.plist`, `PlaintextPolicy` in `QuietCastCore/Servers/ServerTrust.swift` |
| **Self-signed certificates** are trusted only after you approve them, by **SHA-256 fingerprint**, per host and port, and the pin is enforced for browsing, streaming and background downloads alike | `ServerTrust.swift`, `PinnedURLSession.swift`, `QuietCastCore/Playback/PinnedStream.swift` |
| A changed certificate on a pinned server is reported as a changed certificate, not silently accepted | `ServerTrust.swift` |
| **Credentials are never written to disk inside a URL.** Cover-art and stream URLs are signed only at the moment of the request; anything saved goes through redaction first | `QuietCastCore/Servers/CredentialRedaction.swift` |
| The `Authorization` header, and any request headers you added, are dropped when a redirect leaves your server | `RedirectPolicy` in `ServerTrust.swift`, `QuietCastCore/Servers/RequestHeaders.swift` |
| **Request headers** (a service token for an access gateway, since 1.4) are sent only to the server's main address, never to its address at home | `RequestHeaders.swift` |
| **An address at home** (since 1.4) is used when the server answers there. The question asked of it carries no password or key, and the name of your Wi-Fi is never read | `QuietCastCore/Servers/AddressProbe.swift`, `ServerRoute` in `MediaServer.swift` |
| Network sessions are ephemeral, with no shared URL cache or cookie jar, so nothing your server sends lingers in the system's caches | `PinnedURLSession.swift`, `ServerHTTPClient.swift` |
| Logs never carry addresses, paths, titles or server text: an error is logged by its kind and code only, and a test reads the source to keep it that way | `LogSafe` in `QuietCastCore/App/StoreFile.swift` |
| Downloaded audio is excluded from iCloud backup, and encrypted until the phone is first unlocked after a restart | `QuietCastCore/Downloads/DownloadStore.swift` |
| Removing a server deletes its stored credential from the Keychain | `ServerStore.swift` |

## What was looked for, and found

Before the first App Store submission the code went through a dedicated
hardening pass: credentials at rest, in logs and in transit, transport
security, behaviour against a hostile or broken server, and concurrency. Among
what it found and fixed:

- The API client ignored certificate pins for one kind of request, so a pinned
  server's API calls were not actually pinned. Fixed, and tested against a real
  TLS server inside the test process.
- `AVPlayer` does not honour pins, so a self-signed server could be browsed but
  not played. Audio from pinned servers now streams through a pinned loader.
- Background downloads answered no certificate challenge.
- Copies of credentials had reached saved cover URLs, the system URL cache and
  its cookie jar. They no longer do, and existing copies are cleaned up.
- About forty log lines could carry a URL, a host or server text. Replaced, with
  a test that fails if one comes back.

Each fix has a test that was run against the unfixed code and seen to fail.
Some behaviour needs real hardware and a real self-signed server to prove
fully, and that is checked on a device rather than claimed from tests.

## The limits

- QuietCast trusts the server you add. A server you control can send it
  anything; the app caps what it will accept and is tested against
  malformed and hostile responses, but it cannot protect you from your own server.
- Plain HTTP on your local network is exactly that: unencrypted. The app says
  so when you add such a server.
- Plain HTTP over Tailscale is encrypted by Tailscale between your devices,
  and by nothing else.
- The demo servers mentioned in the README belong to their own communities, not
  to this project.
