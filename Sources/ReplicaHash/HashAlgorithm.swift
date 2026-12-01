import Foundation
import CryptoKit
import CXXHash

/// The checksum algorithms ASC MHL v2 knows, under the element names it uses.
///
/// `xxh128` is the default: it is the fastest on Apple silicon and what the ASC
/// recommends for new work. `xxh64` stays for legacy tools — Canister's MHLs and
/// Cockpit's importer read xxhash64 — and MD5/SHA1 for labs that still ask.
public enum HashAlgorithm: String, CaseIterable, Codable, Sendable, Comparable {
    case xxh64, xxh3, xxh128, md5, sha1, c4

    /// MHL element name, also the CLI spelling.
    public var name: String { rawValue }

    /// Rough relative cost, used to order work and to warn in the UI.
    public var isSlow: Bool { self == .md5 || self == .sha1 || self == .c4 }

    public static func < (a: HashAlgorithm, b: HashAlgorithm) -> Bool {
        allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
    }

    public func makeHasher() -> StreamingHasher {
        switch self {
        case .xxh64: return XXH64Hasher()
        case .xxh3: return XXH3Hasher()
        case .xxh128: return XXH128Hasher()
        case .md5: return CryptoHasher<Insecure.MD5>(encoding: .hex)
        case .sha1: return CryptoHasher<Insecure.SHA1>(encoding: .hex)
        case .c4: return CryptoHasher<SHA512>(encoding: .c4)
        }
    }

    /// The raw bytes behind a digest string, as ASC MHL feeds them into
    /// directory hashes: hex decoded for every algorithm but C4, base58 for C4.
    public func bytes(fromDigest digest: String) -> [UInt8]? {
        switch self {
        case .c4: return C4.decode(digest)
        default: return Hex.decode(digest)
        }
    }

    /// Hash a whole byte buffer in one go.
    public func digest(of data: Data) -> String {
        let h = makeHasher()
        data.withUnsafeBytes { h.update($0) }
        return h.finalize()
    }

    public func digest(of bytes: [UInt8]) -> String {
        let h = makeHasher()
        bytes.withUnsafeBytes { h.update($0) }
        return h.finalize()
    }

    /// Parse "xxh128,md5" into algorithms, rejecting unknown names.
    public static func parseList(_ s: String) throws -> [HashAlgorithm] {
        let parts = s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        var out: [HashAlgorithm] = []
        for p in parts where !p.isEmpty {
            guard let a = HashAlgorithm(rawValue: p) else { throw HashError.unknownAlgorithm(p) }
            if !out.contains(a) { out.append(a) }
        }
        if out.isEmpty { throw HashError.unknownAlgorithm(s) }
        return out
    }
}

public enum HashError: Error, CustomStringConvertible {
    case unknownAlgorithm(String)
    public var description: String {
        switch self {
        case .unknownAlgorithm(let s):
            return "Unknown checksum “\(s)”. Use one of: \(HashAlgorithm.allCases.map(\.name).joined(separator: ", "))."
        }
    }
}

/// An incremental hasher. Not thread-safe; one per stream.
public protocol StreamingHasher: AnyObject {
    func update(_ buffer: UnsafeRawBufferPointer)
    /// The digest string in the encoding ASC MHL uses. Call once.
    func finalize() -> String
}

// MARK: - xxHash

final class XXH64Hasher: StreamingHasher {
    private let state: OpaquePointer
    init() { state = XXH64_createState(); XXH64_reset(state, 0) }
    deinit { XXH64_freeState(state) }
    func update(_ b: UnsafeRawBufferPointer) { if b.count > 0 { XXH64_update(state, b.baseAddress, b.count) } }
    func finalize() -> String { Hex.u64(XXH64_digest(state)) }
}

final class XXH3Hasher: StreamingHasher {
    private let state: OpaquePointer
    init() { state = XXH3_createState(); XXH3_64bits_reset(state) }
    deinit { XXH3_freeState(state) }
    func update(_ b: UnsafeRawBufferPointer) { if b.count > 0 { XXH3_64bits_update(state, b.baseAddress, b.count) } }
    func finalize() -> String { Hex.u64(XXH3_64bits_digest(state)) }
}

