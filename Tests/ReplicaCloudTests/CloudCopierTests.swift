import XCTest
@testable import ReplicaCloud
import ReplicaEngine
import ReplicaMHL
import ReplicaHash

/// The cloud stage against rclone's local backend: a folder on this Mac stands in for the cloud, so
/// every rule (no overwrite, read-back, heal, seal, history) runs through the real rclone commands.
/// Needs rclone: scripts/fetch-rclone.sh (or brew install rclone); skipped otherwise.
final class CloudCopierTests: XCTestCase {
    var root: URL!
    var card: URL!
    var raid: URL!
    var rclone: Rclone!
    let fm = FileManager.default

    static var rcloneURL: URL? {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let built = repo.appendingPathComponent("build/rclone/rclone")
        if FileManager.default.isExecutableFile(atPath: built.path) { return built }
        return Rclone.locate()
    }

    override func setUpWithError() throws {
        guard let exe = Self.rcloneURL else { throw XCTSkip("rclone not found: run scripts/fetch-rclone.sh") }
        root = fm.temporaryDirectory.appendingPathComponent("replica-cloud-\(UUID().uuidString)")
        rclone = Rclone(executable: exe, config: RcloneConfig(url: root.appendingPathComponent("rclone.conf"), password: nil))
        card = root.appendingPathComponent("A012_SXS")
        try fm.createDirectory(at: card.appendingPathComponent("XDROOT/Clip"), withIntermediateDirectories: true)
        for (i, size) in [300_001, 1_048_576, 2_000_000, 7].enumerated() {
            try randomData(size, seed: UInt64(i + 1)).write(to: card.appendingPathComponent("XDROOT/Clip/A012C00\(i + 1).MXF"))
        }
        try Data("<xml/>".utf8).write(to: card.appendingPathComponent("XDROOT/MEDIAPRO.XML"))
        try Data("a name with spaces".utf8).write(to: card.appendingPathComponent("XDROOT/Clip/-take 2 (é).txt"))
        try Data().write(to: card.appendingPathComponent(".DS_Store"))
        try fm.createDirectory(at: card.appendingPathComponent("XDROOT/Sub/Empty"), withIntermediateDirectories: true)
        // The sealed copy on the RAID the cloud stage starts from.
        raid = root.appendingPathComponent("RAID/A012_SXS")
        let r = try CopyEngine(journal: nil).run(CopyJobSpec(source: card, destinations: [raid], options: copyOptions()))
        XCTAssertTrue(r.isSealed)
    }

    override func tearDownWithError() throws { if let root { try? fm.removeItem(at: root) } }

    func randomData(_ n: Int, seed: UInt64) -> Data {
        var x = seed &* 0x9E3779B97F4A7C15 | 1
        var d = Data(count: n)
        d.withUnsafeMutableBytes { p in
            for i in 0..<n { x ^= x << 13; x ^= x >> 7; x ^= x << 17; p[i] = UInt8(truncatingIfNeeded: x) }
        }
        return d
    }

    func copyOptions(_ algos: [HashAlgorithm] = [.xxh128, .md5]) -> CopyOptions {
        var o = CopyOptions()
        o.algorithms = algos
        o.bufferSize = 256 << 10
        return o
    }

    var cloudFolder: URL { root.appendingPathComponent("CLOUD/PEX/A012_SXS") }
    var target: CloudTarget { CloudTarget(remote: "", path: cloudFolder.path) }

    func spec(from source: URL? = nil, _ change: (inout CloudOptions) -> Void = { _ in }) -> CloudStageSpec {
        var o = CloudOptions(copy: copyOptions())
        o.transfers = 3
        change(&o)
        return CloudStageSpec(source: source ?? raid, target: target, options: o)
    }

    func mediaFiles(_ url: URL) throws -> [String] {
        try FileScan.relativeFiles(root: url, ignore: MHLIgnore(MHLIgnore.defaultPatterns + MHLIgnore.volumeNoise))
    }

