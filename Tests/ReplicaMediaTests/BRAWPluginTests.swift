import XCTest
@testable import ReplicaMedia

/// RAW tools › Build the plugin. Temporary folders only; the real build runs when the Blackmagic RAW
/// SDK and Apple's compiler are on this Mac, and is skipped otherwise.
final class BRAWPluginTests: XCTestCase {
    var tmp: URL!
    var plugins: URL { tmp.appendingPathComponent("Plugins", isDirectory: true) }
    /// Plugins/braw in this repository (tests only; the app carries its own copy in Resources).
    let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Plugins/braw", isDirectory: true)

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("braw-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: plugins, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    func message(_ block: () throws -> Any) -> String {
        do { _ = try block(); return "" } catch { return "\(error)" }
    }

    /// Headers, dispatch source and framework folder, nothing real.
    func fakeSDK() throws -> URL {
        let sdk = tmp.appendingPathComponent("Blackmagic RAW SDK/Mac", isDirectory: true)
        try FileManager.default.createDirectory(at: sdk.appendingPathComponent("Include"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: BRAWPlugin.framework(in: sdk), withIntermediateDirectories: true)
        for f in ["Include/BlackmagicRawAPI.h", "Include/BlackmagicRawAPIDispatch.cpp"] { try Data().write(to: sdk.appendingPathComponent(f)) }
        return sdk
    }

    func testCompilerMessagesAreActionable() {
        XCTAssertTrue(BRAWPlugin.compilerProblem("You have not agreed to the Xcode license agreements.").contains("Open Xcode once"))
        XCTAssertTrue(BRAWPlugin.compilerProblem("xcrun: error: invalid active developer path").contains("command line tools"))
        let e = BRAWPlugin.compilerProblem("main.mm:174:22: error: variable type 'Callback' is an abstract class\n  174 | Callback cb;\n1 error generated.")
        XCTAssertTrue(e.hasPrefix("variable type 'Callback' is an abstract class"), e)
        XCTAssertTrue(e.contains("SDK may be newer"), e)
        // Paul, 2026-12-09: a stale C++ folder in the command line tools hides the SDK's.
        let stale = "BlackmagicRawAPIDispatch.cpp:3:10: fatal error: 'atomic' file not found\n    3 | #include <atomic>\n1 error generated."
        XCTAssertTrue(BRAWPlugin.missesStandardHeader(stale))
        XCTAssertTrue(BRAWPlugin.compilerProblem(stale).contains("command line tools are incomplete"))
        XCTAssertFalse(BRAWPlugin.missesStandardHeader("main.mm:1:10: fatal error: 'BlackmagicRawAPI.h' file not found"))
        XCTAssertFalse(BRAWPlugin.missesStandardHeader("main.mm:1:10: fatal error: 'CoreFoundation/CoreFoundation.h' file not found"))
        // This Mac's SDK has the real headers (Xcode or healthy command line tools).
        XCTAssertNotNil(BRAWPlugin.standardLibraryHeaders())
    }

    func testNoSDKNoBuild() {
        let why = message { try BRAWPlugin.build(source: self.source, sdk: self.tmp.appendingPathComponent("none/Mac"), pluginFolder: self.plugins) }
        XCTAssertTrue(why.contains("is not installed"), why)
    }

    func testRefusesAFrameworkNotSignedByBlackmagic() throws {
        let sdk = try fakeSDK()
        XCTAssertTrue(BRAWPlugin.sdkInstalled(sdk))
        let other = MediaTools.Signature(valid: true, developerID: true, teamID: "AAAAAAAAAA", signer: "Developer ID Application: Someone Else (AAAAAAAAAA)")
        let why = message { try BRAWPlugin.build(source: self.source, sdk: sdk, pluginFolder: self.plugins, checkFramework: { _ in other }) }
        XCTAssertTrue(why.contains("not signed by Blackmagic Design (Someone Else)"), why)
        XCTAssertTrue(ExternalPlugin.scan(plugins).plugins.isEmpty)
    }

    /// The real thing: compile against the installed SDK, install, then read Blackmagic's sample clip
    /// through the same provider the app uses.
    func testBuildsAgainstTheInstalledSDK() throws {
        guard BRAWPlugin.sdkInstalled() else { throw XCTSkip("Blackmagic RAW SDK not installed") }
        guard BRAWPlugin.compilerAvailable() else { throw XCTSkip("Apple's command line tools not installed") }
        let done = try BRAWPlugin.build(source: source, pluginFolder: plugins)
        XCTAssertEqual(done.kind, .plugin(id: "braw"))
        XCTAssertNotNil(done.version)
        let plugin = try XCTUnwrap(ExternalPlugin.scan(plugins).plugins.first { $0.id == "braw" })
        XCTAssertTrue(FileManager.default.fileExists(atPath: BRAWPlugin.framework(in: plugin.executable.deletingLastPathComponent()).path))
        let sample = BRAWPlugin.sample()
        guard FileManager.default.fileExists(atPath: sample.path) else { return }
        let info = try XCTUnwrap(plugin.probe(sample))
        XCTAssertEqual(info.width, 4608)
        XCTAssertEqual(info.height, 2592)
        XCTAssertEqual(info.codec, "Blackmagic RAW 3:1")
        XCTAssertEqual(info.camera["iso"], "800")
        XCTAssertEqual(info.camera["wb"], "6870")
        XCTAssertEqual(info.camera["shutter"], "180°")
        XCTAssertEqual(info.camera["sensorFps"], "24")
        let still = try XCTUnwrap(plugin.still(sample, at: 0, info: info, maxEdge: 320))
        XCTAssertEqual(Array(still.prefix(2)), [0xFF, 0xD8], "a JPEG")
    }
}
