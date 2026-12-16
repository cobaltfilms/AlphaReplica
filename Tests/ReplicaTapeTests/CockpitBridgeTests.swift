import XCTest
@testable import ReplicaTape
@testable import ReplicaCockpit

final class CockpitBridgeDecodingTests: XCTestCase {
    private func list(created: String) -> Data {
        Data("""
        {"compositions":[{"id":"c1","name":"Copy 12","created":"\(created)",
          "items":[{"name":"FilmA","path":"/Volumes/NAS/FilmA","bytes":10,"pathOnTape":"FilmA"}]}]}
        """.utf8)
    }

    func testDecodesWholeSecondDates() throws {
        let c = try CockpitBridge.decodeCompositions(list(created: "2026-11-30T16:20:00Z"))
        XCTAssertEqual(c.first?.created, Date(timeIntervalSince1970: 1_796_055_600))
    }

    /// JavaScript's toISOString() adds milliseconds; the whole list used to be refused.
    func testDecodesFractionalSeconds() throws {
        let c = try CockpitBridge.decodeCompositions(list(created: "2026-11-30T16:20:00.123Z"))
        let created = try XCTUnwrap(c.first?.created)
        XCTAssertEqual(created.timeIntervalSince1970, 1_796_055_600.123, accuracy: 0.001)
    }

    func testRefusesSomethingThatIsNotADate() {
        XCTAssertThrowsError(try CockpitBridge.decodeCompositions(list(created: "yesterday")))
    }
}
