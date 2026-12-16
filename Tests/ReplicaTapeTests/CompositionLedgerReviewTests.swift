import XCTest
import Foundation
@testable import ReplicaTape
@testable import ReplicaCockpit

// The composition ledger (bridge v1), after the review of 2026-12-08: no second report once
// accepted, a refusal for good kept and not retried, records read with defaults, a failed save said
// at once. SPEC § 3.8, docs/bridge.md § 12.

final class CompositionLedgerReviewTests: ReviewCase {
    typealias Outcome = CockpitBridge.Archived.JobOutcome
    let comp = CockpitBridge.Composition(id: "41", name: "Composition #41", author: nil, created: nil, generation: 8, tape: nil,
                                         items: [.init(name: "PEX", path: "/RAID/PEX", bytes: 10, pathOnTape: nil)])
    let items = [CompositionLedger.Item(id: "/RAID/PEX\u{1}PEX", name: "PEX")]
    var url: URL { root.appendingPathComponent("cockpit-compositions.json") }

    /// Finding 9a (F). Used again after the planner accepted its report (the list on screen still
    /// shows it, or after a restart): no second report.
    func testF_AnAcceptedReportIsNotSentTwice() {
        let l = CompositionLedger(url: url)
        l.begin(comp, items: items)
        l.jobEnded("41", Outcome(tapes: ["A"], sealed: [[items[0].id]], items: [items[0].id], duplicate: false))
        XCTAssertNotNil(l.reportIfDue("41", active: 0, listed: []))
        l.sent("41")
        let again = CompositionLedger(url: url)
        again.begin(comp, items: items)
        XCTAssertEqual(again.track("41")?.reported, true)
        XCTAssertNil(again.reportIfDue("41", active: 0, listed: []))
        XCTAssertTrue(again.pending.isEmpty)
        l.begin(comp, items: items)
        XCTAssertNil(l.reportIfDue("41", active: 0, listed: []), "the same ledger too")
    }

    /// Finding 9b. A refusal for good (4xx but 408/429) stops the retries and stays visible.
    func testAPermanentRefusalIsKeptAndNotRetried() {
        XCTAssertTrue(CockpitBridge.Refusal(code: 409, message: "closed").isPermanent)
        XCTAssertTrue(CockpitBridge.Refusal(code: 404, message: "").isPermanent)
        XCTAssertFalse(CockpitBridge.Refusal(code: 429, message: "").isPermanent)
        XCTAssertFalse(CockpitBridge.Refusal(code: 408, message: "").isPermanent)
        XCTAssertFalse(CockpitBridge.Refusal(code: 503, message: "").isPermanent)
        let said = ReviewBox<[String]>([])
        let l = CompositionLedger(url: url)
        l.onProblem = { w in said.mutate { $0.append(w) } }
        l.begin(comp, items: items)
        l.jobEnded("41", Outcome(tapes: ["A"], sealed: [[items[0].id]], items: [items[0].id], duplicate: false))
        let now = Date()
        XCTAssertNotNil(l.reportIfDue("41", active: 0, listed: [], now: now))
        l.failed("41", "composition 41 is closed", permanent: true, now: now)
        XCTAssertTrue(l.due(now: now.addingTimeInterval(1e7)).isEmpty, "never sent again")
        XCTAssertEqual(l.refused.map(\.id), ["41"])
        XCTAssertTrue(l.toSend.isEmpty)
        XCTAssertTrue(said.value.first?.contains("refused by the planner: composition 41 is closed") == true, "\(said.value)")
        let after = CompositionLedger(url: url)
        XCTAssertEqual(after.refused.first?.refused, "composition 41 is closed", "after a restart too")
    }

    /// Finding 9c. A record without a key today's build writes (a field added later) still reads;
    /// one record that cannot be read is left out, the file copied aside first, the rest kept.
    func testRecordsDecodeWithDefaults() throws {
        let l = CompositionLedger(url: url)
        l.begin(comp, items: items)
        l.jobEnded("41", Outcome(tapes: ["A"], sealed: [[items[0].id]], items: [items[0].id], duplicate: false))
        XCTAssertNotNil(l.reportIfDue("41", active: 0, listed: []))
        // Keys a later build may add are, to today's file, keys an earlier one lacked: drop some.
        var obj = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        var pend = obj["pending"] as! [[String: Any]]
        pend[0]["attempts"] = nil; pend[0]["nextTry"] = nil
        obj["pending"] = pend
        var tr = obj["tracks"] as! [String: [String: Any]]
        tr["41"]!["reported"] = nil
        var outs = tr["41"]!["outcomes"] as! [[String: Any]]
        outs[0]["duplicate"] = nil
        tr["41"]!["outcomes"] = outs
        obj["tracks"] = tr
        try JSONSerialization.data(withJSONObject: obj).write(to: url)
        let o = CompositionLedger(url: url)
        XCTAssertNil(o.problem)
        XCTAssertEqual(o.pending.map(\.id), ["41"])
        XCTAssertEqual(o.track("41")?.archived, [items[0].id])
        // A track that cannot be read (no composition): left out, the file copied aside.
        obj = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        var tracks = obj["tracks"] as! [String: Any]
        tracks["42"] = ["items": []]
        obj["tracks"] = tracks
        try JSONSerialization.data(withJSONObject: obj).write(to: url)
        let p = CompositionLedger(url: url)
        XCTAssertNotNil(p.track("41"))
        XCTAssertNil(p.track("42"))
        XCTAssertTrue(p.problem?.contains("1 record") == true, p.problem ?? "-")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.contains("partly-unreadable") }.count, 1)
    }

    /// Finding 9d. A save that fails is said when it happens.
    func testAFailedSaveIsSaidAtOnce() throws {
        let dir = root.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let said = ReviewBox<[String]>([])
        let l = CompositionLedger(url: dir.appendingPathComponent("cockpit-compositions.json"))
        l.onProblem = { w in said.mutate { $0.append(w) } }
        chmod(dir.path, 0o555)
        defer { chmod(dir.path, 0o755) }
        l.begin(comp, items: items)
        XCTAssertEqual(said.value.count, 1)
        XCTAssertTrue(said.value.first?.contains("could not be saved") == true, "\(said.value)")
    }
}
