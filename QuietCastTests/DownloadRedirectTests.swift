import Foundation
import Testing
@testable import QuietCastCore

/// The background download session's redirects (forensic audit H5).
///
/// A background session cannot load through a stub `URLProtocol`, so this
/// calls the delegate method the session would call, with a task whose
/// original request is the download's. It cannot be watched failing against
/// the old code: before this, `DownloadManager` did not implement the method
/// at all, and Foundation followed every redirect.
@MainActor
struct DownloadRedirectTests {

    private func decision(from original: String, to next: String) async -> URLRequest? {
        let manager = DownloadManager(store: DownloadStore(
            rootDirectory: URL.temporaryDirectory.appending(path: "qc-redirect-\(UUID().uuidString)")
        ))
        let task = URLSession.shared.dataTask(with: URL(string: original)!)
        let response = HTTPURLResponse(url: URL(string: original)!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: nil)!
        return await withCheckedContinuation { continuation in
            manager.backgroundEngine.urlSession(
                URLSession.shared,
                task: task,
                willPerformHTTPRedirection: response,
                newRequest: URLRequest(url: URL(string: next)!)
            ) { continuation.resume(returning: $0) }
        }
    }

    @Test("A download is never redirected down to plain HTTP")
    func refusesDowngrade() async {
        #expect(await decision(from: "https://music.example.test/rest/download.view?id=1", to: "http://music.example.test/file.flac") == nil)
    }

    @Test("A download may follow its server to another host over HTTPS")
    func allowsCrossHostHTTPS() async {
        #expect(await decision(from: "https://audio.example.test/api/items/1/file/2?token=x", to: "https://cdn.example.test/file.mp3") != nil)
    }
}
