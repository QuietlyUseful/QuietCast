import AVFoundation
import Foundation
import Testing
@testable import QuietCastCore

/// Which plain `http://` addresses App Transport Security lets the app reach
/// (pre-submission hardening R3), measured in the app itself, whose
/// `Info.plist` sets `NSAllowsLocalNetworking` and nothing else.
///
/// ATS refuses before connecting, with `NSURLErrorAppTransportSecurityRequiresSecureConnection`
/// (-1022). Any other failure, a host that does not resolve, a refused
/// connection or a timeout, means ATS let the request go, so none of these
/// addresses needs to exist.
@Suite("App Transport Security, measured", .serialized)
struct TransportSecurityTests {

    static let addresses = [
        "127.0.0.1", "10.255.255.1", "192.168.255.254", "172.31.255.254", "169.254.1.1",
        "100.100.100.100", "8.8.8.8", "[fd00::1]", "[2001:db8::1]",
        "localhost", "nas", "navidrome.local", "nas.lan", "music.home.arpa", "server.internal",
        "box.localdomain", "nas.tail1234.ts.net", "music.example.com",
        "[fe80::1]", "[::ffff:192.168.1.10]", "100.64.0.1", "[::1]", "0.0.0.0"
    ]

    /// Whether `URLSession` refused `http://<host>` on ATS grounds.
    static func sessionRefuses(_ host: String) async -> Bool {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 2
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        do {
            _ = try await session.data(from: URL(string: "http://\(host):9/rest/ping.view")!)
            return false
        } catch let error as URLError {
            return error.code == .appTransportSecurityRequiresSecureConnection
        } catch {
            return false
        }
    }

    /// Whether `AVPlayer` refused it on ATS grounds, read through the
    /// underlying errors AVFoundation wraps the network's in.
    static func playerRefuses(_ host: String) async -> Bool {
        let asset = AVURLAsset(url: URL(string: "http://\(host):9/rest/stream.view?id=1")!)
        do {
            _ = try await asset.load(.isPlayable)
            return false
        } catch {
            var current: NSError? = error as NSError
            while let error = current {
                if error.domain == NSURLErrorDomain, error.code == NSURLErrorAppTransportSecurityRequiresSecureConnection { return true }
                current = error.userInfo[NSUnderlyingErrorKey] as? NSError
            }
            return false
        }
    }

    /// The setup screen's prediction, `PlaintextPolicy.app`, has to agree with
    /// what iOS does, address by address: a policy that guessed would warn
    /// about one thing and fail with another.
    @Test("What the app predicts about plain HTTP is what iOS does")
    func predictionMatchesTheSystem() async {
        let refused = await withTaskGroup(of: (String, Bool).self) { group in
            for host in Self.addresses {
                group.addTask { (host, await Self.sessionRefuses(host)) }
            }
            var refused: [String: Bool] = [:]
            for await (host, isRefused) in group { refused[host] = isRefused }
            return refused
        }
        for host in Self.addresses {
            #expect(PlaintextPolicy.app.allowsPlaintext(to: host) == !(refused[host] ?? false), "\(host): iOS \(refused[host] == true ? "refuses" : "allows") it")
        }
        // The setup screen's warning rests on these two facts above all.
        #expect(refused["100.100.100.100"] == true, "Tailscale's range is not local to App Transport Security")
        #expect(refused["192.168.255.254"] == false)
    }

    /// `AVPlayer` follows the same rules (measured for every address above on
    /// 2026-10-05). Only refusals are checked here: an allowed address that
    /// does not exist keeps the player trying for a minute.
    @Test("The player refuses what the session refuses")
    func playerFollowsTheSameRules() async {
        for host in ["nas.lan", "100.64.0.1", "music.example.com"] {
            #expect(await Self.playerRefuses(host), "\(host)")
        }
    }

    /// The policy every test above measures. A change here, an exception
    /// domain or arbitrary loads, is a decision with App Review consequences
    /// (see the audit's R3), so it has to be made on purpose and this updated
    /// with it (pre-submission hardening TR5).
    @Test("The app's transport security settings are the ones decided")
    func settingsAreTheDecidedOnes() {
        let settings = Bundle.main.infoDictionary?["NSAppTransportSecurity"] as? [String: Bool]
        #expect(settings == ["NSAllowsLocalNetworking": true])
    }
}
