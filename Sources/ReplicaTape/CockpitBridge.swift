import Foundation

/// The optional bridge with Cockpit (or any planning tool that speaks the same JSON).
///
/// Direction is deliberate: **AlphaReplica pulls**. Cockpit composes what goes on a
/// tape; AlphaReplica asks for compositions, writes them, then reports back. Cockpit
/// never writes on the archive machine. The contract is documented in docs/bridge.md.
public struct CockpitBridge: Sendable {
    public struct Item: Codable, Equatable, Sendable {
        /// What the operator calls it (a film).
        public var name: String
        /// Absolute path of the folder to archive, as seen from the archive machine.
        public var path: String
        public var bytes: UInt64
        /// Where it should land on the tape, relative to the tape root (defaults to the folder name).
        public var pathOnTape: String?
        public init(name: String, path: String, bytes: UInt64, pathOnTape: String?) {
            self.name = name; self.path = path; self.bytes = bytes; self.pathOnTape = pathOnTape
        }
    }

    public struct Composition: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var name: String
        public var author: String?
        public var created: Date?
        public var generation: Int?
        /// The tape Cockpit chose, if any (nil: AlphaReplica plans).
        public var tape: String?
        public var items: [Item]
        public var bytes: UInt64 { items.reduce(0) { $0 + $1.bytes } }
        public init(id: String, name: String, author: String?, created: Date?, generation: Int?, tape: String?, items: [Item]) {
            self.id = id; self.name = name; self.author = author; self.created = created; self.generation = generation
            self.tape = tape; self.items = items
        }
    }

    public struct Archived: Codable, Equatable, Sendable {
        public struct TapeUnits: Codable, Equatable, Sendable {
            public var tape: String; public var items: [String]
            public init(tape: String, items: [String]) { self.tape = tape; self.items = items }
        }
        public var tapes: [TapeUnits]
        public var failed: [String]
        public init(tapes: [TapeUnits], failed: [String]) { self.tapes = tapes; self.failed = failed }
    }

    public var baseURL: URL
    public var token: String?

    public init(baseURL: URL, token: String?) { self.baseURL = baseURL; self.token = token }

    func request(_ path: String, method: String = "GET", body: Data? = nil) -> URLRequest {
        var r = URLRequest(url: baseURL.appendingPathComponent(path))
        r.httpMethod = method
        r.timeoutInterval = 20
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token, !token.isEmpty { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body { r.httpBody = body; r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return r
    }

    public static func decodeCompositions(_ data: Data) throws -> [Composition] {
        struct Envelope: Decodable { var compositions: [Composition] }
        let d = JSONDecoder()
        // ISO 8601, with or without fractional seconds: a planner that prints
        // JavaScript's toISOString() (".123Z") must not have its whole list refused.
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let text = try c.decode(String.self)
            if let date = parseISO8601(text) { return date }
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Expected an ISO 8601 date, got \(text)")
        }
        return try d.decode(Envelope.self, from: data).compositions
    }

    static func parseISO8601(_ text: String) -> Date? {
        let whole = ISO8601DateFormatter()
        if let date = whole.date(from: text) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text)
    }

    /// GET /api/replica/compositions — compositions ready to be written.
    public func compositions() async throws -> [Composition] {
        let (data, resp) = try await URLSession.shared.data(for: request("api/replica/compositions"))
        try Self.check(resp, data)
        return try Self.decodeCompositions(data)
    }

    /// POST /api/replica/compositions/<id>/archived — what ended up on which tape.
    public func reportArchived(_ id: String, _ a: Archived) async throws {
        let body = try JSONEncoder().encode(a)
        let (data, resp) = try await URLSession.shared.data(for: request("api/replica/compositions/\(id)/archived", method: "POST", body: body))
        try Self.check(resp, data)
    }

    static func check(_ resp: URLResponse, _ data: Data) throws {
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            throw TapeError("Cockpit answered \(code): \(String(decoding: data.prefix(200), as: UTF8.self))")
        }
    }
}
