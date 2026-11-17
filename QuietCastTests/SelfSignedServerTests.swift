import AVFoundation
import Foundation
import Testing
@testable import QuietCastCore

/// A self-signed server, for real: a TLS handshake with a certificate no
/// authority signed, through the same sessions the app uses.
///
/// Before these, every pinning test stopped at a stub that never shook hands,
/// and the faults below were invisible to all of them (pre-submission
/// hardening S8, S10, S11):
///
/// - the API client read every response through `bytes(for:)`, which never
///   asks the session-level trust method, so every pin was ignored and a
///   pinned server could not be reached at all;
/// - a refused certificate failed as `cancelled` wherever the method was
///   asked, so a pinned certificate that had changed was a silent nothing;
/// - two servers on one host shared one pin.
///
/// Downloads and streaming have suites of their own beside this one.
@Suite("A self-signed server, for real", .serialized)
struct SelfSignedServerTests {

    private func descriptor(port: UInt16, pin: String?) -> ServerDescriptor {
        ServerDescriptor(
            kind: .navidrome,
            displayName: "Home",
            baseURL: URL(string: "https://127.0.0.1:\(port)")!,
            username: "jacob",
            pinnedCertificateSHA256: pin
        )
    }

    private func get(_ client: ServerHTTPClient, _ path: String) async throws -> Data {
        try await client.data(for: URLRequest(url: try client.url(path: path)))
    }

    // MARK: - The API client

    @Test("An unpinned self-signed server is reported as untrusted, not cancelled")
    func unpinnedIsUntrusted() async throws {
        let server = try LocalTLSServer(identity: .first) { _ in .json("{}") }
        let port = try await server.start()
        defer { server.stop() }
        let client = ServerHTTPClient(descriptor: descriptor(port: port, pin: nil))

        // `untrustedCertificate` is what the setup screen catches to show the
        // fingerprint and offer to trust it. `cancelled` was what arrived.
        await #expect(throws: ServerError.untrustedCertificate(host: "127.0.0.1")) {
            _ = try await get(client, "rest/ping.view")
        }
    }

    @Test("The fingerprint the setup screen shows is the certificate's")
    func inspectorReadsTheFingerprint() async throws {
        let server = try LocalTLSServer(identity: .first) { _ in .json("{}") }
        let port = try await server.start()
        defer { server.stop() }

        let info = await CertificateInspector().inspect(url: URL(string: "https://127.0.0.1:\(port)")!)
        #expect(info?.fingerprintSHA256 == (try LocalTLSServer.Identity.first.fingerprint()))
        #expect(server.requests.isEmpty, "inspecting must cancel the handshake before any request is sent")
    }

    @Test("A pinned self-signed server connects")
    func pinnedConnects() async throws {
        let server = try LocalTLSServer(identity: .first) { _ in .json(#"{"ok":true}"#) }
        let port = try await server.start()
        defer { server.stop() }
        let client = ServerHTTPClient(
            descriptor: descriptor(port: port, pin: try LocalTLSServer.Identity.first.fingerprint())
        )

        let body = try await get(client, "rest/ping.view")
        #expect(String(decoding: body, as: UTF8.self) == #"{"ok":true}"#)
    }

    @Test("A pinned certificate that has changed is reported as changed")
    func changedCertificateIsReported() async throws {
        // The server now presents the second certificate; the first is pinned.
        let server = try LocalTLSServer(identity: .second) { _ in .json("{}") }
        let port = try await server.start()
        defer { server.stop() }
        let client = ServerHTTPClient(
            descriptor: descriptor(port: port, pin: try LocalTLSServer.Identity.first.fingerprint())
        )

        await #expect(throws: ServerError.certificateChanged(host: "127.0.0.1")) {
            _ = try await get(client, "rest/ping.view")
        }
        #expect(server.requests.isEmpty, "nothing, credential included, may be sent to a certificate that is not the pinned one")
        #expect(ServerError.certificateChanged(host: "127.0.0.1").needsServerPage)
    }

    // MARK: - Pins by host and port

    @Test("Two servers on one host, each with its own certificate, keep both pins")
    func pinsAreScopedToThePort() async throws {
        let music = try LocalTLSServer(identity: .first) { _ in .json("{}") }
        let books = try LocalTLSServer(identity: .second) { _ in .json("{}") }
        let musicPort = try await music.start()
        let booksPort = try await books.start()
        defer { music.stop(); books.stop() }

        let pins = PinnedHosts()
        pins.update(PinnedHosts.pins(for: [
            descriptor(port: musicPort, pin: try LocalTLSServer.Identity.first.fingerprint()),
            descriptor(port: booksPort, pin: try LocalTLSServer.Identity.second.fingerprint())
        ]))
        let transport = URLSessionTransport(HTTPTransportPolicy(
            pin: { pins.fingerprint(for: $0) },
            allowsCrossHostRedirects: true, requestTimeout: 20, resourceTimeout: 60
        ))
        defer { transport.invalidate() }

        // Filed by host alone, the second pin overwrote the first, and one of
        // these two failed its handshake.
        let (_, first) = try await transport.data(for: URLRequest(url: URL(string: "https://127.0.0.1:\(musicPort)/cover")!), limit: 1_000_000)
        let (_, second) = try await transport.data(for: URLRequest(url: URL(string: "https://127.0.0.1:\(booksPort)/cover")!), limit: 1_000_000)
        #expect((first as? HTTPURLResponse)?.statusCode == 200)
        #expect((second as? HTTPURLResponse)?.statusCode == 200)

        // And a pin never leaves its port.
        let elsewhere = Int(max(musicPort, booksPort)) + 1
        #expect(pins.fingerprint(for: PinScope(host: "127.0.0.1", port: elsewhere)) == nil)
    }

    @Test("The pins are known before any store exists, from the saved server list")
    func pinsAreSeededFromTheSavedList() throws {
        let defaults = TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        let saved = descriptor(port: 4533, pin: "AA:BB")
        defaults.set(try JSONEncoder().encode([saved]), forKey: ServerStore.descriptorsKey)

        let pins = PinnedHosts(savedIn: defaults)
        #expect(pins.fingerprint(for: URL(string: "https://127.0.0.1:4533/rest/download.view")!) == "AA:BB")
    }
}
