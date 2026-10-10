import Foundation
import Testing
@testable import QuietCastCore

/// What a public log line may carry (pre-submission hardening S6).
///
/// About forty lines interpolated an error's description or localised
/// description as `.public`. A `URLError`'s description is its whole failing
/// URL, query and all; a certificate error's localised description names the
/// host; a file error names its path. Each line now goes through
/// `LogSafe.describe`, and this reads the source so a new one cannot quietly
/// go back: a render or a run of the app cannot see a log line that has not
/// fired yet.
@Suite("Public log lines")
struct PublicLogLintTests {

    // MARK: - LogSafe

    @Test("A URLError is described by its code, never its URL")
    func urlErrorHasNoURL() {
        let signed = URL(string: "https://music.example.test/rest/stream.view?id=1&u=jacob&t=abc&s=def")!
        let error = URLError(.serverCertificateUntrusted, userInfo: [NSURLErrorFailingURLErrorKey: signed])
        let described = LogSafe.describe(error)
        #expect(described == "URLError -1202")
        #expect(!described.contains("music.example.test"))
        #expect(String(describing: error).contains("music.example.test"), "the reason it is not used")
    }

    @Test("A file error is described by its domain and code, never its path")
    func fileErrorHasNoPath() {
        let error = CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "/var/mobile/Containers/Data/Application/X/Library/My Book/part-0.mp3"])
        let described = LogSafe.describe(error)
        #expect(described == "NSCocoaErrorDomain 4")
    }

    @Test("A decoding failure says where it was, not what it found")
    func decodingErrorHasNoValues() throws {
        struct Library: Decodable { let id: String }
        struct Libraries: Decodable { let libraries: [Library] }
        do {
            _ = try JSONDecoder().decode(Libraries.self, from: Data(#"{"libraries":[{"id":12345}]}"#.utf8))
            Issue.record("a number is not a string")
        } catch {
            #expect(LogSafe.describe(error) == "typeMismatch at libraries.[0].id")
        }
        do {
            _ = try JSONDecoder().decode(Libraries.self, from: Data("Wrong password for jacob@home".utf8))
            Issue.record("that is not JSON")
        } catch {
            let described = LogSafe.describe(error)
            #expect(described == "dataCorrupted at the top")
            #expect(!described.contains("jacob"))
        }
    }

    @Test("A server error is described as it describes itself")
    func serverErrorKeepsItsShape() {
        #expect(LogSafe.describe(ServerError.untrustedCertificate(host: "home.example.test")) == "untrustedCertificate")
        #expect(LogSafe.describe(CancellationError()) == "cancelled")
    }

    // MARK: - The source

    /// Every interpolation marked `.public` in the app, Core and the Watch app,
    /// as the expression inside it.
    private func publicInterpolations() throws -> [(file: String, line: Int, expression: String)] {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        var found: [(String, Int, String)] = []
        for folder in ["QuietCast", "QuietCastCore", "QuietCastWatch"] {
            let files = try #require(FileManager.default.enumerator(at: root.appending(path: folder), includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
                for (index, line) in lines.enumerated() where line.contains("privacy: .public") {
                    for expression in Self.expressions(in: line) {
                        found.append((file.lastPathComponent, index + 1, expression))
                    }
                }
            }
        }
        return found
    }

    /// The expressions of `\(…, privacy: .public)` in one line, brackets
    /// counted so a call inside one is read whole.
    static func expressions(in line: String) -> [String] {
        var results: [String] = []
        var rest = Substring(line)
        while let start = rest.range(of: "\\(") {
            var depth = 1
            var index = start.upperBound
            while index < rest.endIndex, depth > 0 {
                if rest[index] == "(" { depth += 1 }
                if rest[index] == ")" { depth -= 1 }
                if depth > 0 { index = rest.index(after: index) }
            }
            let inside = rest[start.upperBound..<index]
            if let marker = inside.range(of: ", privacy: .public") {
                results.append(String(inside[..<marker.lowerBound]).trimmingCharacters(in: .whitespaces))
            }
            rest = index < rest.endIndex ? rest[rest.index(after: index)...] : ""
        }
        return results
    }

    @Test("No public log line carries an error's own words")
    func noErrorWordsInPublic() throws {
        let offenders = try publicInterpolations().filter { _, _, expression in
            let lowered = expression.lowercased()
            let describesAnError = lowered.hasPrefix("string(describing:")
                && (lowered.contains("error") || lowered.contains("$0") || lowered.contains("failure"))
            return describesAnError
                || lowered.contains("localizeddescription")
                || lowered == "error"
                || lowered.hasSuffix(".debugdescription")
        }
        #expect(offenders.isEmpty, "\(offenders.map { "\($0.file):\($0.line) \($0.expression)" })")
    }

    @Test("No public log line carries what the listener is listening to")
    func noTitlesInPublic() throws {
        // `NowPlayingTrace` is compiled out of Release (`qc release` checks),
        // and `storageLimit.title` is the name of a setting, not of an item.
        let exempt: Set<String> = ["NowPlayingTrace.swift"]
        let offenders = try publicInterpolations().filter { file, _, expression in
            guard !exempt.contains(file), !expression.contains("storageLimit") else { return false }
            return [".title", ".subtitle", "entry.name", ".album", ".displayName"].contains { expression.hasSuffix($0) }
        }
        #expect(offenders.isEmpty, "\(offenders.map { "\($0.file):\($0.line) \($0.expression)" })")
    }

    @Test("The scanner reads an interpolation whole, call and all")
    func scannerReadsWholeExpressions() {
        let line = #"log.error("\(method, privacy: .public) failed: \(String(describing: error), privacy: .public), \(count, privacy: .private)")"#
        #expect(Self.expressions(in: line) == ["method", "String(describing: error)"])
    }
}
