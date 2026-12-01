import XCTest
@testable import ReplicaEngine

final class VolumeSpaceTests: XCTestCase {
    func testLocalVolumeAndMissingSubfolder() throws {
        let tmp = FileManager.default.temporaryDirectory
        let s = try XCTUnwrap(VolumeSpace.query(tmp))
        XCTAssertGreaterThan(s.free, 0)
        XCTAssertGreaterThanOrEqual(s.total, s.free)
        // A destination folder that does not exist yet is measured on its volume.
        let deep = try XCTUnwrap(VolumeSpace.query(tmp.appendingPathComponent("not/yet/created")))
        XCTAssertEqual(deep.total, s.total)
    }

    /// The bug seen on a 293 TB SMB share: "important usage" capacity reads 0.
    /// Runs only when ALPHAREPLICA_SMB_VOLUME points at a mounted share.
    func testSMBShareReportsRealFreeSpace() throws {
        guard let p = ProcessInfo.processInfo.environment["ALPHAREPLICA_SMB_VOLUME"] else { throw XCTSkip("set ALPHAREPLICA_SMB_VOLUME=/Volumes/<share>") }
        let s = try XCTUnwrap(VolumeSpace.query(URL(fileURLWithPath: p)))
        XCTAssertGreaterThan(s.free, 0)
    }
}

final class VolumeSpaceWalkTests: XCTestCase {
    /// A destination path with ".." in it used to loop forever looking for an existing folder.
    func testDotDotPathTerminates() {
        let tmp = FileManager.default.temporaryDirectory
        XCTAssertNotNil(VolumeSpace.query(tmp.appendingPathComponent("nope-\(UUID())/../../x/../..")))
        XCTAssertNotNil(VolumeSpace.query(URL(fileURLWithPath: "relative/../../..")))
    }
}
