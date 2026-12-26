import Foundation

/// `UserDefaults` keys that more than one file reads or writes.
///
/// Each of these was typed out by hand wherever it was needed: the automatic
/// podcast download switch in three files, the mobile data switch in three,
/// quality and the storage limit in two each. That is the second shape
/// state-of-the-app §6 names, a value copied where the compiler could have
/// copied it. A typo in any one copy compiles, and the setting it names then
/// silently does nothing in that place. The strings are unchanged, so every
/// value already saved on a device is still found.
///
/// A key read in one place only stays beside that place.
public enum PreferenceKey {
    public static let autoDownloadsNewEpisodes = "quietcast.podcasts.autoDownload"
    public static let keepsNextListen = "quietcast.downloads.keepsNext"
    public static let downloadsAllowCellular = "quietcast.downloads.allowsCellular"
    public static let downloadQuality = "quietcast.downloads.quality"
    public static let downloadStorageLimit = "quietcast.downloads.storageLimit"
}
