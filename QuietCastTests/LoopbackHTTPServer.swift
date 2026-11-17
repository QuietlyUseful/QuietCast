import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Android)
import Android
#endif

/// A real HTTP server on 127.0.0.1, on plain sockets, so the transport can be
/// tested on both platforms against a real connection rather than a
/// `URLProtocol` stand-in. A stand-in cannot stage a redirect on Android
/// (corelibs Foundation's `wasRedirectedTo` is a fatal error), and it never
/// exercises the loading system's own redirect, cookie or streaming handling,
/// which is what differs between the two Foundations.
///
/// Plain HTTP only: `LocalTLSServer` is the TLS one (Apple's Network
/// framework, iOS only). One request per connection; every answer closes it.
final class LoopbackHTTPServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let target: String
        /// Header names in lower case.
        let headers: [String: String]
        var path: String { String(target.prefix { $0 != "?" }) }
    }

    enum Answer: Sendable {
        case body(status: Int, headers: [String: String] = [:], Data = Data())
        /// `count` chunks of `chunk` bytes, with no length declared.
        case endless(chunk: Int, count: Int)
        /// Says nothing until the server stops.
        case hold
    }

    let port: UInt16
    private let listener: Int32
    private let answer: @Sendable (Request) -> Answer
    private let lock = NSLock()
    private var seen: [Request] = []
    private var written = 0
    private var stopped = false

    init(answer: @escaping @Sendable (Request) -> Answer) throws {
        self.answer = answer
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_STREAM), 0)
        #endif
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 16) == 0 else { close(fd); throw POSIXError(.EADDRINUSE) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        listener = fd
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [self] in acceptLoop() }
    }

    deinit { stop() }

    var url: URL { URL(string: "http://127.0.0.1:\(port)")! }

    var requests: [Request] { lock.withLock { seen } }

    /// Bytes of body written so far, across every connection.
    var bytesWritten: Int { lock.withLock { written } }

    func stop() {
        let first = lock.withLock { () -> Bool in
            defer { stopped = true }
            return !stopped
        }
        guard first else { return }
        shutdown(listener, Int32(SHUT_RDWR))
        close(listener)
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func acceptLoop() {
        while !isStopped {
            let connection = accept(listener, nil, nil)
            guard connection >= 0 else { if isStopped { return } else { continue } }
            #if canImport(Darwin)
            var yes: Int32 = 1
            setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            #endif
            Thread.detachNewThread { [self] in serve(connection) }
        }
    }

    private func serve(_ connection: Int32) {
        defer { close(connection) }
        guard let request = receive(connection) else { return }
        lock.withLock { seen.append(request) }
        switch answer(request) {
        case let .body(status, headers, data):
            var head = "HTTP/1.1 \(status) Status\r\nConnection: close\r\n"
            var fields = headers
            if fields.keys.first(where: { $0.lowercased() == "content-length" }) == nil {
                fields["Content-Length"] = String(data.count)
            }
            for (name, value) in fields { head += "\(name): \(value)\r\n" }
            head += "\r\n"
            guard transmit(connection, Data(head.utf8)) else { return }
            if request.method != "HEAD", transmit(connection, data) {
                lock.withLock { written += data.count }
            }
        case let .endless(chunk, count):
            guard transmit(connection, Data("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: image/jpeg\r\n\r\n".utf8)) else { return }
            let block = Data(repeating: 0x5A, count: chunk)
            for _ in 0..<count {
                guard transmit(connection, block) else { return }
                lock.withLock { written += chunk }
            }
        case .hold:
            while !isStopped { usleep(20_000) }
        }
    }

    /// The request line and headers. Nothing here sends a body.
    private func receive(_ connection: Int32) -> Request? {
        var buffer = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 4_096)
        let end = Array("\r\n\r\n".utf8)
        while buffer.count < 65_536 {
            let count = recv(connection, &chunk, chunk.count, 0)
            guard count > 0 else { return nil }
            buffer += chunk[0..<count]
            if buffer.count >= 4, (0...(buffer.count - 4)).contains(where: { Array(buffer[$0..<($0 + 4)]) == end }) { break }
        }
        let text = String(decoding: buffer, as: UTF8.self)
        var lines = text.components(separatedBy: "\r\n")
        let parts = lines.removeFirst().split(separator: " ")
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = headers[name].map { "\($0), \(value)" } ?? value
        }
        return Request(method: String(parts[0]), target: String(parts[1]), headers: headers)
    }

    /// All of `data`, or false once the other side has gone.
    private func transmit(_ connection: Int32, _ data: Data) -> Bool {
        #if canImport(Darwin)
        let flags: Int32 = 0
        #else
        let flags = Int32(MSG_NOSIGNAL)
        #endif
        return data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let sent = send(connection, raw.baseAddress! + offset, raw.count - offset, flags)
                guard sent > 0 else { return false }
                offset += sent
            }
            return true
        }
    }
}
