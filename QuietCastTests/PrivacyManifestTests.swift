import Foundation
import Testing
@testable import QuietCastCore

/// Every bundle that ships code carries its own privacy manifest
/// (pre-submission hardening R2).
///
/// Apple's required-reason check names the binary it finds a call in. Core is
/// a framework of its own, does nearly all the work, and reads and writes
/// `UserDefaults`, and only the app carried a manifest. Read from the built
/// framework, so a manifest dropped from the generator fails here; to watch it
/// fail, delete the built product as well as the source (`CLAUDE.md`).
@Suite("Privacy manifests")
struct PrivacyManifestTests {

    private func manifest(in bundle: Bundle) throws -> [String: Any] {
        let url = try #require(bundle.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"), "no PrivacyInfo.xcprivacy in \(bundle.bundleURL.lastPathComponent)")
        let data = try Data(contentsOf: url)
        return try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    @Test("Core declares its UserDefaults use, collects nothing and tracks nothing")
    func coreDeclaresUserDefaults() throws {
        let declared = try manifest(in: CoreStrings.bundle)
        let types = try #require(declared["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        let defaults = types.first { $0["NSPrivacyAccessedAPIType"] as? String == "NSPrivacyAccessedAPICategoryUserDefaults" }
        #expect((defaults?["NSPrivacyAccessedAPITypeReasons"] as? [String]) == ["CA92.1"])
        #expect(declared["NSPrivacyTracking"] as? Bool == false)
        #expect((declared["NSPrivacyCollectedDataTypes"] as? [Any])?.isEmpty == true)
    }

    @Test("The app declares the same, and so cannot disagree with Core")
    func appMatchesCore() throws {
        let app = try manifest(in: .main)
        let core = try manifest(in: CoreStrings.bundle)
        #expect(app["NSPrivacyTracking"] as? Bool == core["NSPrivacyTracking"] as? Bool)
        #expect((app["NSPrivacyAccessedAPITypes"] as? NSArray) == (core["NSPrivacyAccessedAPITypes"] as? NSArray))
    }
}
