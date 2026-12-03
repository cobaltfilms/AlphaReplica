import XCTest
@testable import ReplicaCloud

/// What the account form hands rclone, and what AlphaReplica answers by itself while rclone sets an
/// account up (no rclone needed).
final class CloudServicesTests: XCTestCase {
    let drive = CloudService.named("drive")!

    func testGoogleDriveAddressesAndIDs() {
        let folder = "1AbcDEFghiJKLmnoPQRstuVWxyz012345"                  // 33 characters, starts with 1
        let shared = "0AAbCdEfGhIjKlMnUk9"                                // 19 characters, starts with 0A
        XCTAssertEqual(GoogleDriveLocation.parse(folder), .folder(folder))
        XCTAssertEqual(GoogleDriveLocation.parse("  \(folder)\n"), .folder(folder))
        XCTAssertEqual(GoogleDriveLocation.parse("https://drive.google.com/drive/folders/\(folder)?usp=sharing"), .folder(folder))
        XCTAssertEqual(GoogleDriveLocation.parse("https://drive.google.com/drive/u/1/folders/\(folder)"), .folder(folder))
        XCTAssertEqual(GoogleDriveLocation.parse("drive.google.com/drive/folders/\(folder)"), .folder(folder))
        XCTAssertEqual(GoogleDriveLocation.parse("https://drive.google.com/open?id=\(folder)"), .folder(folder))
        XCTAssertEqual(GoogleDriveLocation.parse("https://drive.google.com/drive/folders/\(shared)"), .sharedDrive(shared))
        XCTAssertEqual(GoogleDriveLocation.parse(shared), .sharedDrive(shared))
        XCTAssertEqual(GoogleDriveLocation.parse("https://drive.google.com/drive/my-drive"), .myDrive)
        XCTAssertEqual(GoogleDriveLocation.parse("0BxYz1234567890abcdefghijklm"), .folder("0BxYz1234567890abcdefghijklm"), "an old folder ID")
        for bad in ["short", "https://example.com/drive/folders/\(folder)", "https://drive.google.com/file/d/\(folder)/view",
                    "a b c d e f g h i j k", "id;rm -rf /", String(repeating: "x", count: 101)] {
            XCTAssertNil(GoogleDriveLocation.parse(bad), bad)
        }
    }

    func testTheFolderFieldBecomesRootFolderOrSharedDrive() {
        let base = ["client_id": "123-abc.apps.googleusercontent.com", "client_secret": "s3cr3t"]
        XCTAssertEqual(drive.parameters(base), ["scope": "drive", "client_id": "123-abc.apps.googleusercontent.com", "client_secret": "s3cr3t"])
        var v = base
        v["root_folder_id"] = "https://drive.google.com/drive/folders/1AbcDEFghiJKLmnoPQRstuVWxyz012345?usp=sharing"
        XCTAssertEqual(drive.parameters(v)["root_folder_id"], "1AbcDEFghiJKLmnoPQRstuVWxyz012345")
        XCTAssertNil(drive.parameters(v)["team_drive"])
        v["root_folder_id"] = "0AAbCdEfGhIjKlMnUk9"
        XCTAssertEqual(drive.parameters(v)["team_drive"], "0AAbCdEfGhIjKlMnUk9")
        XCTAssertNil(drive.parameters(v)["root_folder_id"])
        // The "choose after signing in" switch is AlphaReplica's own: rclone never sees it.
        v = base
        v["pick_shared_drive"] = "true"
        XCTAssertNil(drive.parameters(v)["pick_shared_drive"])
        XCTAssertFalse(drive.missing(base).contains { $0.key == "pick_shared_drive" })
    }

    func testFolderFieldProblems() {
        let base = ["client_id": "x", "client_secret": "y"]
        XCTAssertNil(drive.problem(base, flags: [:]))
        XCTAssertNil(drive.problem(base, flags: ["pick_shared_drive": true]))
        XCTAssertNotNil(drive.problem(base.merging(["root_folder_id": "not an id"]) { $1 }, flags: [:]))
        XCTAssertNotNil(drive.problem(base.merging(["root_folder_id": "1AbcDEFghiJKLmnoPQRstuVWxyz012345"]) { $1 }, flags: ["pick_shared_drive": true]),
                        "a folder and a shared drive to choose: one or the other")
        XCTAssertNil(CloudService.named("sftp")!.problem(["host": "h"], flags: [:]))
    }

