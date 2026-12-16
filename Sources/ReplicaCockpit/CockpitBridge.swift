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
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            tapes = try c.decodeIfPresent([TapeUnits].self, forKey: .tapes) ?? []
            failed = try c.decodeIfPresent([String].self, forKey: .failed) ?? []
        }

        /// One finished job of a composition, as the report needs it. Items are named by their id
        /// (`CompositionLedger.Item.id`: unique in the composition), not by their name.
        public struct JobOutcome: Codable, Equatable, Sendable {
            public var tapes: [String]
            /// Per tape (same order), the composition's items sealed there.
            public var sealed: [[String]]
            /// The composition's items the job was to write (a hand-dropped folder beside them is not).
            public var items: [String]
            /// A duplicate: an item counts as archived only when sealed on every tape of the job.
            public var duplicate: Bool
            public init(tapes: [String], sealed: [[String]], items: [String], duplicate: Bool) {
                self.tapes = tapes; self.sealed = sealed; self.items = items; self.duplicate = duplicate
            }
            public init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                tapes = try c.decodeIfPresent([String].self, forKey: .tapes) ?? []
                sealed = try c.decodeIfPresent([[String]].self, forKey: .sealed) ?? []
                items = try c.decodeIfPresent([String].self, forKey: .items) ?? []
                duplicate = try c.decodeIfPresent(Bool.self, forKey: .duplicate) ?? false
            }
            /// The items this job archived.
            public var archived: Set<String> {
                guard let first = sealed.first else { return [] }
                if duplicate { return Set(first.filter { u in sealed.allSatisfy { $0.contains(u) } && sealed.count == tapes.count }) }
                return Set(sealed.joined())
            }
        }

        /// The report of a composition (`items`, in its order: id and name) once nothing more of it
        /// can happen: nil while a job of it is still running or waiting (`active`), or while an item
        /// not archived yet may still be written in this session (`pending`: ids the operator still
        /// has in the list — never tried, or failed and kept to try again). A composition written in
        /// Spread is two jobs, one in One drive mode may be several: the report gathers what each
        /// sealed, per tape (a tape written by two jobs listed once). `failed`: the items archived by
        /// no job (sealed nowhere; for a duplicate, not sealed on both of its tapes). Names are what
        /// version 1 carries; ids keep two items apart until then.
        public static func report(items: [CompositionLedger.Item], finished: [JobOutcome], active: Int, pending: Set<String>) -> Archived? {
            guard active == 0, pending.isEmpty, !finished.isEmpty else { return nil }
            let wanted = Set(items.map(\.id))
            var order: [String] = []
            var perTape: [String: Set<String>] = [:]
            for j in finished {
                for (i, t) in j.tapes.enumerated() {
                    let here = Set(i < j.sealed.count ? j.sealed[i] : []).intersection(wanted)
                    if perTape[t] == nil { order.append(t); perTape[t] = [] }
                    perTape[t]!.formUnion(here)
                }
            }
            let archived = finished.reduce(into: Set<String>()) { $0.formUnion($1.archived) }
            return Archived(tapes: order.compactMap { t in
                                let on = items.filter { perTape[t]!.contains($0.id) }.map(\.name)
                                return on.isEmpty ? nil : TapeUnits(tape: t, items: on)
                            },
                            failed: items.filter { !archived.contains($0.id) }.map(\.name))
        }

        /// As above, for items whose names are their ids.
        public static func report(items: [String], finished: [JobOutcome], active: Int, pending: Set<String>) -> Archived? {
            report(items: items.map { CompositionLedger.Item(id: $0, name: $0) }, finished: finished, active: active, pending: pending)
        }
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

    /// POST /api/replica/compositions/<id>/archived — what ended up on which tape. Throws unless the
    /// planner answers 2xx (the report is then kept and sent again: `CompositionLedger`).
    public func reportArchived(_ id: String, _ a: Archived) async throws {
        let body = try JSONEncoder().encode(a)
        let (data, resp) = try await URLSession.shared.data(for: request("api/replica/compositions/\(id)/archived", method: "POST", body: body))
        try Self.check(resp, data)
    }

    /// The planner answered something other than 2xx.
    public struct Refusal: Error, CustomStringConvertible, Equatable {
        public var code: Int
        public var message: String
        public init(code: Int, message: String) { self.code = code; self.message = message }
        public var description: String { "Cockpit answered \(code): \(message)" }
        /// A refusal sending again will not change: the report itself is refused (400 malformed, 404
        /// no such composition, 409 closed, 410 gone, 422 not accepted).
        public var isPermanent: Bool { [400, 404, 409, 410, 422].contains(code) }
        /// Not authorised (401, 403): the planner token (Settings › Tape › Cockpit bridge) is wrong or
        /// expired. Not for good: sent again once the settings change, or at the next launch.
        public var isUnauthorised: Bool { code == 401 || code == 403 }
    }

    static func check(_ resp: URLResponse, _ data: Data) throws {
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            throw Refusal(code: code, message: String(decoding: data.prefix(200), as: UTF8.self))
        }
    }
}
