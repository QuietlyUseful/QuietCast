import SwiftUI
import QuietCastCore

/// What the app does with your data, stated accurately.
///
/// Every row here used to describe the RSS app: it claimed searches were "sent
/// to the selected public directory provider", and that the device stored
/// "subscriptions". Neither is true — there is no directory, no third party of
/// any kind, and no subscriptions. A privacy screen that overstates what leaves
/// the device is a strange thing to get wrong in the safe direction, but it
/// contradicted the **Data Not Collected** nutrition label this app is entitled
/// to tick, and a reviewer reading the two together would be right to ask.
///
/// "Replay onboarding" was the last row here until 1.4. It is not about
/// privacy, and nobody looking for the introduction looked under it: it is
/// the last row of Help.
struct PrivacySettingsView: View {
    var body: some View {
        List {
            Section {
                SettingsTextRow(
                    title: "Where your data goes",
                    detail: "Only to the servers you connect, with one exception, described under Adding a podcast below. QuietCast has no accounts, no analytics, no crash reporting and no third-party services of any kind."
                )
                SettingsTextRow(
                    title: "Adding a podcast",
                    detail: "If you are your Audiobookshelf server's admin and search for a podcast to add, your server does the searching. The cover pictures in those results are fetched by this iPhone from the podcast directory's image servers, which are Apple's, or from the podcast's own host. Nothing about you, your servers or your library is sent with them, and it happens only on that screen."
                )
                SettingsTextRow(
                    title: "Music Assistant",
                    detail: "If you connect Music Assistant and choose a speaker, QuietCast tells your Music Assistant server which item to play and from where, and it fetches the audio from your own servers. Your password is exchanged for a token, which is kept in the device Keychain and sent only to that server. QuietCast looks for Music Assistant on your network only while its settings page is open."
                )
                SettingsTextRow(
                    title: "Search",
                    detail: "Searches are sent to your own Navidrome and Audiobookshelf servers and nowhere else. Recent searches are kept on this device, and you can clear them from the Search tab."
                )
                SettingsTextRow(
                    title: "Sign-in details",
                    detail: "Server addresses are stored on this device. Your password, sign-in token or API key is stored in the device Keychain, and so are any request headers you add for a server. They are available only after you have unlocked this iPhone and are never copied off it. Request headers are sent only to that server's main address."
                )
                SettingsTextRow(
                    title: "What is written back",
                    detail: "Where you are in a book or an episode goes back to the server it came from, with how long you listened, so another device can pick up where you left off. Starring something and finishing a track are sent too, if your server keeps favourites or play counts. Every request also says it comes from QuietCast, and which version."
                )
                SettingsTextRow(
                    title: "Buying QuietCast Pro",
                    detail: "The purchase is made with Apple, through the App Store. QuietCast never sees your payment details, has no account for you, and sends nothing about the purchase to anyone."
                )
                SettingsTextRow(
                    title: "On this device",
                    detail: "Downloads, the queue and your listening positions are stored locally. Downloads are excluded from your iCloud backup — the audio is already on a server you own."
                )
            }
        }
        .quietSettingsScreen(title: "Privacy")
    }
}
