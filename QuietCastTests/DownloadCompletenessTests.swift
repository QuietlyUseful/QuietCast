import Foundation
import Testing
@testable import QuietCastCore

/// "The bytes arrived" was never "all the bytes arrived."
///
/// A `URLSessionDownloadTask` reports success for any response that reached a
/// clean end, and several things reach one without carrying the whole file: a
/// server-side transcode that died part-way through, a connection the server
/// closed tidily. What lands is a short audio file with its container header
/// intact — so it still declares the full duration, still opens, and still
/// passes the "no real audio file is a few hundred bytes" check that was the
/// only size guard here.
///
/// It is not a quiet failure. `AVPlayer` plays to where the data stops and then
/// posts `failedToPlayToEndTime` rather than an end-of-item, so the queue never
/// advances: an album stops dead with time still showing on the track. See
/// `PlaybackBoundaryLiveTests.movesOnFromATruncatedDownload` for that half.
///
/// This half is about not installing such a file as playable in the first
/// place. The transfer itself cannot run under the simulator's test host —
/// `nsurlsessiond` is unreachable from it — so what is pinned here is the
/// decision the delegate makes about the response, which is where the
/// reasoning lives.
@Suite("A download that arrives short")
struct DownloadCompletenessTests {

    @Test("A 200 with a content length describes the whole file")
    func plainResponseGivesTheWholeLength() {
        #expect(DownloadManager.wholeFileBytes(status: 200, expectedContentLength: 8_000_000) == 8_000_000)
    }

    /// A resumed transfer asks for a range and is answered with one, so
    /// `expectedContentLength` is what is *left* rather than what the file is.
    /// Measuring an installed 400MB audiobook part against the 40MB it resumed
    /// would fail every resume the app has — the feature that stops a dropped
    /// connection costing the whole download.
    @Test("A 206's content length is the remainder and must not be checked against")
    func rangeResponseLengthIsNotTheWholeFile() {
        #expect(DownloadManager.wholeFileBytes(status: 206, expectedContentLength: 40_000_000) == nil)
    }

    /// **The case that matters most**, and the one skipping 206 outright used to
    /// miss. A resumed transfer is by definition one already interrupted once,
    /// so its file is assembled from two pieces and is the likeliest in the
    /// library to be wrong — and a real session produced four of them in one
    /// album after the app was killed mid-download. The total is in
    /// `Content-Range` all along.
    @Test("A 206 is checked against the total in its Content-Range")
    func rangeResponseUsesContentRangeTotal() {
        #expect(DownloadManager.wholeFileBytes(
            status: 206,
            expectedContentLength: 40_000_000,
            contentRange: "bytes 360000000-399999999/400000000"
        ) == 400_000_000)
    }

    @Test("Content-Range totals are read, and refused when the server will not give one", arguments: [
        ("bytes 0-999/1000", Int64?(1000)),
        ("bytes 500-999/1000", Int64?(1000)),
        ("bytes 0-999/*", Int64?(nil)),
        ("nonsense", Int64?(nil)),
        ("bytes 0-999/0", Int64?(nil)),
    ])
    func contentRangeTotals(testCase: (header: String, expected: Int64?)) {
        #expect(DownloadManager.totalBytes(inContentRange: testCase.header) == testCase.expected)
    }

    @Test("A 206 with no Content-Range at all cannot be checked")
    func rangeResponseWithoutHeaderIsNil() {
        #expect(DownloadManager.wholeFileBytes(
            status: 206,
            expectedContentLength: 40_000_000,
            contentRange: nil
        ) == nil)
    }

    /// The case that most needs checking and cannot be.
    ///
    /// Navidrome transcodes on the fly, so it does not know the length until it
    /// has finished encoding and sends none. That is exactly the transfer most
    /// likely to arrive short, and nothing can invent a figure for it — so it
    /// is installed, and the playback side is what has to cope.
    @Test("An unknown length is not a length")
    func unknownLengthIsNil() {
        #expect(DownloadManager.wholeFileBytes(
            status: 200,
            expectedContentLength: NSURLSessionTransferSizeUnknown
        ) == nil)
        #expect(DownloadManager.wholeFileBytes(status: 200, expectedContentLength: 0) == nil)
    }

    /// A file one byte short of a promise is still short: this is the check
    /// that stops it being installed as playable audio.
    @Test("A file short of what the server promised is incomplete")
    func shortFilesAreIncomplete() {
        #expect(DownloadManager.isIncomplete(installedBytes: 7_999_999, wholeFileBytes: 8_000_000))
        #expect(DownloadManager.isIncomplete(installedBytes: 4_097, wholeFileBytes: 8_000_000))
        #expect(!DownloadManager.isIncomplete(installedBytes: 8_000_000, wholeFileBytes: 8_000_000))
    }

    /// The other half of the same rule, and the one that would break the app if
    /// it went the other way: a server that promised nothing cannot be
    /// contradicted. Every transcoded download arrives without a length, so
    /// treating "unknown" as "short" would refuse all of them.
    @Test("A file with nothing to check against is not incomplete")
    func unverifiableFilesAreAccepted() {
        #expect(!DownloadManager.isIncomplete(installedBytes: 4_097, wholeFileBytes: nil))
    }
}
