import Foundation

/// A hash that means the same thing on the next launch.
///
/// `String.hashValue` is seeded randomly per process. Anything using it to name
/// something that outlives the process — a cache key, a download directory —
/// looks for a different name every launch and never finds what it wrote. That
/// went unnoticed in two places here, and in the second it made every completed
/// download appear to vanish on relaunch.
///
/// FNV-1a: not cryptographic, and not meant to be. It has to be stable, cheap,
/// and spread well enough that two ids do not land on one filename.
public enum StableHash {

    public static func of(_ value: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01b3
        }
        return hash
    }
}
