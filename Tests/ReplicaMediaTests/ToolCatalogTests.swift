import XCTest
@testable import ReplicaMedia

final class ToolCatalogTests: XCTestCase {
    func testVersionsCompareByNumber() {
        XCTAssertEqual(ToolCatalog.compare("5.3.0.03130", "5.3.0"), .orderedSame)
        XCTAssertEqual(ToolCatalog.compare("1.10", "1.9"), .orderedDescending)
        XCTAssertEqual(ToolCatalog.compare("1.1.0", "1.1.1"), .orderedAscending)
        XCTAssertEqual(ToolCatalog.compare("6.0", "5.3.0"), .orderedDescending)
        XCTAssertEqual(ToolCatalog.compare("1.1.1 (build 4)", "1.1.1"), .orderedSame)
    }

    func testStatusAndLimit() {
        let c = ToolCatalog(updated: "2026-12-17", entries: [
            .init(tool: "a", latest: "1.1.1", downloadPage: "https://example.com/a", checked: "2026-12-17"),
            .init(tool: "s", latest: nil, downloadPage: "https://example.com/s", limit: "too old for X", limitUpTo: "5.3.0", checked: "2026-12-17"),
        ])
        XCTAssertEqual(c.status(of: "a", installed: "1.1.0"), .updateAvailable(latest: "1.1.1"))
        XCTAssertEqual(c.status(of: "a", installed: "1.1.1"), .upToDate)
        XCTAssertEqual(c.status(of: "a", installed: "1.2"), .newerThanCatalogue)
        XCTAssertEqual(c.status(of: "a", installed: nil), .notTracked)
        XCTAssertEqual(c.status(of: "s", installed: "5.3.0"), .notTracked)
        XCTAssertEqual(c.limit(of: "s", installed: "5.3.0.03130"), "too old for X")
        XCTAssertEqual(c.limit(of: "s", installed: "5.2"), "too old for X")
        XCTAssertNil(c.limit(of: "s", installed: "5.4"))
        XCTAssertNil(c.limit(of: "a", installed: "1.0"))
    }

    /// A local tools.json wins; one that cannot be read leaves the built-in table.
    func testLocalFileWins() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appendingPathComponent("tools.json")
        XCTAssertEqual(ToolCatalog.current(overrideURL: f).updated, ToolCatalog.builtIn.updated)
        try JSONEncoder().encode(ToolCatalog(updated: "2027-01-01", entries: [.init(tool: "rawviewer", latest: "6.0", downloadPage: "https://example.com", checked: "2027-01-01")])).write(to: f)
        XCTAssertEqual(ToolCatalog.current(overrideURL: f).status(of: "rawviewer", installed: "5.3.0.03130"), .updateAvailable(latest: "6.0"))
        try Data("{".utf8).write(to: f)
        XCTAssertEqual(ToolCatalog.current(overrideURL: f).updated, ToolCatalog.builtIn.updated)
        XCTAssertNotNil(ToolCatalog.builtIn.limit(of: "rawviewer", installed: "5.3.0.03130"))
        XCTAssertNotNil(ToolCatalog.builtIn.entry("art-cmd"))
        XCTAssertEqual(ToolCatalog.builtIn.status(of: "rawviewer", installed: "5.3.0.03130"), .updateAvailable(latest: "6.0"))
        XCTAssertEqual(ToolCatalog.builtIn.entry("rawviewer")?.downloadPage, "https://www.sony.co.uk/electronics/support/software/00408235")
    }
}
