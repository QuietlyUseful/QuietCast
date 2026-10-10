import Foundation
import Network
import Security
@testable import QuietCastCore

/// A real HTTPS server on the loopback interface, presenting a self-signed
/// certificate, for the tests that are about certificates.
///
/// **Everything about pinning had been tested against stubs, and the stubs
/// could not see the fault that mattered.** A `URLProtocol` never performs a
/// TLS handshake, so no test could notice that a refused certificate was
/// reported as `cancelled` rather than as a certificate error, which made the
/// pin-review flow unreachable (state-of-the-app §5 had said no real
/// self-signed server was ever tried). This one does the handshake for real,
/// with Network.framework, in the test process, and answers HTTP/1.1 with
/// whatever the test hands it, `Range` included, so `AVPlayer` can stream
/// from it.
final class LocalTLSServer: @unchecked Sendable {

    struct Request: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data

        func header(_ name: String) -> String? { headers[name.lowercased()] }
    }

    struct Response: Sendable {
        var status: Int
        var headers: [String: String]
        var body: Data
        /// How long to hold the answer back, without holding up any other
        /// connection: what lets a test make requests genuinely overlap.
        var delay: Duration = .zero

        static func json(_ text: String, status: Int = 200, delay: Duration = .zero) -> Response {
            Response(status: status, headers: ["Content-Type": "application/json"], body: Data(text.utf8), delay: delay)
        }
    }

    /// Two certificates, so a test can present one and pin the other: the
    /// renewal case. Both are for `localhost` and `127.0.0.1`, self-signed,
    /// generated for these tests and good for a century; the private keys
    /// protect nothing but this file.
    enum Identity {
        case first
        case second

        private var pkcs12: String {
            switch self {
            case .first:
                """
                MIIDygIBAzCCA4gGCSqGSIb3DQEHAaCCA3kEggN1MIIDcTCCAmcGCSqGSIb3DQEHBqCCAlgwggJUAgEAMIICTQYJKoZIhvcNAQcB
                MBwGCiqGSIb3DQEMAQYwDgQI7OO950/XWvYCAggAgIICIN5vZ04r+9buRtknzU9ZKg6OhkWuNrdwG1wp8DBz8cEWa2xeJ2IFtANW
                GaztUL9qfJ3ISx8/Nr2PAIrgwNEwO4bh1KLxzIrkYjTls8iXPJteJzOm8k73k5f81VYIb6ZS6KwGDsmCnkUeNLnTASFNZJaXacOw
                JDyC7sbuiEasCYM/gb7oP048W16iya9+3hqZoFCABCVBWopQ1mk1ItgcKB7h77VqPpJBRLwABC7v4pSaRMage+SRWKWIL0fpy8oM
                LiLYneh8Rj6U4CJqvpOrIdxcY8kJZZBMfb+Yp20Qap3gALZ/jmCtGtvwpvSI7VOW517OpsLrinH7FyZtlZTwxDnbdH05I9vpyxxx
                3FGWIYAhzE8ZQJ3zkJuf2qgsbY62QV3UI90Tg1XFx4sbRYumoq7XTDkw2cXiS0NCULKwITdjsJt7Yw3+hj2ikPqH2SPyEIUUReU8
                rpIGu3ISQiHgndDIP94bzuCfH69Lqu8kpytixgR/mzvxGSkNLQU3ycrIdAW/8LOJw6Fhfw0x5md/rr9C2L9lOfLHuoyJZaP/VcOb
                kKKnZOA4mjJL/jHylyDujLdHasjBVTOkC84qJXVR0M6yEYYW/2IlPKWAcbruuOk6a3mjuTnEYN6I59sAn8eco8S+NsDeunbVXV8N
                NsXwjJoJtdEi2xqKNS2mzhl1B94Unc4xzrGJILnDA6eePVXvRVN6bFBe1pPMhs54gVvXrbswggECBgkqhkiG9w0BBwGggfQEgfEw
                ge4wgesGCyqGSIb3DQEMCgECoIG0MIGxMBwGCiqGSIb3DQEMAQMwDgQIpKCyKZUwyGACAggABIGQSIx6sDDiVCK4hPBfaGPd5o81
                50lE2wEtNcKbvESX5Nuh0UNlju2HRPF6fWNgoILZp9Ypm5KFnEXiC9Us+vxaWSufZuTWHKLyFvvZ4H64gAH3p5xw2aYwsDRLF6DW
                GXdwQ1GIncEMV5bkZ+TPxhE/CxBzzkT1C82pb6nvr+oHJ0Gcw7PllNRZ9ZG/n/UVhH2rMSUwIwYJKoZIhvcNAQkVMRYEFCCFnwAu
                duYk8HjENkqFsM5SbzkGMDkwITAJBgUrDgMCGgUABBRLhmL2IvTQuxV8EP1LP3BZ5Xt9aQQQTh1ewctC31HnXpA9DeYL2QICCAA=
                """
            case .second:
                """
                MIIDygIBAzCCA4gGCSqGSIb3DQEHAaCCA3kEggN1MIIDcTCCAmcGCSqGSIb3DQEHBqCCAlgwggJUAgEAMIICTQYJKoZIhvcNAQcB
                MBwGCiqGSIb3DQEMAQYwDgQIfbGsO6dqq7YCAggAgIICII/7l49HWBEGVjdNUQBJ6Lnl+OwxOH4ZSSTm3aODVl2yrA8cLbrrGn/P
                kSXVjtNvo/CYvl7W4IVw62+7VoYxg6wXBdm6lvlh4K12YlBr8A/53I4w++aaY5hS1wW1EMYE1Kv2YwiRhROVv5nvRbExIXgRhiVY
                M7fGWjvNQypPiJHEA5UmV/ENnca9x4NCcUNyBQZtdY0/vRUl0w15O9NxxrCqfCab0KZHIfgVclBehcL5qfF9fw2ylakVWxPvL286
                RNdEWeTJ3R6scbyls2UeJ6Bznv9SNM96l7vPalPxvUO5nfL9t4yFiQ1GPxdlxX3/ppWEwDWVZtsrCyopp8oW7Mq6FZRIJrh6KAHJ
                tyKEnq7F4AR6UJF4hAbwUDgyKxaU2cm+QxOPmZbEK3cSxY69CDf+raBjVTVvjSrcgjA5p5gEMNdABilsvRK9KIxeoC2YQhQ7CZ71
                +D6o8nnug9N0+s2LHEgjPJkspm1tEs/47uqcsJ19lpoAKBelX+QXL5QGaHc4ITrXeZ33+RkkifQLKe4PZ93z5kepuzzAM/CPrdZE
                xPXdTc6F4u5wiAxFutUECaZvH+Y+K0FghFaW3UGmEqckBH/5TwY0u5MTHY5puImTA61FTfyO4Vc0FD4A4p8NeYHKaxcqFNQ4JS/I
                udpK/WkRijKAEKD21tUumXslW/LCL16goB97fH15iT4xKHkQCPMNd7EcrX9WeKLFSOHx5ukwggECBgkqhkiG9w0BBwGggfQEgfEw
                ge4wgesGCyqGSIb3DQEMCgECoIG0MIGxMBwGCiqGSIb3DQEMAQMwDgQIrMxd0B/qbR0CAggABIGQjo6o+rAZZJGT7EPQzWvK5wU+
                Ikdc+wJtMX8+eeLC1fHXLKbusmGdW6VGjnMhvl83/RDOuzDXy/6tc/ccjVCZ5sPNWdTheyl2Xr1c5fDxTNXhElqSFFDndf+UBRZI
                ZDE5wOB6Iu2T4lld1aFwYkz8dLoiVvzWerWAhPYsfgE36N+k8Ad3v4runbz3W5/j0ogsMSUwIwYJKoZIhvcNAQkVMRYEFMY/i0/3
                Wb3GZhNa0Vsh8YA4VRReMDkwITAJBgUrDgMCGgUABBQ0V48MJGfPEvzjFwybNb2azlbgUAQQKsgoHwgltJnXebK5KP+ezQICCAA=
                """
            }
        }

        struct ImportFailed: Error { let status: OSStatus }

        func load() throws -> SecIdentity {
            guard let data = Data(base64Encoded: pkcs12, options: .ignoreUnknownCharacters) else {
                throw ImportFailed(status: errSecDecode)
            }
            var items: CFArray?
            let status = SecPKCS12Import(
                data as CFData,
                [kSecImportExportPassphrase as String: "quietcast"] as CFDictionary,
                &items
            )
            guard status == errSecSuccess,
                  let first = (items as? [[String: Any]])?.first,
                  let identity = first[kSecImportItemIdentity as String]
            else { throw ImportFailed(status: status) }
            return identity as! SecIdentity
        }

        /// What the setup screen would show for this certificate, and what a
        /// listener would pin.
        func fingerprint() throws -> String {
            var certificate: SecCertificate?
            SecIdentityCopyCertificate(try load(), &certificate)
            return certificate.map(ServerTrustEvaluator.fingerprint(of:)) ?? ""
        }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "uk.co.quietlyuseful.quietcast.tests.tls-server")
    private let handler: @Sendable (Request) -> Response
    private let lock = NSLock()
    private var received: [Request] = []

    init(identity: Identity, handler: @escaping @Sendable (Request) -> Response) throws {
        self.handler = handler
        let tls = NWProtocolTLS.Options()
        guard let secIdentity = sec_identity_create(try identity.load()) else {
            throw Identity.ImportFailed(status: errSecParam)
        }
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, secIdentity)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    /// Every request served so far.
    var requests: [Request] { lock.withLock { received } }

    /// Starts listening and returns the port it was given.
    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        return try await withCheckedThrowingContinuation { continuation in
            let resumed = OnceFlag()
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    if resumed.claim() { continuation.resume(returning: listener.port?.rawValue ?? 0) }
                case let .failed(error):
                    if resumed.claim() { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = Self.parse(buffer) {
                lock.withLock { received.append(request) }
                respond(to: request, on: connection)
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                receive(on: connection, buffer: buffer)
            }
        }
    }

    private func respond(to request: Request, on connection: NWConnection) {
        let response = handler(request)
        var head = "HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n"
        var headers = response.headers
        headers["Content-Length"] = String(response.body.count)
        headers["Connection"] = "close"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        head += "\r\n"
        var bytes = Data(head.utf8)
        if request.method != "HEAD" { bytes.append(response.body) }
        let reply = bytes
        let send: @Sendable () -> Void = {
            connection.send(content: reply, completion: .contentProcessed { _ in connection.cancel() })
        }
        if response.delay > .zero {
            let (seconds, attoseconds) = response.delay.components
            queue.asyncAfter(deadline: .now() + Double(seconds) + Double(attoseconds) / 1e18, execute: send)
        } else {
            send()
        }
    }

    /// One whole request from what has arrived, or `nil` until it has.
    private static func parse(_ buffer: Data) -> Request? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let bodyLength = Int(headers["content-length"] ?? "") ?? 0
        let body = buffer[end.upperBound...]
        guard body.count >= bodyLength else { return nil }
        return Request(
            method: String(requestLine[0]),
            path: String(requestLine[1]),
            headers: headers,
            body: Data(body.prefix(bodyLength))
        )
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 206: "Partial Content"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 416: "Range Not Satisfiable"
        default: "Status"
        }
    }

    /// Serves `body` the way a media server does: the whole of it, or the
    /// part a `Range` header asks for.
    static func file(_ body: Data, contentType: String) -> @Sendable (Request) -> Response {
        { request in
            var headers = ["Content-Type": contentType, "Accept-Ranges": "bytes"]
            guard let range = request.header("Range"), range.hasPrefix("bytes=") else {
                return Response(status: 200, headers: headers, body: body)
            }
            let bounds = range.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
            let start = Int(bounds.first ?? "") ?? 0
            let end = min(Int(bounds.count > 1 ? bounds[1] : "") ?? (body.count - 1), body.count - 1)
            guard start <= end else {
                return Response(status: 416, headers: ["Content-Range": "bytes */\(body.count)"], body: Data())
            }
            headers["Content-Range"] = "bytes \(start)-\(end)/\(body.count)"
            return Response(status: 206, headers: headers, body: body.subdata(in: start..<(end + 1)))
        }
    }
}

/// Lets exactly one of several callbacks resume a continuation.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.withLock {
            defer { claimed = true }
            return !claimed
        }
    }
}
