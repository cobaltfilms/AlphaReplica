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
        XCTAssertNil(CloudService.named("sftp")!.problem(["host": "h", "pass": "p"], flags: [:]))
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

    // MARK: Services as rclone needs them

    func testEveryS3ServiceNeverCreatesBuckets() {
        for s in CloudService.all where s.type == "s3" {
            XCTAssertEqual(s.parameters([:])["no_check_bucket"], "true", s.id)
            XCTAssertTrue(s.usesBuckets, s.id)
        }
        XCTAssertEqual(CloudService.named("azure")!.parameters([:])["no_check_container"], "true")
    }

    func testRegionPickersSetTheMatchingEndpoint() {
        let scw = CloudService.named("scaleway")!
        for (region, endpoint, _) in CloudService.scalewayRegions {
            XCTAssertEqual(endpoint, "s3.\(region).scw.cloud")
            let p = scw.parameters(["scaleway_region": region])
            XCTAssertEqual(p["region"], region)
            XCTAssertEqual(p["endpoint"], endpoint)
            XCTAssertNil(p["scaleway_region"], "the picker itself is AlphaReplica's")
        }
        let ovh = CloudService.named("ovh")!
        for (region, endpoint, _) in CloudService.ovhRegions {
            XCTAssertTrue(endpoint == "s3.\(region).io.cloud.ovh.net" || endpoint == "s3.\(region).io.cloud.ovh.us", endpoint)
            XCTAssertEqual(ovh.parameters(["ovh_region": region])["endpoint"], endpoint)
            XCTAssertEqual(ovh.parameters(["ovh_region": region])["region"], region)
        }
        let wasabi = CloudService.named("wasabi")!
        for (host, _) in CloudService.wasabiEndpoints {
            XCTAssertNotNil(host.range(of: #"^s3(\.[a-z0-9-]+)?\.wasabisys\.com$"#, options: .regularExpression), host)
            let p = wasabi.parameters(["wasabi_region": host])
            XCTAssertEqual(p["endpoint"], host)
            XCTAssertNil(p["region"], "Wasabi: blank region with a regional endpoint")
        }
        XCTAssertEqual(Set(CloudService.wasabiEndpoints.map(\.host)).count, CloudService.wasabiEndpoints.count)

        // No region picked: Create waits. "Other…": the typed region and endpoint are used instead.
        XCTAssertEqual(scw.missing(["access_key_id": "k", "secret_access_key": "s"]).map(\.key), ["scaleway_region"])
        let other = ["access_key_id": "k", "secret_access_key": "s", "scaleway_region": CloudService.otherChoice,
                     "region": "xx-new", "endpoint": "s3.xx-new.scw.cloud"]
        XCTAssertEqual(scw.missing(other), [])
        XCTAssertEqual(scw.parameters(other)["region"], "xx-new")
        XCTAssertEqual(scw.parameters(other)["endpoint"], "s3.xx-new.scw.cloud")
        XCTAssertEqual(scw.missing(["access_key_id": "k", "secret_access_key": "s", "scaleway_region": CloudService.otherChoice]).map(\.key),
                       ["region", "endpoint"])
        // A region from the list: the "Other…" fields are hidden, never handed over.
        var listed = other; listed["scaleway_region"] = "fr-par"
        XCTAssertEqual(scw.parameters(listed)["endpoint"], "s3.fr-par.scw.cloud")
        XCTAssertFalse(scw.visibleFields(listed).contains { $0.key == "endpoint" })
    }

    func testCloudflareR2AddressFromTheAccountID() {
        let id = "0123456789abcdef0123456789abcdef"
        XCTAssertEqual(CloudService.r2Endpoint(id, jurisdiction: ""), "https://\(id).r2.cloudflarestorage.com")
        XCTAssertEqual(CloudService.r2Endpoint(id, jurisdiction: "eu"), "https://\(id).eu.r2.cloudflarestorage.com")
        XCTAssertEqual(CloudService.r2Endpoint("https://\(id).eu.r2.cloudflarestorage.com/", jurisdiction: ""),
                       "https://\(id).eu.r2.cloudflarestorage.com", "pasted whole")
        XCTAssertEqual(CloudService.r2Endpoint("\(id).r2.cloudflarestorage.com", jurisdiction: "fedramp"),
                       "https://\(id).fedramp.r2.cloudflarestorage.com")
        XCTAssertNil(CloudService.r2Endpoint("https://\(id).r2.cloudflarestorage.com/rushes", jurisdiction: ""), "a bucket in the address")
        XCTAssertNil(CloudService.r2Endpoint("https://\(id).xx.r2.cloudflarestorage.com", jurisdiction: ""))
        XCTAssertNil(CloudService.r2Endpoint("pub-123.r2.dev", jurisdiction: ""))

        let r2 = CloudService.named("r2")!
        let v = ["access_key_id": "k", "secret_access_key": "s", "r2_account": id, "r2_jurisdiction": "eu"]
        let p = r2.parameters(v)
        XCTAssertEqual(p["endpoint"], "https://\(id).eu.r2.cloudflarestorage.com")
        XCTAssertEqual(p["region"], "auto")
        XCTAssertEqual(p["provider"], "Cloudflare")
        XCTAssertNil(p["r2_account"]); XCTAssertNil(p["r2_jurisdiction"])
        XCTAssertNil(r2.problem(v, flags: [:]))
        XCTAssertNotNil(r2.problem(v.merging(["r2_account": "https://pub-abc.r2.dev"]) { $1 }, flags: [:]))
        XCTAssertNotNil(r2.problem(v.merging(["r2_account": "https://\(id).us.r2.cloudflarestorage.com"]) { $1 }, flags: [:]),
                        "the address says US, the picker EU")
        XCTAssertEqual(r2.missing(["access_key_id": "k", "secret_access_key": "s", "r2_account": id]), [], "no jurisdiction is a choice")
    }

    func testChecksBeforeRclone() {
        let aws = CloudService.named("aws")!
        let keys = ["access_key_id": "ASIAEXAMPLEEXAMPLE12", "secret_access_key": "s", "region": "eu-west-3"]
        XCTAssertNotNil(aws.problem(keys, flags: [:]), "a temporary key needs its session token")
        XCTAssertNil(aws.problem(keys.merging(["session_token": "t"]) { $1 }, flags: [:]))
        XCTAssertNotNil(aws.problem(keys.merging(["session_token": "t", "bucket": "rushes/PEX"]) { $1 }, flags: [:]), "a bucket, not a folder")
        XCTAssertNotNil(aws.problem(keys.merging(["session_token": "t", "region": "EU West 3"]) { $1 }, flags: [:]))

        let wasabi = CloudService.named("wasabi")!
        let w = ["access_key_id": "k", "secret_access_key": "s", "wasabi_region": CloudService.otherChoice]
        XCTAssertNil(wasabi.problem(w.merging(["endpoint": "s3.xx-new-1.wasabisys.com"]) { $1 }, flags: [:]))
        XCTAssertNil(wasabi.problem(w.merging(["endpoint": "https://s3.xx-new-1.wasabisys.com"]) { $1 }, flags: [:]))
        for bad in ["http://s3.wasabisys.com", "s3.wasabisys.com/rushes", "https://s3.wasabisys.com:8443", "s3 wasabisys com"] {
            XCTAssertNotNil(wasabi.problem(w.merging(["endpoint": bad]) { $1 }, flags: [:]), bad)
        }

        let sftp = CloudService.named("sftp")!
        XCTAssertNotNil(sftp.problem(["host": "h", "user": "u"], flags: [:]), "a password or a key")
        XCTAssertNil(sftp.problem(["host": "h", "user": "u", "pass": "p"], flags: [:]))
        XCTAssertNil(sftp.problem(["host": "h", "user": "u", "key_file": "~/.ssh/id_ed25519"], flags: [:]))
        XCTAssertNotNil(sftp.problem(["host": "h", "user": "u", "key_file": "~/.ssh/id_ed25519.pub"], flags: [:]))
        for host in ["sftp://h", "u@h", "h:2222", "h/srv"] {
            XCTAssertNotNil(sftp.problem(["host": host, "user": "u", "pass": "p"], flags: [:]), host)
        }
        XCTAssertNotNil(sftp.problem(["host": "h", "user": "u", "pass": "p", "port": "70000"], flags: [:]))
        XCTAssertEqual(sftp.parameters(["host": "h", "user": "u", "key_file": "k", "key_file_pass": "phrase"])["key_file_pass"], "phrase")

        let nc = CloudService.named("nextcloud")!
        XCTAssertNotNil(nc.problem(["url": "https://cloud.example.com/s/AbCdEf123", "user": "u"], flags: [:]), "a share link")
        XCTAssertNotNil(nc.problem(["url": "https://cloud.example.com/index.php/s/AbCdEf123", "user": "u"], flags: [:]))

        let proton = CloudService.named("proton")!
        XCTAssertNil(proton.problem(["username": "u", "password": "p", "2fa": "123456"], flags: [:]))
        XCTAssertNotNil(proton.problem(["username": "u", "password": "p", "2fa": "12345"], flags: [:]))
        XCTAssertNotNil(proton.problem(["username": "u", "password": "p", "otp_secret_key": "not-base32!"], flags: [:]))
        XCTAssertEqual(proton.parameters(["username": "u", "password": "p", "otp_secret_key": "abcd efgh 2345 67ab"])["otp_secret_key"], "ABCDEFGH234567AB")

        let azure = CloudService.named("azure")!
        XCTAssertNotNil(azure.problem(["account": "rushes.blob.core.windows.net", "key": "k"], flags: [:]))
        XCTAssertNotNil(azure.problem(["azure_auth": "sas", "sas_url": "sv=2024&sig=x"], flags: [:]))
    }

    func testChoicesAndModes() {
        let ftp = CloudService.named("ftp")!
        let base = ["host": "ftp.example.com", "user": "u", "pass": "p"]
        XCTAssertNil(ftp.parameters(base)["explicit_tls"])
        XCTAssertNil(ftp.parameters(base)["tls"])
        XCTAssertNotNil(ftp.advice(base), "plain FTP: said, not refused")
        XCTAssertEqual(ftp.parameters(base.merging(["ftp_security": "explicit"]) { $1 })["explicit_tls"], "true")
        XCTAssertEqual(ftp.parameters(base.merging(["ftp_security": "implicit"]) { $1 })["tls"], "true")
        XCTAssertNil(ftp.parameters(base.merging(["ftp_security": "implicit"]) { $1 })["explicit_tls"], "never both")
        // The self-signed switch only exists with FTPS.
        XCTAssertNil(ftp.parameters(base.merging(["no_check_certificate": "true"]) { $1 })["no_check_certificate"])
        XCTAssertEqual(ftp.parameters(base.merging(["ftp_security": "explicit", "no_check_certificate": "true"]) { $1 })["no_check_certificate"], "true")

        let azure = CloudService.named("azure")!
        let key = azure.parameters(["account": "rushes", "key": "k==", "sas_url": "https://x?sig=1", "bucket": "media"])
        XCTAssertEqual(key["account"], "rushes"); XCTAssertNil(key["sas_url"]); XCTAssertNil(key["bucket"])
        let sas = azure.parameters(["azure_auth": "sas", "account": "rushes", "key": "k==", "sas_url": "https://rushes.blob.core.windows.net/media?sv=1&sig=2"])
        XCTAssertNil(sas["account"]); XCTAssertNil(sas["key"])
        XCTAssertEqual(sas["sas_url"], "https://rushes.blob.core.windows.net/media?sv=1&sig=2")
        XCTAssertEqual(azure.missing(["azure_auth": "sas"]).map(\.key), ["sas_url"])
        XCTAssertEqual(azure.bucket(["bucket": " media "]), "media")

        let dav = CloudService.named("webdav")!
        XCTAssertEqual(dav.parameters(["url": "dav.example.com:8443/files"])["url"], "https://dav.example.com:8443/files", "https added")
        XCTAssertEqual(dav.parameters(["url": "http://192.0.2.10/dav"])["url"], "http://192.0.2.10/dav")
        XCTAssertEqual(dav.parameters(["url": "https://dav.example.com"])["vendor"], "other")
        XCTAssertEqual(dav.parameters(["url": "https://dav.example.com", "vendor": "owncloud"])["vendor"], "owncloud")
        XCTAssertNotNil(dav.advice(["url": "http://192.0.2.10/dav"]), "unencrypted: said")

        // A pasted secret loses the line break picked up with it, not its own characters.
        let r = CloudService.named("aws")!.parameters(["access_key_id": " AKIAEXAMPLE \n", "secret_access_key": "a b/c+\n", "region": "eu-west-3"])
        XCTAssertEqual(r["access_key_id"], "AKIAEXAMPLE")
        XCTAssertEqual(r["secret_access_key"], "a b/c+")

        XCTAssertFalse(CloudService.named("icloud")!.canTestWrite)
        XCTAssertFalse(CloudService.named("proton")!.canTestWrite)
        XCTAssertTrue(CloudService.named("sftp")!.canTestWrite)
    }

    func testICloudAndOneDriveQuestionsInPlainWords() {
        for name in ["config_2fa", "config_2fa_sms", "config_2fa_phone", "config_site_url", "config_search_term", "config_site",
                     "config_driveid_fixed", "config_siteid", "config_sharepoint_url"] {
            let q = question(name, help: "rclone's words", type: "string", examples: [], exclusive: false)
            XCTAssertNotEqual(q.title, "rclone's words", name)
            XCTAssertTrue(q.detail.hasSuffix("rclone's words"), name)
        }
        XCTAssertFalse(CloudService.named("icloud")!.note.contains("Advanced Data Protection off"))
    }

    // MARK: rclone's errors in plain words

    func testErrorsInPlainWords() {
        let cases: [(String, String, String)] = [
            ("couldn't list files: 401 Unauthorized: 401 Unauthorized", "webdav", "Wrong user name or password"),
            ("couldn't list files: Propfind \"http://127.0.0.1:41735/\": dial tcp 127.0.0.1:41735: connect: connection refused", "webdav", "not answering on this port"),
            ("couldn't list files: Propfind \"https://127.0.0.1:41731/\": http: server gave HTTP response to HTTPS client", "webdav", "does not use encryption"),
            ("dial tcp: lookup nonexistent-host.invalid: no such host", "s3", "does not exist"),
            ("couldn't list files: Propfind \"http://127.0.0.1:41741/\": net/http: timeout awaiting response headers", "webdav", "did not answer in time"),
            ("couldn't connect SSH: ssh: handshake failed: read tcp 127.0.0.1:49375->127.0.0.1:41741: i/o timeout", "sftp", "did not answer in time"),
            ("operation error S3: ListBuckets, https response error StatusCode: 403, RequestID: X, HostID: Y, api error InvalidAccessKeyId: The Access Key Id you provided does not exist in our records.", "s3", "access key ID is not known"),
            ("operation error S3: ListBuckets, https response error StatusCode: 403, RequestID: X, HostID: Y, api error SignatureDoesNotMatch: The request signature we calculated does not match the signature you provided.", "s3", "secret access key is wrong"),
            ("operation error S3: ListBuckets, https response error StatusCode: 403, RequestID: X, api error AccessDenied: Access Denied", "s3", "limited to some buckets"),
            ("failed to make FTP connection to \"127.0.0.1:41734\": 530 \"Incorrect password, not logged in\"", "ftp", "refused the user name or password"),
            ("failed to make FTP connection to \"127.0.0.1:41734\": tls: first record does not look like a TLS handshake", "ftp", "not with encryption"),
            ("tls: failed to verify certificate: x509: certificate signed by unknown authority", "ftp", "Trust a self-signed certificate"),
            ("tls: failed to verify certificate: x509: certificate signed by unknown authority", "webdav", "cannot trust it"),
            ("couldn't connect SSH: ssh: handshake failed: ssh: unable to authenticate, attempted methods [none password], no supported methods remain", "sftp", "refused this user name, password or key"),
            ("couldn't connect to ssh-agent: SSH agent requested but SSH_AUTH_SOCK not-specified", "sftp", "Give a password or a key file"),
            ("failed to parse private key file: ssh: this private key is passphrase protected", "sftp", "needs its passphrase"),
            ("authSRPComplete: sign in failed: incorrect username or password", "iclouddrive", "App-specific passwords do not work"),
            ("requestPCS(...): timed out waiting for device approval after 5 minutes", "iclouddrive", "Approve the sign-in request"),
            ("invalid_grant: maybe token expired? - try refreshing with \"rclone config reconnect drive:\"", "drive", "publish it"),
            ("failed to authorize account: failed to authenticate: Unknown 401 (401 bad_auth_token)", "b2", "application key ID"),
        ]
        for (line, backend, expected) in cases {
            let text = RcloneErrorText.plain(line, backend: backend)
            XCTAssertNotNil(text, line)
            XCTAssertTrue(text?.contains(expected) == true, "\(line) → \(text ?? "nil")")
        }
        // The fingerprints in a refused host key stay visible under the sentence.
        let mismatch = "sftp: host key mismatch for 127.0.0.1:22: server offered ssh-ed25519 key with fingerprint SHA256:A; pinned fingerprints for this algorithm: SHA256:B"
        XCTAssertTrue(RcloneErrorText.plain(mismatch, backend: "sftp")?.contains("SHA256:B") == true)
        // Unknown: rclone's own line.
        XCTAssertNil(RcloneErrorText.plain("something rclone has never said", backend: "s3"))
        XCTAssertEqual(RcloneErrorText.describe("something rclone has never said"), "something rclone has never said")
        // A 401 means something else on S3 and on WebDAV.
        XCTAssertFalse(RcloneErrorText.plain("couldn't list files: 401 Unauthorized: 401 Unauthorized", backend: "s3")?.contains("Nextcloud") ?? false)
    }

    func testTheFirstErrorWithoutWrappers() {
        let out = Rclone.Output(exitCode: 1, stdout: Data(), log: [
            RcloneLogLine(level: .notice, message: "No host key validation is being performed."),
            RcloneLogLine(level: .critical, message: "Failed to create file system for \"ftpbad:\": NewFs: failed to make FTP connection to \"h:21\": 530 \"no\""),
            RcloneLogLine(level: .error, message: "context canceled"),
        ])
        XCTAssertEqual(out.firstError, "failed to make FTP connection to \"h:21\": 530 \"no\"")
        XCTAssertEqual(out.explanation(backend: "ftp"), "The FTP server refused the user name or password.")
        let listing = Rclone.Output(exitCode: 3, stdout: Data(), log: [RcloneLogLine(level: .error, message: "error listing: directory not found")])
        XCTAssertEqual(listing.firstError, "directory not found")
        var killed = Rclone.Output(exitCode: 2, stdout: Data(), log: [RcloneLogLine(level: .error, message: "context canceled")])
        killed.timedOut = true; killed.timeout = 45
        XCTAssertTrue(killed.explanation().hasPrefix("No answer within 45 s"), killed.explanation())
    }

    func testRefusalsAreToldFromWrongKeys() {
        XCTAssertTrue(CloudAccounts.isRefusal("operation error S3: ListBuckets, https response error StatusCode: 403, api error AccessDenied: Access Denied", type: "s3"))
        XCTAssertFalse(CloudAccounts.isRefusal("StatusCode: 403, api error InvalidAccessKeyId: …", type: "s3"))
        XCTAssertFalse(CloudAccounts.isRefusal("StatusCode: 403, api error SignatureDoesNotMatch: …", type: "s3"))
        XCTAssertFalse(CloudAccounts.isRefusal("failed to authenticate: Unknown 401 (401 bad_auth_token)", type: "b2"))
        XCTAssertTrue(CloudAccounts.isRefusal("AuthorizationPermissionMismatch", type: "azureblob"))
        XCTAssertEqual(CloudAccounts.pinnedHostKey([RcloneLogLine(level: .notice,
            message: "Pinned ecdsa-sha2-nistp256 host key SHA256:ImHnIH+otqW/gTHgdPoBdU9Fmk4cqrRudyd1vx8wuCo for 127.0.0.1:41732 in config")]),
                       "ecdsa-sha2-nistp256 SHA256:ImHnIH+otqW/gTHgdPoBdU9Fmk4cqrRudyd1vx8wuCo")
    }
}
