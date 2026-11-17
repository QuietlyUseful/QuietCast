import Foundation
import Testing
@testable import QuietCastCore

/// A downloaded book captures its chapters once, at download time. If those
/// chapters were authored against a different edition than the audio (§3.90 —
/// Harry Potter's marks spanned 26.4h of a 29.1h book), the download kept the
/// wrong list forever, because enrichment only ever ran when a book had *no*
/// chapters. Now a fetch also replaces a captured list that does not cover the
/// audio with a fresh one that does — and, as importantly, never the other way
/// round.
private func bookID() -> MediaID {
    MediaID(serverID: UUID(), kind: .audiobook, remoteID: UUID().uuidString)
}

private func chapters(ends: [TimeInterval]) -> [Chapter] {
    var start: TimeInterval = 0
    return ends.enumerated().map { i, end in
        defer { start = end }
        return Chapter(id: i, title: "Chapter \(i + 1)", start: start, end: end)
    }
}

@Suite("Chapters that do not match the audio heal themselves")
struct ChapterSelfHealTests {

    // MARK: - The span check

    @Test("span() accepts marks that cover the audio and rejects compressed ones")
    func spanJudgesCoverage() {
        // Full coverage of a 4000s book.
        #expect(chapters(ends: [1000, 2000, 3000, 4000]).span(4000))
        // Order of the Phoenix in miniature: marks stop ~10% short.
        #expect(chapters(ends: [900, 1800, 2700, 3600]).span(4000) == false)
        // A short unmarked outro is within tolerance (max of 60s and 2%).
        #expect(chapters(ends: [1000, 2000, 3000, 3950]).span(4000))
        // No chapters is not this check's business.
        #expect([Chapter]().span(4000))
        // No known duration: nothing to judge against.
        #expect(chapters(ends: [900, 1800]).span(0))
    }

    // MARK: - recordChapters replacement

    @MainActor
    private func manager(chapters: [Chapter]) async -> (DownloadManager, MediaID) {
        let id = bookID()
        let store = DownloadStore(rootDirectory: URL.temporaryDirectory.appending(path: "qc-heal-\(UUID().uuidString)"))
        var start: TimeInterval = 0
        var parts: [DownloadPart] = []
        for i in 0..<4 {
            var p = DownloadPart(index: i, startOffset: start, duration: 1000, fileName: "part-\(i).mp3")
            p.state = .completed
            parts.append(p); start += 1000
        }
        let m = DownloadManifest(id: id, title: "A Book", parts: parts, chapters: chapters)
        await store.save(m)
        let mgr = DownloadManager(store: store, sessionIdentifier: "qc.tests.heal.\(UUID().uuidString)")
        await mgr.refresh()
        return (mgr, id)
    }

    @Test("A captured list that does not cover the audio is replaced by one that does")
    @MainActor
    func replacesWrongWithRight() async {
        // 4000s of audio; stored marks stop at 3600 (the §3.90 shape).
        let (mgr, id) = await manager(chapters: chapters(ends: [900, 1800, 2700, 3600]))
        await mgr.recordChapters(chapters(ends: [1000, 2000, 3000, 4000]), for: id)
        let stored = await mgr.manifest(for: id)?.chapters
        #expect(stored?.last?.end == 4000)
    }

    @Test("A list that already fits is never overwritten by a worse one")
    @MainActor
    func keepsGoodOverBad() async {
        let (mgr, id) = await manager(chapters: chapters(ends: [1000, 2000, 3000, 4000]))
        await mgr.recordChapters(chapters(ends: [900, 1800, 2700, 3600]), for: id)
        let stored = await mgr.manifest(for: id)?.chapters
        #expect(stored?.last?.end == 4000)
    }

    @Test("A download with no chapters still captures a fetched list")
    @MainActor
    func fillsEmpty() async {
        let (mgr, id) = await manager(chapters: [])
        await mgr.recordChapters(chapters(ends: [1000, 2000, 3000, 4000]), for: id)
        let stored = await mgr.manifest(for: id)?.chapters
        #expect(stored?.count == 4)
    }
}
