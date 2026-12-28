# QuietCast

An iPhone player for the music, audiobooks and podcasts on servers you run
yourself: **Navidrome** for music, **Audiobookshelf** for audiobooks and
podcasts. With CarPlay, an Apple Watch remote, widgets and Siri, and speakers
around the house through your own Music Assistant. No accounts, no ads, no
analytics and no third-party code.

This is the source of QuietCast **1.4**, as of 2026-12-28. What changed
in each version is in the [changelog](CHANGELOG.md).

## Why the source is here

QuietCast asks for the address of your server and your password. That is a
lot to trust a stranger's app with, and the self-hosting community rightly
asks to see what such an app does before installing it, more so when it was
written with AI. So the code is published for anyone to read, build and check.

It is **source-available, not open source**: see [Licence](#licence).

## How it reaches your server

This is what most people come to the source to check, so here it is in one
place. Where each claim lives in the code is in [SECURITY.md](SECURITY.md).

- **Sign-in by password or by API key**, for either server. Whichever you
  use is kept in the iPhone's Keychain, for this device only.
- **HTTPS, and a self-signed certificate only once you approve it**, pinned
  by its SHA-256 fingerprint for that host and port.
- **Plain http to three places and no more:** your home network, a Tailscale
  name (`ts.net`) and a Tailscale address (`100.64.0.0/10`). Anywhere else
  iOS refuses it, and the app tells you which kind an address is as you type.
- **An address at home beside the main one** (since 1.4). It is used whenever
  your server answers there, found by asking that address a question that
  carries no password or key. Your Wi-Fi's name is never read, so no location
  permission is asked for.
- **Request headers for a server behind an access gateway** such as
  Cloudflare Access (since 1.4). They are sent to the server's main address
  only, never to the address at home, and are dropped when a redirect leaves
  that address.

## What is here, and what is not

**Here:** all the app's code (the iPhone app, the shared `QuietCastCore`
framework where every decision lives, the Apple Watch app, the widgets), all
of its tests,
the project generator, the localisation tools, and the documents below.

**Not here, deliberately:**

- **No compiled app of any kind.** No `.ipa`, no `.app`, no archive, no
  binaries. The App Store is the only place to get QuietCast already built.
  Every snapshot is scanned before it is published, and again by
  [a workflow](.github/workflows/guard.yml) on every push, and is refused if it
  contains anything binary except the app's own icons.
- No signing certificates, keys or provisioning profiles.
- App Store marketing material, and the project's internal working notes.

## Read first

| | |
|---|---|
| [How it was built](docs/HOW-IT-WAS-BUILT.md) | Written with an AI coding agent: how, what checked its work, and what it got wrong |
| [Architecture](docs/ARCHITECTURE.md) | How the code is laid out, and where to look for what |
| [Security](SECURITY.md) | How your password and your server are handled, and how to report a problem |
| [Privacy](docs/quietcast-privacy.md) | What is stored where, and what leaves your phone (requests to your own servers, and one stated exception: covers in Add a podcast) |
| [Design system](docs/quietcast-design-system.md) | The visual language, with code |
| [CarPlay](docs/quietcast-carplay.md) | What the car shows, and why the app is shaped around it |
| [CLAUDE.md](CLAUDE.md) | The AI agent's standing instructions, as it reads them |
| [Changelog](CHANGELOG.md) | What each version added, in the words used on the App Store |

## Building it yourself

You need Xcode 27 and a Mac. The app runs on iOS 26.0 and later.

```bash
# Build for the Simulator, unsigned
xcodebuild build -project QuietCast.xcodeproj -scheme QuietCast \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' CODE_SIGNING_ALLOWED=NO

# Run the unit tests
xcodebuild test -project QuietCast.xcodeproj -scheme QuietCast \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -parallel-testing-enabled NO -collect-test-diagnostics never \
  CODE_SIGNING_ALLOWED=NO
```

- **Signing in to a server needs a signed build**, because the password goes in
  the Keychain and an unsigned build has no Keychain access. Build and run from
  Xcode (⌘R) for the Simulator, which signs it for you. For a device, pass your
  own team on the command line (`DEVELOPMENT_TEAM=XXXXXXXXXX`) rather than
  editing the project.
- **The Xcode project is generated** by `tools/generate_xcode_project.rb` (it
  needs the `xcodeproj` Ruby gem). The generated project is included, so you
  only need the generator if you are curious how it is made.
- No server? The public demos work: `demo.navidrome.org` and `audiobooks.dev`,
  both with `demo` / `demo`.

## Languages

English (UK and US), Dutch, French, German, Italian, Portuguese (Brazil),
Spanish and Turkish.

## Found a problem, or want something?

Open an issue. Say which version you are on (Settings, at the foot of the
page), which server and its version, and what you did. Please leave your
server's address out. Anything that could put someone's server or password at
risk goes through [SECURITY.md](SECURITY.md) instead, privately.

## Licence

[PolyForm Strict 1.0.0](LICENSE.md). In short: you may read it, build it and
run it for your own personal, non-commercial use, to check it does what it
says. You may not redistribute it, publish changed versions, or use it
commercially. If you want to do something it does not allow, ask.

The name QuietCast and its icon are not licensed for any use.

This repository is updated with each App Store release. It does not take pull
requests. Security reports are very welcome: see [SECURITY.md](SECURITY.md).
For anything else: <https://quietlyuseful.co.uk/quietcast/>.

Copyright 2026 Jacob Eells (Quietly Useful).
