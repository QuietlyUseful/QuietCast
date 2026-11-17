#if canImport(Darwin)
import Foundation

enum PlatformFiles {
    /// Whether any of `files` is open in this process, by asking each file
    /// descriptor for its path (`F_GETPATH`). Compared with symbolic links
    /// resolved, because `/var` is `/private/var` and the kernel says the
    /// latter.
    static func isOpenInThisProcess(_ files: [URL]) -> Bool {
        let wanted = Set(files.map { $0.resolvingSymlinksInPath().path(percentEncoded: false) })
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        for descriptor in 0..<getdtablesize() {
            guard fcntl(descriptor, F_GETPATH, &buffer) != -1 else { continue }
            let path = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            if wanted.contains(URL(fileURLWithPath: path).resolvingSymlinksInPath().path(percentEncoded: false)) {
                return true
            }
        }
        return false
    }
}
#endif