    func assertSameContent(_ a: URL, _ b: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let fa = try mediaFiles(a), fb = try mediaFiles(b)
        XCTAssertEqual(fa, fb, file: file, line: line)
        for p in fa {
            XCTAssertEqual(try Data(contentsOf: a.appendingPathComponent(p)), try Data(contentsOf: b.appendingPathComponent(p)), p, file: file, line: line)
        }
    }

    // MARK: -

    func testUploadReadBackSealsAndContinuesTheHistory() throws {
        var phases: [CloudPhase] = []
        let r = try CloudCopier(rclone: rclone, journal: nil).run(spec()) { e in if case .phase(let p) = e { phases.append(p) } }
        XCTAssertEqual(r.state, .sealed, "\(r.failures)")
        XCTAssertEqual(r.fileCount, 6)
        XCTAssertEqual(r.uploadedFiles, 6)
        XCTAssertEqual(r.filesVerified, 6)
        XCTAssertEqual(r.verificationHash, "xxh128")
        XCTAssertFalse(phases.contains(.hashing), "the RAID copy's MHL gives every hash: nothing is hashed before the upload")
        XCTAssertNotNil(r.mhlSHA256)
        try assertSameContent(card, cloudFolder)

        // The cloud folder carries the RAID's history and adds its own generation, verified against it.
        let h = try MHLHistory.load(root: cloudFolder)
        XCTAssertEqual(h.generations.count, 2)
        XCTAssertEqual(h.generations.last?.fileName, r.mhlGeneration)
        XCTAssertEqual(h.chainProblems(), [])
        XCTAssertTrue(h.generations.last!.list.files.allSatisfy { $0.hashes.allSatisfy { $0.action == .verified } })
        let report = try MHLVerifier.verify(root: cloudFolder)
        XCTAssertTrue(report.isClean && report.unrecorded.isEmpty, "\(report)")
        // An empty folder of the card exists in the cloud too (rclone sends files; folders are made).
        var isDir: ObjCBool = false
        XCTAssertTrue(fm.fileExists(atPath: cloudFolder.appendingPathComponent("XDROOT/Sub/Empty").path, isDirectory: &isDir) && isDir.boolValue)
        XCTAssertTrue(r.warnings.isEmpty, "\(r.warnings)")
    }

    func testLeafEmptyDirectories() {
        XCTAssertEqual(CloudCopier.leafEmptyDirectories(directories: ["A", "A/B", "A/B/C", "D", "E"], files: ["A/x.mov", "D/y.wav"]),
                       ["A/B/C", "E"])
    }

    func testRunAgainSendsNothingAndSealsAgain() throws {
        _ = try CloudCopier(rclone: rclone, journal: nil).run(spec())
        let r = try CloudCopier(rclone: rclone, journal: nil).run(spec())
        XCTAssertEqual(r.state, .sealed, "\(r.failures)")
        XCTAssertEqual(r.uploadedFiles, 0)
        XCTAssertEqual(r.filesVerified, 6)
        XCTAssertEqual(try MHLHistory.load(root: cloudFolder).generations.count, 3)
    }

    func testIncrementalSendsOnlyNewFiles() throws {
        _ = try CloudCopier(rclone: rclone, journal: nil).run(spec { $0.incremental = true })
        // A new file on the RAID copy that its MHL does not know yet: hashed, then sent.
        try randomData(123_456, seed: 99).write(to: raid.appendingPathComponent("XDROOT/Clip/A012C005.MXF"))
        var phases: [CloudPhase] = []
        let r = try CloudCopier(rclone: rclone, journal: nil).run(spec { $0.incremental = true }) { e in if case .phase(let p) = e { phases.append(p) } }
        XCTAssertEqual(r.state, .sealed, "\(r.failures)")
        XCTAssertTrue(phases.contains(.hashing))
        XCTAssertEqual(r.uploadedFiles, 1)
        XCTAssertEqual(r.unchanged, 6)
        let last = try MHLHistory.load(root: cloudFolder).generations.last!
        XCTAssertEqual(last.list.files.map(\.path), ["XDROOT/Clip/A012C005.MXF"])
    }

