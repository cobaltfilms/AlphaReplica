import XCTest
@testable import ReplicaHash

/// Expected values come from Python's xxhash/hashlib and ascmhl's C4 — an
/// independent implementation, not this one.
final class HashTests: XCTestCase {
    struct Vector { let data: [UInt8]; let x64, x3, x128, md5, sha1, c4: String }

    static let vectors: [Vector] = [
        Vector(data: [], x64: "ef46db3751d8e999", x3: "2d06800538d394c2", x128: "99aa06d3014798d86001c324468d497f",
               md5: "d41d8cd98f00b204e9800998ecf8427e", sha1: "da39a3ee5e6b4b0d3255bfef95601890afd80709",
               c4: "c459dsjfscH38cYeXXYogktxf4Cd9ibshE3BHUo6a58hBXmRQdZrAkZzsWcbWtDg5oQstpDuni4Hirj75GEmTc1sFT"),
        Vector(data: Array("AlphaReplica".utf8), x64: "5665fd478854159e", x3: "82c34c9bea8d99ee", x128: "71ca0415f22a1a06bb3fc537ef69de9a",
               md5: "55fceef4376d46ed539f802185e9fe9b", sha1: "51b522fc59ffd561b21973c9f55b0ef3206c638f",
               c4: "c44w1mib847o1PzRQKcHYJorUeQJiubRaTyfiwQ7bQUxbinby8qqZFhWw855dfBy8LMdP69RVYma8QEPSkNziBJhCG"),
        Vector(data: (0..<4099).flatMap { _ in (0...255).map { UInt8($0) } }, x64: "080edd5feee4274d", x3: "ebd7da7da24295f8",
               x128: "3eb413071bb36356ebd7da7da24295f8", md5: "5904ba4cc89513dbed12b0d5933e8e3a",
               sha1: "ee530133b4a64868051d615d148a51143053b615",
               c4: "c421nU7kdF5bRnfY3zUiwQ1ZcycT9sBBWncUQpUypCtYd3WzaKkNWbcFdwRv8wxvMMhputRdLbYyYBGCk4KCoy2jy6"),
    ]

    func testOneShotVectors() {
        for v in Self.vectors {
            XCTAssertEqual(HashAlgorithm.xxh64.digest(of: v.data), v.x64)
            XCTAssertEqual(HashAlgorithm.xxh3.digest(of: v.data), v.x3)
            XCTAssertEqual(HashAlgorithm.xxh128.digest(of: v.data), v.x128)
            XCTAssertEqual(HashAlgorithm.md5.digest(of: v.data), v.md5)
            XCTAssertEqual(HashAlgorithm.sha1.digest(of: v.data), v.sha1)
            XCTAssertEqual(HashAlgorithm.c4.digest(of: v.data), v.c4)
        }
    }

    /// Streaming in odd-sized chunks, through MultiHasher's parallel path, must equal one-shot.
    func testStreamingInChunksMatches() {
        let v = Self.vectors[2]
        let mh = MultiHasher(HashAlgorithm.allCases)
        var i = 0
        let sizes = [1, 7, 4096, 65_537, 1_000_003]
        var k = 0
        while i < v.data.count {
            let n = min(sizes[k % sizes.count], v.data.count - i)
            v.data[i..<(i + n)].withUnsafeBytes { mh.update($0) }
            i += n; k += 1
        }
        let out = mh.finalize()
        XCTAssertEqual(out[.xxh64], v.x64)
        XCTAssertEqual(out[.xxh3], v.x3)
        XCTAssertEqual(out[.xxh128], v.x128)
        XCTAssertEqual(out[.md5], v.md5)
        XCTAssertEqual(out[.sha1], v.sha1)
        XCTAssertEqual(out[.c4], v.c4)
    }

    func testFileHasherMatchesOneShot() throws {
        let v = Self.vectors[2]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("replica-hash-\(UUID()).bin")
        try Data(v.data).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let h = try FileHasher.hash(url: url, algorithms: [.xxh128, .md5], bufferSize: 65_536)
        XCTAssertEqual(h[.xxh128], v.x128)
        XCTAssertEqual(h[.md5], v.md5)
    }

    func testC4RoundTrip() {
        for v in Self.vectors {
            let bytes = C4.decode(v.c4)
            XCTAssertNotNil(bytes)
            XCTAssertEqual(C4.encode(sha512: bytes!), v.c4)
        }
        XCTAssertNil(C4.decode("c4tooShort"))
    }

    func testHexRoundTripAndBadInput() {
        XCTAssertEqual(Hex.decode("00ff10Ab"), [0x00, 0xFF, 0x10, 0xAB])
        XCTAssertEqual(Hex.encode([0x00, 0xFF, 0x10, 0xAB]), "00ff10ab")
        XCTAssertNil(Hex.decode("abc"))
        XCTAssertNil(Hex.decode("zz"))
        XCTAssertEqual(Hex.u64(0x0123456789abcdef), "0123456789abcdef")
    }

    func testParseList() throws {
        XCTAssertEqual(try HashAlgorithm.parseList("xxh128, MD5,xxh128"), [.xxh128, .md5])
        XCTAssertThrowsError(try HashAlgorithm.parseList("crc32"))
        XCTAssertThrowsError(try HashAlgorithm.parseList(""))
    }
}
