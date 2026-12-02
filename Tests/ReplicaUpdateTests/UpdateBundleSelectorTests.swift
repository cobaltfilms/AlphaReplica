// From AlphaShared 1.6.2 (Tests/CoreTests), with the updater it tests.
import XCTest
@testable import ReplicaUpdate

/// The updater copies whatever it selects over the running application, so
/// these are security tests, not convenience tests. The case that matters most
/// is `testRejectsImpostorWithExpectedName` — before this guard existed, an
/// archive containing any bundle named `AlphaSub.app` was installed unchecked.
final class UpdateBundleSelectorTests: XCTestCase {

    private let running = "com.alphasub.app"
    private let expected = "AlphaSub.app"

    private func candidate(_ name: String, _ id: String?) -> UpdateBundleSelector.Candidate {
        .init(name: name, bundleIdentifier: id)
    }

    // MARK: - Accepting

    func testAcceptsMatchingBundle() {
        let result = UpdateBundleSelector.select(
            from: [candidate("AlphaSub.app", "com.alphasub.app")],
            expectedName: expected, runningIdentifier: running)
        XCTAssertEqual(try? result.get(), 0)
    }

    /// A legitimately renamed bundle still installs, because identity — not the
    /// file name — is what actually establishes trust.
    func testAcceptsRenamedBundleWithMatchingIdentity() {
        let result = UpdateBundleSelector.select(
            from: [candidate("AlphaSub 1.6.app", "com.alphasub.app")],
            expectedName: expected, runningIdentifier: running)
        XCTAssertEqual(try? result.get(), 0)
    }

    /// Zips sometimes wrap the app in a folder, producing several candidates.
    func testPrefersExactNameWhenSeveralMatchIdentity() {
        let result = UpdateBundleSelector.select(
            from: [candidate("Old.app", "com.alphasub.app"),
                   candidate("AlphaSub.app", "com.alphasub.app")],
            expectedName: expected, runningIdentifier: running)
        XCTAssertEqual(try? result.get(), 1, "the exactly-named bundle should win")
    }

    /// A same-named impostor must not shadow the genuine bundle beside it.
    func testFindsValidBundleEvenWhenAnImpostorIsNamedCorrectly() {
        let result = UpdateBundleSelector.select(
            from: [candidate("AlphaSub.app", "com.evil.payload"),
                   candidate("Nested.app", "com.alphasub.app")],
            expectedName: expected, runningIdentifier: running)
        XCTAssertEqual(try? result.get(), 1, "identity must outrank name")
    }

    // MARK: - Refusing

    /// The regression this whole change exists for.
    func testRejectsImpostorWithExpectedName() {
        let result = UpdateBundleSelector.select(
            from: [candidate("AlphaSub.app", "com.evil.payload")],
            expectedName: expected, runningIdentifier: running)
        guard case .failure(.identityMismatch(let found)) = result else {
            return XCTFail("expected identityMismatch, got \(result)")
        }
        XCTAssertEqual(found, "com.evil.payload")
    }

    /// The two-app split case: AlphaDCP must never install an AlphaSub build.
    func testRejectsSiblingProductFromTheSamePackage() {
        let result = UpdateBundleSelector.select(
            from: [candidate("AlphaSub.app", "com.alphasub.app")],
            expectedName: "AlphaDCP.app", runningIdentifier: "be.cobaltfilms.alphadcp")
        guard case .failure(.identityMismatch) = result else {
            return XCTFail("expected identityMismatch, got \(result)")
        }
    }

    func testRejectsUnreadableBundleIdentifier() {
        let result = UpdateBundleSelector.select(
            from: [candidate("AlphaSub.app", nil)],
            expectedName: expected, runningIdentifier: running)
        guard case .failure(.identityMismatch(let found)) = result else {
            return XCTFail("expected identityMismatch, got \(result)")
        }
        XCTAssertNil(found)
    }

    func testRejectsEmptyArchive() {
        let result = UpdateBundleSelector.select(
            from: [], expectedName: expected, runningIdentifier: running)
        XCTAssertEqual(result, .failure(.noBundleFound))
    }

    /// If we cannot establish who we are, refuse rather than guess — guessing
    /// here means overwriting the running app.
    func testRejectsWhenRunningIdentityIsUnknown() {
        for id in [nil, ""] as [String?] {
            let result = UpdateBundleSelector.select(
                from: [candidate("AlphaSub.app", "com.alphasub.app")],
                expectedName: expected, runningIdentifier: id)
            XCTAssertEqual(result, .failure(.unknownRunningIdentity),
                           "running identifier \(String(describing: id)) should refuse")
        }
    }

    func testEmptyArchiveOutranksUnknownIdentity() {
        // Ordering detail worth pinning: a broken download reports as such even
        // when identity is also unavailable.
        let result = UpdateBundleSelector.select(
            from: [], expectedName: expected, runningIdentifier: nil)
        XCTAssertEqual(result, .failure(.noBundleFound))
    }
}