    func testADifferentFileInTheCloudIsNeverReplaced() throws {
        let clash = cloudFolder.appendingPathComponent("XDROOT/Clip/A012C001.MXF")
        try fm.createDirectory(at: clash.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("someone else's file".utf8).write(to: clash)
        let r = try CloudCopier(rclone: rclone, journal: nil).run(spec())
        XCTAssertEqual(r.state, .failed)
        XCTAssertEqual(r.failures.map(\.path), ["XDROOT/Clip/A012C001.MXF"])
        XCTAssertEqual(r.failures.first?.kind, .conflict)
        XCTAssertEqual(try Data(contentsOf: clash), Data("someone else's file".utf8))
        XCTAssertEqual(r.uploadedFiles, 5, "the other files are still sent and verified")
        XCTAssertFalse(fm.fileExists(atPath: cloudFolder.appendingPathComponent("ascmhl").path), "not sealed: no MHL")
    }

    func testSameSizeDifferentContentNotSentByUsIsAConflict() throws {
        let clash = cloudFolder.appendingPathComponent("XDROOT/MEDIAPRO.XML")
        try fm.createDirectory(at: clash.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("<abc/>".utf8).write(to: clash)                              // same 6 bytes as "<xml/>"
        let r = try CloudCopier(rclone: rclone, journal: nil).run(spec())
        XCTAssertEqual(r.state, .failed)
        XCTAssertEqual(r.failures.first?.kind, .conflict)
        XCTAssertEqual(try Data(contentsOf: clash), Data("<abc/>".utf8))
    }

    func testAFileDamagedInTheCloudIsSentAgain() throws {
        let copier = CloudCopier(rclone: rclone, journal: nil)
        copier.hooks.afterUpload = { t in
            let u = URL(fileURLWithPath: t.path).appendingPathComponent("XDROOT/Clip/A012C002.MXF")
            var d = try! Data(contentsOf: u)
            d[1000] ^= 0xFF
            try! d.write(to: u)
        }
        let r = try copier.run(spec())
        XCTAssertEqual(r.state, .sealed, "\(r.failures)")
        XCTAssertEqual(r.healed, ["XDROOT/Clip/A012C002.MXF"])
        try assertSameContent(card, cloudFolder)
    }

    func testProviderChecksumVerifiesWithoutSealing() throws {
        let r = try CloudCopier(rclone: rclone, journal: nil).run(spec { $0.verification = .provider })
        XCTAssertEqual(r.state, .verified, "\(r.failures)")
        XCTAssertEqual(r.filesVerified, 6)
        XCTAssertEqual(r.verificationHash, "sha256", "the strongest checksum the provider keeps")
        XCTAssertNil(r.mhlGeneration)
        // The RAID's history went along as it was: no generation claims a read-back that did not happen.
        let h = try MHLHistory.load(root: cloudFolder)
        XCTAssertEqual(h.generations.count, 1)
        XCTAssertEqual(h.chainProblems(), [])
    }

    func testAFolderWithoutMHLIsHashedFirst() throws {
        var phases: [CloudPhase] = []
        let r = try CloudCopier(rclone: rclone, journal: nil).run(spec(from: card)) { e in if case .phase(let p) = e { phases.append(p) } }
        XCTAssertEqual(r.state, .sealed, "\(r.failures)")
        XCTAssertTrue(phases.contains(.hashing))
        let h = try MHLHistory.load(root: cloudFolder)
        XCTAssertEqual(h.generations.count, 1)
        let mine = try FileHasher.hash(url: card.appendingPathComponent("XDROOT/Clip/A012C003.MXF"), algorithms: [.xxh128])[.xxh128]
        XCTAssertEqual(h.latestEntries()["XDROOT/Clip/A012C003.MXF"]?.hash(.xxh128), mine)
        XCTAssertTrue(try MHLVerifier.verify(root: cloudFolder).isClean)
    }

    func testAnAlgorithmRcloneLacksIsReadBackByAlphaReplica() throws {
        let raid64 = root.appendingPathComponent("RAID64/A012_SXS")
        XCTAssertTrue(try CopyEngine(journal: nil).run(CopyJobSpec(source: card, destinations: [raid64], options: copyOptions([.xxh64]))).isSealed)
        var o = CloudOptions(copy: copyOptions([.xxh64]))
        o.transfers = 2
        let r = try CloudCopier(rclone: rclone, journal: nil).run(CloudStageSpec(source: raid64, target: target, options: o))
        XCTAssertEqual(r.state, .sealed, "\(r.failures)")
        XCTAssertEqual(r.verificationHash, "xxh64")
        XCTAssertTrue(try MHLVerifier.verify(root: cloudFolder).isClean)
    }

    func testAnInterruptedUploadResumesWithoutSendingAgain() throws {
        let journal = try Journal(url: root.appendingPathComponent("journal.sqlite"))
        let s = spec()
        let first = CloudCopier(rclone: rclone, journal: journal)
        first.hooks.afterUpload = { _ in first.cancel() }
        XCTAssertThrowsError(try first.run(s)) { e in
            guard case CloudError.cancelled = e else { return XCTFail("\(e)") }
        }
        XCTAssertEqual(try journal.stages(kind: "cloud").first?.state, .interrupted)
        XCTAssertEqual(try journal.writtenFiles(job: s.id)[0]?.count, 6)

        let r = try CloudCopier(rclone: rclone, journal: journal).run(s)
        XCTAssertEqual(r.state, .sealed, "\(r.failures)")
        XCTAssertEqual(r.uploadedFiles, 0)
        XCTAssertEqual(try journal.stages(kind: "cloud").first?.state, .finished)
    }

    func testAFileThisStageSentEarlierIsReplacedWhenItChanged() throws {
        let journal = try Journal(url: root.appendingPathComponent("journal.sqlite"))
        let s = spec()
        _ = try CloudCopier(rclone: rclone, journal: journal).run(s)
        // Truncated in the cloud (an upload cut short by a crash on a backend without partial files).
        let u = cloudFolder.appendingPathComponent("XDROOT/Clip/A012C003.MXF")
        try Data(try Data(contentsOf: u).prefix(1000)).write(to: u)
        let r = try CloudCopier(rclone: rclone, journal: journal).run(s)
        XCTAssertEqual(r.state, .sealed, "\(r.failures)")
        XCTAssertEqual(r.uploadedFiles, 1)
        try assertSameContent(card, cloudFolder)
    }

    func testAnAccountThatFailsIsNotAnEmptyFolder() throws {
        // A listing error (here: an account that does not exist) stops the upload; it is never read as "nothing there".
        let s = CloudStageSpec(source: raid, target: CloudTarget(remote: "nosuchaccount", path: "bucket/A012"), options: CloudOptions())
        XCTAssertThrowsError(try CloudCopier(rclone: rclone, journal: nil).run(s)) { e in
            guard case CloudError.remote = e else { return XCTFail("\(e)") }
        }
    }

    func testTargetsThatCannotBeUsed() {
        XCTAssertNotNil(CloudTarget(remote: ":sftp,host=example.com", path: "x").problem)
        XCTAssertNotNil(CloudTarget(remote: "-config", path: "x").problem)
        XCTAssertNotNil(CloudTarget(remote: "s3", path: "bucket/../other").problem)
        XCTAssertNotNil(CloudTarget(remote: "", path: "relative/folder").problem)
        XCTAssertNil(CloudTarget(remote: "wasabi-cobalt", path: "bucket/PEX").problem)
        // An e-mail address is a fine account name (rclone takes + and @); options, inline backends,
        // connection strings and spaces still are not.
        XCTAssertNil(CloudTarget(remote: "info+rushes@example.com", path: "Rushes").problem)
        XCTAssertEqual(CloudTarget.parse("info@example.com:Rushes/PEX")?.remote, "info@example.com")
        for bad in ["@drive", "+drive", "-drive", ".drive", "drive,scope=drive", "my drive", "a:b", "é"] {
            XCTAssertFalse(CloudTarget.isValidRemoteName(bad), bad)
        }
        XCTAssertEqual(CloudTarget(remote: "w", path: "bucket/PEX/").appending("DAY04/A012").rcloneSpec, "w:bucket/PEX/DAY04/A012")
        XCTAssertEqual(CloudTarget(remote: "w", path: "").appending("A012").rcloneSpec, "w:A012")
        XCTAssertEqual(CloudTarget(remote: "", path: "/").appending("A012").rcloneSpec, "/A012")
        let inside = CloudStageSpec(source: card, target: CloudTarget(remote: "", path: card.appendingPathComponent("up").path))
        XCTAssertThrowsError(try CloudCopier(rclone: rclone, journal: nil).run(inside))
    }

    func testCancelledBeforeTheUploadLeavesNothingSealed() throws {
        let copier = CloudCopier(rclone: rclone, journal: nil)
        copier.cancel()
        XCTAssertThrowsError(try copier.run(spec()))
        XCTAssertFalse(fm.fileExists(atPath: cloudFolder.appendingPathComponent("ascmhl").path))
    }
}

final class RcloneLogTests: XCTestCase {
    func testJSONLines() {
        let copied = RcloneLogLine.parse(#"{"time":"2026-12-02T00:25:37+01:00","level":"info","msg":"Copied (new)","size":3,"object":"sub/b.txt","objectType":"*s3.Object"}"#)
        XCTAssertTrue(copied.isCopied)
        XCTAssertEqual(copied.object, "sub/b.txt")
        let stats = RcloneLogLine.parse(#"{"level":"notice","msg":"\nTransferred: …","stats":{"bytes":25967429,"totalBytes":45000005,"speed":1234.5,"transferring":[{"bytes":20967424,"name":"big.mov","size":40000000,"speed":34928802.5}]}}"#)
        XCTAssertEqual(stats.stats?.bytes, 25967429)
        XCTAssertEqual(stats.stats?.totalBytes, 45000005)
        XCTAssertEqual(stats.stats?.transferring.first?.name, "big.mov")
        let err = RcloneLogLine.parse(#"{"level":"error","msg":"Failed to copy: 403 Forbidden","object":"A.MOV"}"#)
        XCTAssertEqual(err.level, .error)
        XCTAssertFalse(err.isCopied)
    }

    func testPlainLines() {
        let l = RcloneLogLine.parse("2026/12/02 00:30:33 CRITICAL: Failed to load config file \"x\": unable to decrypt configuration")
        XCTAssertEqual(l.level, .critical)
        XCTAssertEqual(RcloneLogLine.parse("Usage:").level, .raw)
    }

    func testHashsumOutput() {
        let out = HashsumOutput.parse("f315cf28721b915813bdd88362210bb0  a.mov\nF4D0497CF9394CAAB34D1A3AB2BECE70  we ird/-c  d.txt\n  sub/empty.txt\nUNSUPPORTED  x.bin\n")
        XCTAssertEqual(out["a.mov"], "f315cf28721b915813bdd88362210bb0")
        XCTAssertEqual(out["we ird/-c  d.txt"], "f4d0497cf9394caab34d1a3ab2bece70")
        XCTAssertNil(out["x.bin"])
        XCTAssertEqual(out.count, 2)
    }

    func testOldStageSpecsDecode() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","source":"file:///Volumes/RAID/A012/","target":{"remote":"w","path":"b/A012"},"options":{"transfers":8}}"#
        let s = try JSONDecoder().decode(CloudStageSpec.self, from: Data(json.utf8))
        XCTAssertEqual(s.options.transfers, 8)
        XCTAssertEqual(s.options.verification, .readBack)
        XCTAssertEqual(s.options.algorithms, [.xxh128])
    }
}