final class XXH128Hasher: StreamingHasher {
    private let state: OpaquePointer
    init() { state = XXH3_createState(); XXH3_128bits_reset(state) }
    deinit { XXH3_freeState(state) }
    func update(_ b: UnsafeRawBufferPointer) { if b.count > 0 { XXH3_128bits_update(state, b.baseAddress, b.count) } }
    func finalize() -> String {
        // Canonical form is big-endian, high half first — what `xxhsum -H2`
        // and Python's xxh3_128().hexdigest() print.
        let h = XXH3_128bits_digest(state)
        return Hex.u64(h.high64) + Hex.u64(h.low64)
    }
}

// MARK: - CryptoKit

final class CryptoHasher<H: HashFunction>: StreamingHasher {
    enum Encoding { case hex, c4 }
    private var h = H()
    private let encoding: Encoding
    init(encoding: Encoding) { self.encoding = encoding }
    func update(_ b: UnsafeRawBufferPointer) { h.update(bufferPointer: b) }
    func finalize() -> String {
        let bytes = Array(h.finalize())
        switch encoding {
        case .hex: return Hex.encode(bytes)
        case .c4: return C4.encode(sha512: bytes)
        }
    }
}

// MARK: - Encodings

public enum Hex {
    private static let digits = Array("0123456789abcdef".utf8)

    public static func u64(_ v: UInt64) -> String {
        var out = [UInt8](repeating: 0, count: 16)
        var x = v
        for i in (0..<16).reversed() { out[i] = digits[Int(x & 0xF)]; x >>= 4 }
        return String(decoding: out, as: UTF8.self)
    }

    public static func encode(_ bytes: [UInt8]) -> String {
        var out = [UInt8](); out.reserveCapacity(bytes.count * 2)
        for b in bytes { out.append(digits[Int(b >> 4)]); out.append(digits[Int(b & 0xF)]) }
        return String(decoding: out, as: UTF8.self)
    }

    public static func decode(_ s: String) -> [UInt8]? {
        let u = Array(s.utf8)
        guard u.count % 2 == 0 else { return nil }
        func nib(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 97...102: return c - 87
            case 65...70: return c - 55
            default: return nil
            }
        }
        var out = [UInt8](); out.reserveCapacity(u.count / 2)
        var i = 0
        while i < u.count {
            guard let hi = nib(u[i]), let lo = nib(u[i + 1]) else { return nil }
            out.append(hi << 4 | lo); i += 2
        }
        return out
    }
}

/// C4 ID (SMPTE ST 2114): "c4" + base58 of the SHA-512, left-padded with '1' to 90 characters.
public enum C4 {
    static let charset = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz".utf8)

    public static func encode(sha512 bytes: [UInt8]) -> String {
        // Repeated division of a big-endian byte array by 58.
        var num = bytes
        var digits: [UInt8] = []
        while num.contains(where: { $0 != 0 }) {
            var rem = 0
            var next: [UInt8] = []
            next.reserveCapacity(num.count)
            for b in num {
                let acc = rem * 256 + Int(b)
                let q = acc / 58
                rem = acc % 58
                if !(next.isEmpty && q == 0) { next.append(UInt8(q)) }
            }
            digits.append(charset[rem])
            num = next
        }
        let body = String(decoding: digits.reversed(), as: UTF8.self)
        return "c4" + String(repeating: "1", count: max(0, 88 - body.count)) + body
    }

    public static func decode(_ s: String) -> [UInt8]? {
        let u = Array(s.utf8)
        guard u.count == 90, u[0] == UInt8(ascii: "c"), u[1] == UInt8(ascii: "4") else { return nil }
        var out = [UInt8](repeating: 0, count: 64)
        for c in u[2...] {
            guard let v = charset.firstIndex(of: c) else { return nil }
            var carry = v
            for i in (0..<64).reversed() {
                let acc = Int(out[i]) * 58 + carry
                out[i] = UInt8(acc & 0xFF)
                carry = acc >> 8
            }
            if carry != 0 { return nil }
        }
        return out
    }
}
