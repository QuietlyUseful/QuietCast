#if canImport(Network)
import Foundation
import Network
import Observation

/// Looks for Music Assistant on the network, so nobody has to know its address.
///
/// It announces itself as `_mass._tcp`, with its own address in the record's
/// `base_url` (checked against 2.11.2). The type is in `Info.plist`'s
/// `NSBonjourServices`; without that iOS answers nothing and says nothing.
///
/// What is found fills in the address and no more: anything on a network can
/// announce itself as anything, so the listener sees the address before a
/// password goes to it.
@MainActor
@Observable
public final class MusicAssistantFinder {
    public private(set) var found: [URL] = []

    @ObservationIgnored private var browser: NWBrowser?

    public init() {}

    public func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_mass._tcp", domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let addresses = Self.addresses(in: results.map {
                if case let .bonjour(record) = $0.metadata { record.dictionary } else { [:] }
            })
            // `start(queue: .main)` below is what makes this true.
            MainActor.assumeIsolated { self?.found = addresses }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    public func stop() {
        browser?.cancel()
        browser = nil
    }

    nonisolated static func addresses(in records: [[String: String]]) -> [URL] {
        let urls = records.compactMap { record -> URL? in
            guard let url = record["base_url"].flatMap(URL.init(string:)), url.host()?.isEmpty == false,
                  url.scheme == "http" || url.scheme == "https", url.user() == nil
            else { return nil }
            return url
        }
        return Set(urls).sorted { $0.absoluteString < $1.absoluteString }
    }
}
#endif
