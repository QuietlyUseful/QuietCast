# QuietCast

An iPhone player for the music, audiobooks and podcasts on servers you run
yourself: **Navidrome** for music, **Audiobookshelf** for audiobooks and
podcasts. With CarPlay, an Apple Watch remote, Siri, and speakers around the
house through your own Music Assistant. No accounts, no ads, no analytics and
no third-party code.

This is the source of QuietCast **1.3.2**, as of 2026-12-26.

## Why the source is here

QuietCast asks for the address of your server and your password. That is a
lot to trust a stranger's app with, and the self-hosting community rightly
asks to see what such an app does before installing it, more so when it was
written with AI. So the code is published for anyone to read, build and check.

It is **source-available, not open source**: see [Licence](#licence).

## What is here, and what is not

**Here:** all the app's code (the iPhone app, the shared `QuietCastCore`
framework where every decision lives, the Apple Watch app), all of its tests,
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
| [Privacy](docs/quietcast-privacy.md) | What is stored where, and what leaves your phone (only requests to your own servers) |
| [Design system](docs/quietcast-design-system.md) | The visual language, with code |
| [CarPlay](docs/quietcast-carplay.md) | What the car shows, and why the app is shaped around it |
| [CLAUDE.md](CLAUDE.md) | The AI agent's standing instructions, as it reads them |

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
