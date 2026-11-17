#if os(Android)
import Foundation

enum PlatformFiles {
    /// Android never wrote the shared URL cache this check protects
    /// (`CredentialRedaction`), so there is nothing open to find.
    static func isOpenInThisProcess(_ files: [URL]) -> Bool { false }
}
#endif
