import Foundation

/// The headers a listener types for a server, and what is refused (1.4,
/// F12). Shared with Android; the view is the fields and these words.
public struct RequestHeaderForm: Equatable, Sendable {
    public struct Row: Identifiable, Equatable, Sendable {
        public let id: UUID
        public var name: String
        public var value: String

        public init(id: UUID = UUID(), name: String = "", value: String = "") {
            self.id = id
            self.name = name
            self.value = value
        }
    }

    public let kind: ServerKind
    public var rows: [Row]
    /// What is saved, to say whether anything has changed.
    private var saved: [RequestHeader]

    public init(kind: ServerKind, headers: [RequestHeader] = []) {
        self.kind = kind
        saved = headers
        rows = headers.map { Row(name: $0.name, value: $0.value) }
    }

    /// More than a gateway asks for, and few enough to read on one screen.
    public static let most = 6

    public var canAdd: Bool { rows.count < Self.most }

    public mutating func add() {
        guard canAdd else { return }
        rows.append(Row())
    }

    public mutating func remove(_ id: UUID) {
        rows.removeAll { $0.id == id }
    }

    // MARK: - Cloudflare Access

    /// The two headers a Cloudflare Access service token is sent as.
    public static let cloudflareAccess = ["CF-Access-Client-Id", "CF-Access-Client-Secret"]

    private var missingCloudflareNames: [String] {
        let names = Set(rows.map { $0.name.trimmingCharacters(in: .whitespaces).lowercased() })
        return Self.cloudflareAccess.filter { !names.contains($0.lowercased()) }
    }

    /// Offered until both names are there, while there is room for them.
    public var offersCloudflareAccess: Bool {
        let missing = missingCloudflareNames.count
        let filled = rows.filter { !($0.name.isEmpty && $0.value.isEmpty) }.count
        return missing > 0 && filled + missing <= Self.most
    }

    /// The two names, ready for their values; a row left empty is used up
    /// rather than left above them.
    public mutating func addCloudflareAccess() {
        guard offersCloudflareAccess else { return }
        rows.removeAll { $0.name.isEmpty && $0.value.isEmpty }
        for name in missingCloudflareNames { rows.append(Row(name: name)) }
    }

    // MARK: - What is sent

    /// The rows with something in them, trimmed. A value keeps what is
    /// inside it: a token may hold a space.
    public var headers: [RequestHeader] {
        rows.compactMap { row in
            let name = row.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = row.value.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty && value.isEmpty ? nil : RequestHeader(name: name, value: value)
        }
    }

    public var hasChanged: Bool { headers != saved }

    /// The value on the Request headers row of a server's page: whether any
    /// are sent, not how many. The count is on their own page; the row says
    /// what matters from outside it.
    public static func summary(of headers: [RequestHeader]) -> String {
        headers.isEmpty ? CoreStrings.text("None") : CoreStrings.text("In use")
    }

    /// A row with a name and no value yet, or the reverse: still being
    /// typed, which is not a mistake to be told about in red. The page
    /// offers no Save until it is finished; `problem` says why if asked.
    public var isIncomplete: Bool {
        headers.contains { $0.name.isEmpty || $0.value.isEmpty }
    }

    /// These are what is saved now. **The rows stay as they are**: a page
    /// that made its fields again after saving had iOS offer to keep a
    /// gateway's token as a password, since a filled secure field had just
    /// gone away (seen in the tour, 2026-12-27).
    public mutating func settle(as saved: [RequestHeader]) {
        self.saved = saved
    }

    /// Names the app or the system sends itself. One of these from a field
    /// either does nothing or breaks every request in a way nothing explains.
    static let reserved: Set<String> = [
        "host", "content-length", "content-type", "connection", "range", "accept-encoding",
        "transfer-encoding", "upgrade", "user-agent", "cookie", "te", "expect",
    ]

    /// RFC 9110's `token`: what a header's name may be made of.
    private static let nameCharacters = CharacterSet(
        charactersIn: "!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
    )

    /// Why these cannot be sent, in the listener's words, or `nil`.
    public var problem: String? {
        var seen: Set<String> = []
        for header in headers {
            if header.name.isEmpty {
                return CoreStrings.text("A header needs a name.")
            }
            if header.value.isEmpty {
                return CoreStrings.text("\(header.name) needs a value.")
            }
            guard header.name.unicodeScalars.allSatisfy(Self.nameCharacters.contains) else {
                return CoreStrings.text("\(header.name) isn't a valid header name: letters, digits and hyphens, with no spaces or colon.")
            }
            // A line break in a value is a second header of someone else's
            // choosing; no keyboard types one, and a paste can.
            guard header.value.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else {
                return CoreStrings.text("The value of \(header.name) holds a line break or a character that can't be sent.")
            }
            let lowered = header.name.lowercased()
            if Self.reserved.contains(lowered) {
                return CoreStrings.text("QuietCast sends \(header.name) itself, so it can't be set here.")
            }
            // Audiobookshelf's sign-in is this header. Navidrome's is in the
            // address, which leaves it free for a proxy's own password.
            if lowered == "authorization", kind == .audiobookshelf {
                return CoreStrings.text("QuietCast signs in to Audiobookshelf with the Authorization header, so it can't be set here.")
            }
            guard seen.insert(lowered).inserted else {
                return CoreStrings.text("\(header.name) is there twice.")
            }
        }
        return nil
    }

    // MARK: - Saving for a server already signed in to

    public enum Outcome: Equatable, Sendable {
        case said(String)
        case failed(String)
    }

    /// Keeps them for a saved server, and says what its address made of them.
    @MainActor
    public func save(to servers: ServerStore, for id: UUID) async -> Outcome {
        if let problem { return .failed(problem) }
        switch await servers.setRequestHeaders(headers, for: id) {
        case .answered:
            return .said(CoreStrings.text("Saved. Your server answers with these."))
        case .notTheServer:
            return .failed(CoreStrings.text("Saved, but the address still doesn't answer as your server. Check each name and value against your gateway."))
        case .notTried:
            return .said(CoreStrings.text("Saved. The main address can't be reached from this network, so these haven't been tried yet."))
        case .removed:
            return .said(CoreStrings.text("Removed. Nothing extra is sent to this server."))
        case .failed:
            return .failed(CoreStrings.text("These couldn't be saved on this device."))
        }
    }
}