    func testNextcloudAddressesBecomeTheOneRcloneNeeds() {
        let dav = "https://cloud.example.com/remote.php/dav/files/rushes/"
        for given in ["https://cloud.example.com", "cloud.example.com", "https://cloud.example.com/",
                      "https://cloud.example.com/remote.php/webdav", "https://cloud.example.com/remote.php/webdav/",
                      "https://cloud.example.com/remote.php/dav", "https://cloud.example.com/remote.php/dav/files/rushes",
                      "https://cloud.example.com/remote.php/dav/files/rushes/", "https://cloud.example.com/index.php/apps/files/?dir=/&fileid=2",
                      "https://cloud.example.com/apps/files/", "  https://cloud.example.com/remote.php/webdav/ \n"] {
            XCTAssertEqual(CloudService.nextcloudDAV(given, user: "rushes"), dav, given)
        }
        XCTAssertEqual(CloudService.nextcloudDAV("https://example.com/nextcloud/remote.php/webdav/", user: "rushes"),
                       "https://example.com/nextcloud/remote.php/dav/files/rushes/", "installed in a sub-folder")
        XCTAssertEqual(CloudService.nextcloudDAV("https://cloud.example.com/remote.php/webdav/Rushes/PEX", user: "rushes"),
                       "https://cloud.example.com/remote.php/dav/files/rushes/Rushes/PEX/", "a folder in the old address stays")
        XCTAssertEqual(CloudService.nextcloudDAV("https://cloud.example.com", user: "first last@example.com"),
                       "https://cloud.example.com/remote.php/dav/files/first%20last@example.com/")
        XCTAssertEqual(CloudService.nextcloudDAV("http://192.0.2.10:8080", user: "dit"), "http://192.0.2.10:8080/remote.php/dav/files/dit/")
        XCTAssertNil(CloudService.nextcloudDAV("ftp://cloud.example.com", user: "rushes"))
        XCTAssertNil(CloudService.nextcloudDAV("https://cloud.example.com/remote.php/caldav/", user: "rushes"))
        XCTAssertNil(CloudService.nextcloudDAV("https://cloud.example.com", user: ""))

        let nc = CloudService.named("nextcloud")!
        let v = ["url": "https://cloud.example.com/remote.php/webdav/", "user": "rushes", "pass": "app-password"]
        XCTAssertEqual(nc.parameters(v)["url"], dav)
        XCTAssertNil(nc.problem(v, flags: [:]))
        XCTAssertNotNil(nc.problem(["url": "ftp://cloud.example.com", "user": "rushes"], flags: [:]))
    }

    func question(_ name: String, help: String, type: String = "bool", examples: [(String, String)] = [("true", "Yes"), ("false", "No")],
                  exclusive: Bool = true) -> RemoteQuestion {
        RemoteQuestion(remote: "drive-test", state: "*state", option: RcloneOption(json: [
            "Name": name, "Help": help, "Type": type, "Exclusive": exclusive,
            "Examples": examples.map { ["Value": $0.0, "Help": $0.1] }]))
    }

    func testTheSharedDriveQuestionIsAnsweredFromTheForm() {
        let q = question("config_change_team_drive", help: "Change current Shared Drive (Team Drive) ID \"0AAbCdEfGhIjKlMnUk9\"?")
        XCTAssertEqual(drive.automaticAnswer(to: q, flags: [:]), "false", "My Drive, a folder, or the shared drive already given")
        XCTAssertEqual(drive.automaticAnswer(to: q, flags: ["pick_shared_drive": true]), "true", "then rclone lists the shared drives")
        let signIn = question("config_is_local", help: "Use web browser to automatically authenticate rclone with remote?")
        XCTAssertEqual(drive.automaticAnswer(to: signIn, flags: [:]), "true")
        XCTAssertEqual(CloudService.named("dropbox")!.automaticAnswer(to: signIn, flags: [:]), "true")
        let which = question("config_team_drive", help: "Shared Drive", type: "string", examples: [("0AAbCdEfGhIjKlMnUk9", "Productions")])
        XCTAssertNil(drive.automaticAnswer(to: which, flags: ["pick_shared_drive": true]), "which shared drive: the operator's choice")
        XCTAssertNil(CloudService.named("onedrive")!.automaticAnswer(to: q, flags: [:]), "only Google Drive's question")
    }

    func testQuestionsInPlainWords() {
        let yesNo = question("config_change_team_drive", help: "Configure this as a Shared Drive (Team Drive)?")
        XCTAssertEqual(yesNo.title, "Use a shared drive?")
        XCTAssertTrue(yesNo.detail.hasSuffix("Configure this as a Shared Drive (Team Drive)?"), "rclone's words stay, under the plain ones")
        XCTAssertTrue(yesNo.isYesNo)
        XCTAssertEqual(yesNo.choices.map(\.label), ["Yes", "No"])
        XCTAssertEqual(yesNo.choices.map(\.value), ["true", "false"])

        let which = question("config_team_drive", help: "Shared Drive", type: "string",
                             examples: [("0AAbCdEfGhIjKlMnUk9", "Productions"), ("0ABcDeFgHiJkLmNoUk9", "Rushes 2026")])
        XCTAssertEqual(which.title, "Which shared drive?")
        XCTAssertEqual(which.choices.map(\.label), ["Productions", "Rushes 2026"])
        XCTAssertEqual(which.choices.map(\.detail), ["0AAbCdEfGhIjKlMnUk9", "0ABcDeFgHiJkLmNoUk9"])

        let unknown = question("config_something_new", help: "Pick a region", type: "string", examples: [("eu", ""), ("us", "")], exclusive: false)
        XCTAssertEqual(unknown.title, "Pick a region", "an unknown question keeps rclone's text")
        XCTAssertEqual(unknown.detail, "")
        XCTAssertEqual(unknown.choices, [], "not exclusive: typed, with suggestions")
    }
}
