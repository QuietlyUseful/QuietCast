import SwiftUI
import QuietCastCore

/// Answers to what people actually get stuck on with a self-hosted client.
///
/// Every row here used to answer a question about the RSS app — Podcast Index,
/// Apple Podcasts fallback, RSS enclosures, sponsor messages — none of which
/// this app has any part of. Help that describes software the user does not
/// have is worse than no help at all, because it sends them looking for a
/// setting that is not there.
struct HelpSettingsView: View {
    /// Shows the introduction again. The root's to do (`SettingsRootView`).
    var replayOnboarding: () -> Void

    var body: some View {
        List {
            Section {
                HelpDisclosureRow(
                    title: "What QuietCast needs to work",
                    detail: "A Navidrome or Audiobookshelf server of your own. QuietCast is a player, not a library — it ships with no content and cannot find any until you connect a server in Settings."
                )
                HelpDisclosureRow(
                    title: "What Navidrome and Audiobookshelf are",
                    // **"or two of each kind" was not true**, and it is the one
                    // sentence here that promised a capability rather than
                    // describing one. `ServerStore.commit` replaces the
                    // descriptor of a kind wholesale, `connection(kind:)`
                    // returns the first match, and the setup screen draws one
                    // row per `ServerKind` — so connecting a second Navidrome
                    // silently evicts the first, and takes its `ServerDescriptor
                    // .id` with it, which is the identity every download,
                    // position and saved queue on the device is filed under.
                    // This file's own doc comment is about help that describes
                    // software the user does not have.
                    detail: "Two separate, free, self-hosted server projects — QuietCast is a player for both, not a maker of either. Navidrome serves your own music library over the Subsonic API. Audiobookshelf serves audiobooks, and podcasts too, from shows added on the server itself. Connect one or both — one of each is what QuietCast holds at a time, so signing in to a different Navidrome replaces the one already there."
                )
                HelpDisclosureRow(
                    title: "Connecting a server on your home network",
                    detail: "Enter the same address you use in a browser, including the port. iOS will ask for permission to reach devices on your local network the first time; without it, an address like 192.168.1.10 cannot be contacted."
                )
                HelpDisclosureRow(
                    title: "Why a plain http:// address is warned about",
                    detail: "On your home network iOS allows it, and it is usually fine. Over Tailscale it is allowed too, because Tailscale encrypts everything between your devices. Anywhere else it would send your password and everything you listen to unencrypted, so iOS refuses to connect that way: use https://. QuietCast tells you which of these an address is as you type it."
                )
                HelpDisclosureRow(
                    title: "Letting someone else listen to your library",
                    detail: "Give them their own account on the server, not your login. Navidrome and Audiobookshelf both manage their own users from their web interface — Users in Navidrome, Settings → Users in Audiobookshelf — and both can limit an account to particular libraries. Once it exists, they install QuietCast, enter the same server address you use, and sign in as themselves. QuietCast has no accounts of its own and cannot create one for them; that happens on the server."
                )
                HelpDisclosureRow(
                    title: "Why not just share your own login",
                    detail: "Because your place in a book is stored against the account, not the device. Audiobookshelf keeps positions on the server, so a second person listening under your login moves your position, marks your books finished and mixes their history into yours. Favourites and play counts are per-account too. Separate accounts keep all of it apart, and let you take one away later without changing your own password."
                )
                HelpDisclosureRow(
                    title: "What someone else needs to connect",
                    detail: "The same address you use, their own username and password, and a way to reach the server. If it is only on your home network, an address like 192.168.1.10 will not work for them from anywhere else — that needs a VPN, Tailscale, or the server published to the internet, all set up on the server side. If your server uses a self-signed certificate, they will be asked to trust the same fingerprint you were, and should check it against you before accepting."
                )
                HelpDisclosureRow(
                    title: "Sending someone the app",
                    detail: "Settings → Share QuietCast opens the usual share sheet, so it can go by Messages, Mail or AirDrop — and with the sheet open, holding your iPhone near theirs starts the AirDrop by itself. It shares a link to the app only. Nothing about your servers, your library or your credentials is included, and those still have to be set up on their end."
                )
                HelpDisclosureRow(
                    title: "How search works",
                    detail: "Every server you have connected is searched at once, and results are grouped by music, audiobooks and podcasts. Nothing is sent anywhere else."
                )
                HelpDisclosureRow(
                    title: "Adding a podcast",
                    detail: "Podcasts are kept on your Audiobookshelf server. If you are its admin, choose Add a podcast at the start of Library → Podcasts, or search and choose Find new podcasts. Your server looks the show up in the podcast directory, adds it and fetches its episodes, so it appears on all your devices. Only the cover pictures on that screen come straight from the directory. If you are not the admin, ask whoever runs the server to add it."
                )
                HelpDisclosureRow(
                    title: "What is free, and what QuietCast Pro adds",
                    detail: "Connecting your servers and streaming everything on them is free, for good: on your iPhone, the Lock Screen, AirPlay and Apple Watch, with search, the queue, lyrics, bookmarks, the sleep timer and Siri. QuietCast Pro is bought once, with no subscription, and adds three things: downloads without limit, new podcast episodes and what you are due to hear next downloaded automatically, and browsing your whole library from CarPlay. Your first three downloads are free, so you can check it works with your own server before paying. Nothing already downloaded is ever locked. Pro belongs to your Apple Account: on a new iPhone, Settings → QuietCast Pro → Restore purchase brings it back."
                )
                HelpDisclosureRow(
                    title: "Downloads and offline listening",
                    detail: "Downloaded audio plays from this device, with no connection needed. Deleting a download removes the local file only — the audio stays on your server, and so does your place in it."
                )
                HelpDisclosureRow(
                    title: "How much storage downloads use",
                    detail: "For music, Settings → Downloads → Quality decides: Original is exactly what your server has and by far the largest; Standard (192 kbps) is about half the size and hard to tell apart; Small (96 kbps) is smallest and noticeably worse for anything but speech. Audiobookshelf always sends the original file for audiobooks and podcasts regardless of that setting. Settings → Downloads → \"Keep downloads under\" caps total space and clears the oldest finished downloads first once you pass it — anything you're mid-way through, currently playing, or marked Keep is never touched. Settings → Storage shows what's on the device now and can remove it all."
                )
                HelpDisclosureRow(
                    title: "What the quality marks on a track mean",
                    detail: "A track shows a mark only when its file is better than an ordinary compressed one, so most rows show nothing at all and that is not a fault. \"Lossless\" means nothing was thrown away when the file was made — bit for bit what a CD holds. \"24-bit/48 kHz\" means lossless and finer still: bit depth is how precisely each moment of sound is measured and sample rate is how often it is measured, so higher numbers than CD's 16-bit/44.1 kHz mean a more detailed master. Whether anyone can hear the difference is a separate argument; the mark only tells you what the file is. \"5.1\" or \"7.1\" beside it means the track is surround rather than stereo. The player screen spells out the same thing in full for whatever is playing, including for ordinary files — \"MP3 · 320 kbps\", say. An album shows one mark for the whole record, and it reflects its worst track, so \"Lossless\" on an album means all of it is."
                )
                HelpDisclosureRow(
                    title: "Picking up on another device",
                    detail: "Audiobookshelf keeps your position on the server, so a book or podcast you paused on your phone resumes where you left off elsewhere. Navidrome does not store positions at all, so music can only be resumed on the device you were listening on."
                )
                HelpDisclosureRow(
                    title: "Getting back to an album you were part way through",
                    detail: "Home's Continue listening keeps one card per kind — an album, an audiobook and a podcast can all be waiting there at once, and starting one does not lose the others. Tapping a card restores the whole queue at the position you left it, rather than starting that one track on its own. Because Navidrome stores nothing, the album's place is kept on this device only."
                )
                HelpDisclosureRow(
                    title: "Carrying on, on a speaker",
                    detail: "QuietCast can hand what you are listening to over to a speaker through Music Assistant, a free server you run yourself. In Music Assistant, add the same Navidrome and Audiobookshelf servers as music sources. In QuietCast, open Settings → Servers → Music Assistant. It is usually found for you; sign in with your Music Assistant username and password. Then, while something is playing, open the player, tap Output at the top and choose a speaker. It carries on from the same place, and stops on this iPhone. To bring it back, tap Play here at the bottom of the screen."
                )
                HelpDisclosureRow(
                    title: "Changing a speaker's volume",
                    detail: "While a speaker is playing what you handed to it, tap its name in the bar at the bottom of the screen. You can pause, skip, change the speaker's volume, bring it back to this iPhone or stop it. A speaker whose volume Music Assistant cannot set shows no volume slider."
                )
                HelpDisclosureRow(
                    title: "Listening on an Apple Watch",
                    detail: "Install the QuietCast watch app and it mirrors what is playing — title, cover and position — with play, pause and skip. It is a remote control for the phone, not a player: audio comes from the phone, so the two need to be in range of each other. Nothing is sent anywhere except between your own two devices."
                )
                HelpDisclosureRow(
                    title: "Siri and Shortcuts",
                    // **Said "by name is not supported yet" for five days
                    // after it was.** `PlayMediaIntent` arrived on 2026-09-27
                    // and this row was not reread. Help that describes the
                    // app as it used to be is worse than no help.
                    detail: "QuietCast offers Play, Pause, Skip Forward, Skip Back, Next and Previous to Siri and the Shortcuts app, so they can be used by voice or in an automation. You can also ask for something by name: \"Play Treasure Island in QuietCast\" finds an album, playlist, artist, song, book or podcast on your servers and plays it. With no connection, it plays whatever is downloaded of it."
                )
                HelpDisclosureRow(
                    title: "Using QuietCast in the car",
                    detail: "Connecting over CarPlay always shows Resume, with whatever you were listening to. With QuietCast Pro there is also a tab for each kind of library you have connected (Books, Podcasts, Music), each with its own Downloaded list. Anything downloaded plays from the phone, so a drive out of signal keeps going. Connecting picks up whatever you were last listening to at the position you left it, but never interrupts audio that's already playing. Turn that off in Settings → Listening. Now Playing in the car is drawn by CarPlay itself, so it looks and behaves like every other audio app there."
                )
                // 1.4, and the one request the project had been sent: a
                // listener with an address at home and another outside was
                // editing it by hand each time they went out.
                HelpDisclosureRow(
                    title: "A server with one address at home and another outside",
                    detail: "Open the server in Settings and fill in At home with its address on your own network, such as http://192.168.1.10:4533. QuietCast uses that address whenever the server answers there and the main address everywhere else, and moves between them by itself when you leave or come back: what is playing carries on. The page says which one is in use. Nothing is signed in again, and your downloads stay where they are. To find out whether the server is at home, QuietCast asks the home address a question that carries no password or key. If iOS asks whether QuietCast may find devices on your local network, allow it: that is how it reaches the address at home."
                )
                // 1.4: plain http to a tailnet's names and addresses is let
                // through (state-of-the-app §3.116). Most people who reach a
                // server over Tailscale type exactly these.
                HelpDisclosureRow(
                    title: "Reaching your server over Tailscale",
                    detail: "Type the server's Tailscale address or name, such as http://100.101.102.103:4533 or http://nas.example.ts.net:4533, with http:// in front if the server has no certificate. Tailscale has to be connected on this device, or the address will not answer. If you also use a local address at home, make the Tailscale one the main address and put the local one in At home."
                )
            }

            // A second section, because these are the questions people arrive
            // with when something has already gone wrong — a different mood
            // from "how does this work", and worth not burying under it.
            Section("If something looks wrong") {
                HelpDisclosureRow(
                    title: "The position jumped and I didn't touch it",
                    detail: "The Lock Screen, Control Centre and the Dynamic Island all show a progress bar for whatever is playing, and dragging one moves your position — easy to catch by accident while reaching past it. Open the player and tap \"Jump back to…\" under the progress bar to undo it. The offer stays until you play something else, so it is still there if you notice later."
                )
                HelpDisclosureRow(
                    title: "Your server uses a self-signed certificate",
                    detail: "When a certificate cannot be verified, QuietCast shows you its fingerprint and asks whether to trust that exact certificate for that exact address — compare it against your server before accepting. Once trusted, it is used for everything from that server, cover art included. Nothing else is trusted by it, and trusting one server never affects another."
                )
                // Pre-submission hardening C3: this audience puts gateways in
                // front of its servers, and a refusal from one is not a wrong
                // password. The paths are the ones the adapters request.
                HelpDisclosureRow(
                    title: "Your server is behind a proxy or a sign-in gateway",
                    detail: "QuietCast signs in to Navidrome and Audiobookshelf themselves. It cannot get past a sign-in page or password prompt that a reverse proxy, or an access gateway such as Authelia, Authentik or Cloudflare Access, puts in front of them, and when one of those refuses, QuietCast says so rather than calling it a wrong password. If the gateway takes a service token or a header of its own, add it on the server's page under Request headers, where there is a button for Cloudflare Access. Otherwise let QuietCast's paths through without it (/rest for Navidrome; /api, /login and /auth for Audiobookshelf), or connect by an address that skips it, such as the server's address on your home network. QuietCast cannot send client certificates."
                )
                HelpDisclosureRow(
                    title: "A speaker is missing, or will not play",
                    detail: "QuietCast shows the speakers Music Assistant has. One listed as Offline is switched off or not reachable from Music Assistant, so check it there first. If QuietCast says an item can't be found, Music Assistant is connected to a different server, or has not finished reading your library. If you sign in to Music Assistant with Home Assistant, choose Access token when you connect, and create one in Music Assistant under Settings, Profile, Security."
                )
                HelpDisclosureRow(
                    title: "A download will not play",
                    detail: "QuietCast falls back to streaming that item and stops offering the broken file, so playback carries on rather than stopping. Removing and downloading it again is the fix. If the new copy will not play either, the file on the server is probably damaged. QuietCast asks Navidrome to convert formats this device cannot play, such as Ogg Vorbis or WMA, as they are streamed or downloaded."
                )
                HelpDisclosureRow(
                    title: "Everything is missing after an update or a reinstall",
                    detail: "Server addresses are kept on the device and passwords in the Keychain, and reinstalling the app clears the addresses. Adding the server again is all that is needed — nothing on the server is affected, and your positions come back from Audiobookshelf with it."
                )
                HelpDisclosureRow(
                    title: "Nothing loads and the server is definitely on",
                    detail: "Home, Library and Search each show a banner naming the server that stopped answering, with Retry and Sign in. Downloaded audio stays reachable throughout — the Downloads tab never needs a server. If the address is on your home network, check that QuietCast still has local network permission in the iOS Settings app."
                )
            }

            // The introduction, for anyone who skipped it. It was the last
            // row of Privacy, which is not where anyone looks for it.
            Section {
                Button(action: replayOnboarding) {
                    Label("Replay onboarding", systemImage: "arrow.counterclockwise")
                }
                // Named for the tour, which opens every answer on this page
                // and must not open this: it closes Settings and starts the
                // introduction, and the rest of the tour photographed that.
                .accessibilityIdentifier("help.replay-onboarding")
            }
        }
        .quietSettingsScreen(title: "Help")
    }
}
