#if os(Android)
import Foundation
import Synchronization

/// Where Android keeps a server's sign-in: `EncryptedFileCredentialStore`,
/// sealed by a Keystore key, in the app's no-backup files, installed by the
/// bridge at startup (`NativeCredentials`). Until then, and in the shared
/// tests, in memory, so nothing is written anywhere a backup could take it.
public enum PlatformCredentials {
    public static func install(_ store: any CredentialStoring) {
        installed.withLock { $0 = store }
    }

    public static func store() -> any CredentialStoring {
        installed.withLock { $0 } ?? InMemoryCredentialStore()
    }

    private static let installed = Mutex<(any CredentialStoring)?>(nil)
}
#endif
