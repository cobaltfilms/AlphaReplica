# Cloud and server destinations

AlphaReplica copies to clouds and servers through **rclone** (MIT): S3 and every S3-compatible
store (AWS, Wasabi, Cloudflare R2, Backblaze B2, Scaleway, OVHcloud, MinIO…), Google Drive,
OneDrive / SharePoint, Dropbox, Box, pCloud, Nextcloud and any WebDAV, iCloud Drive, Proton Drive,
Azure Blob, SFTP/SSH, FTP/FTPS, and the rest of rclone's ~70 backends.

rclone is a separate program, never linked. It ships inside AlphaReplica.app (`Contents/MacOS/rclone`)
at the version pinned in `scripts/fetch-rclone.sh` (1.76.0), checked against SHA-256s taken from
rclone's PGP-signed `SHA256SUMS`. A build from source runs `scripts/fetch-rclone.sh` (or uses a
Homebrew rclone); `$ALPHAREPLICA_RCLONE` points at another one.

## How a card reaches the cloud

1. The card is offloaded to the drives as usual (one read, every drive written in parallel, read-back,
   seal).
2. As soon as one drive copy is **sealed**, each cloud destination gets its own upload, **from that
   sealed copy**, never from the card. The card can go back to camera while the uploads run, and a
   copy that failed verification is never sent anywhere.
3. Uploads run in their own queue, beside the next cards' offloads: *Settings (⌘,) › Cloud › Uploads at
   the same time* (default 2). Each upload sends several files at once (*Files at the same time*,
   per destination, default 4) and large files in parallel chunks.
4. A source linked only to clouds (no drive) is hashed first, then sent from itself.

In the folder template, a cloud destination is a folder like any other:
`wasabi:cobalt-rushes/PEX` + `Projet Exemple/DAY04_261201/CAMERA/A012_SXS`.

## Verification

| Mode (per destination) | What happens | Verdict |
|---|---|---|
| **Read-back** (default) | every file is downloaded again and hashed (xxh128, or the job's first checksum rclone can compute; xxh64 and C4 through AlphaReplica's own hasher), compared with the sealed copy's MHL | **Sealed**: an ASC MHL generation is appended to the cloud folder's `ascmhl/`, continuing the drive copy's history |
| **Provider checksum** | the checksum the service keeps (SHA-256/SHA-1/MD5, QuickXorHash on OneDrive, Dropbox's hash, MD5/SHA-1 computed by the server over SFTP) is compared with the same checksum of the drive copy; nothing is downloaded | **Verified by the provider**, never "sealed": no new MHL generation (the drive copy's history is copied along when the cloud folder has none) |

Files the provider has no checksum for (an S3 multipart upload without one, plain WebDAV, FTP, iCloud
Drive) are read back instead, and the log says how many.

Read-back doubles the traffic. On AWS S3 that traffic is billed; R2 charges no egress, and Wasabi and
B2 little or nothing within their rules. On set, over a mobile link, the provider checksum is the
realistic choice.

## The rules a drive follows, in the cloud too

- **Never replace a different file.** A file already in the cloud with the same name and size is read
  back, not sent blindly; one of another size is left untouched (a conflict, not sealed) unless this
  very upload sent it in an earlier, interrupted run.
- **Heal once.** A file this upload sent that reads back wrong is sent again once, then read back again.
- **Resume.** Stopped (Stop, a lost connection, a quit), an upload resumes from the journal: what it
  already sent is read back, not sent again; what it hashed is not hashed again.
- **Incremental** (COPY, shuttle rules): files the cloud folder's MHL already sealed, unchanged, are
  neither sent nor read again.
- The MHL files written to the cloud are themselves read back before the folder counts as sealed.
- **Empty folders** of a card are made in the cloud too (rclone sends files): as directory markers on
  S3, GCS and Azure. A service that cannot keep an empty folder at all is named in a warning.
- **A listing error stops the upload.** Only "this folder does not exist yet" counts as empty; and a new
  file is sent with `--ignore-existing`, so one that appeared in the cloud meanwhile is left alone.

## Accounts

Accounts live in AlphaReplica's own rclone config, `~/Library/Application Support/AlphaReplica/rclone.conf`
(mode 0600), **encrypted** with a random password kept in the login keychain (service
`be.cobaltfilms.alphareplica`, account `rclone-config`). rclone receives that password on its stdin
(`--password-command /bin/cat`), never on its command line or in its environment. A config that does
not open with the keychain's password is never overwritten. Secrets typed when creating an account
are passed to `rclone config create` once (briefly visible in the process list while it runs).

- In the app: *Destinations › Cloud › New account…*: a form for the usual services; *Other service…*
  builds one from any rclone backend's settings. What rclone still asks (sign in with the browser,
  a two-factor code, which drive) is asked in the same sheet, in plain words for the questions
  AlphaReplica knows (rclone's own text stays underneath); what the form already settled (Google
  Drive: My Drive or a shared drive) is answered without asking. An account name may hold letters,
  digits and `_ . - + @` (an e-mail address works), starting with a letter, a digit or `_`.
- The destination's folder is typed, or picked with *Browse…*, which lists the account's folders
  from its top (My Drive, an S3 account's buckets, the SFTP login folder). A folder that does not
  exist yet is created by the first copy; a bucket never is (see below).
- Every setting the form hands to rclone exists for that backend in rclone 1.76: a test reads
  `rclone config providers` and fails on any unknown key (rclone itself accepts a misspelt key
  silently and ignores it).

### The account check

`rclone config create` only writes the settings: a wrong key, address, region or password would only
show at the first upload. So right after *Create* (and after rclone's questions), the sheet says
*Testing the account…* and runs, once:

1. **The account's top**: `rclone lsjson NAME: --max-depth 1`. Listed (even empty): **Works**, with
   what was found ("3 buckets found", "12 items at the top"). For SFTP this first connection runs with
   `--sftp-pin-host-key`: rclone records the server's key in the account (`host_keys`) and the sheet
   shows its SHA256 fingerprint, to compare with the one the server's administrator gives; *Trust and
   finish* keeps it, and from then on a server with another key is refused. *Remove* drops the account.
2. **The bucket**, when one was given (S3-type, B2, Azure container): `rclone lsjson NAME:BUCKET`.
   Missing: "No bucket “x” for this account". When the top was refused with an authorisation error
   (a key limited to one bucket: an R2 "Object Read & Write" token, a B2 key restricted to a bucket,
   an IAM policy without `s3:ListAllMyBuckets`) and the bucket lists, the verdict is **Works with
   bucket “x”**: the key cannot list the other buckets, which is fine.
3. Optional, off by default: **Test writing a file** writes a small `alphareplica-test-….txt` at the
   account's (or bucket's) top, reads it back, compares, and deletes it. A key that can write but not
   read is told that read-back verification would fail. Not offered for iCloud Drive and Proton Drive.

A failure is shown in plain words with rclone's own line under it, and two choices: *Change
settings* removes the half-made account and goes back to the form, filled in, to correct and test
again; *Keep anyway* keeps it as it is. Nothing is ever retried by itself (Nextcloud locks out
repeated wrong passwords, Proton answers with a CAPTCHA, iCloud sends a prompt to every device).
`replica cloud add` runs the same test.

Checks, the folder browser and the destination's *Check* give up fast instead of retrying for
minutes: `--retries 1 --low-level-retries 1 --contimeout 10s --timeout 30s`, and a 45 s limit
(uploads keep rclone's own retries). "Directory not found" at the **account's top** means a wrong
address (a WebDAV path, a Nextcloud user name in the address), never "empty"; in a sub-folder it
means "not created yet", except a bucket that does not exist. rclone's errors are put in plain
sentences (`Sources/ReplicaCloud/RcloneErrors.swift`, one table, unit-tested); one no rule knows
keeps rclone's first error line.
- On the command line: `replica cloud add <name> <service> key=value…`, or `replica cloud config` for
  rclone's own interactive setup on the same accounts file.

## Services: what to know

What the form asks, and what AlphaReplica fills in itself.

- **S3 and compatibles** (AWS, Wasabi, R2, Scaleway, OVHcloud, MinIO/other): AlphaReplica never
  creates buckets, so every S3 account gets `no_check_bucket = true` (without it rclone tries
  `CreateBucket` before each upload, which a key without that right, such as an R2 "Object Read &
  Write" token, is refused). The bucket must exist. An optional *Bucket* field is tested at once and
  offered as the destination's folder. Provider checksum: MD5 (rclone records it for multipart
  uploads).
  - **Amazon S3**: an IAM user's key (`AKIA…`); a temporary key (`ASIA…`) also needs its *session
    token*. Region as in the bucket's properties; no endpoint is asked (rclone then follows a bucket
    to its own region). The key must list the bucket and read and write its files.
  - **Wasabi**: a region picker sets the endpoint (rclone 1.76's list plus US West 2 and EU West 3
    from Wasabi's own list); the region stays blank, as Wasabi and rclone document. *Other…* takes an
    endpoint by hand. The wrong region answers with a redirect error.
  - **Cloudflare R2**: *Account ID* (or the S3 API address pasted whole) and a *Jurisdiction*
    (none, EU, FedRAMP, US) build `https://ACCOUNT[.JURISDICTION].r2.cloudflarestorage.com`;
    `region = auto`. The keys are the token's Access Key ID and Secret Access Key, not its value.
  - **Scaleway**, **OVHcloud**: one region picker sets both `region` and the matching `endpoint`
    (from rclone 1.76's lists), so they cannot disagree; *Other…* takes both by hand.
  - **MinIO / other**: the endpoint with its scheme and port. A server with a self-signed certificate
    cannot be used (rclone has no per-account switch for S3).
- **Backblaze B2**: an *application key ID* and its key, not the account ID. A key limited to one
  bucket needs "Allow List All Bucket Names", or the bucket given in the form.
- **Azure Blob**: a storage account and access key, or a **SAS link** (then nothing else);
  `no_check_container = true`. The storage account's firewall must let the Mac in.
- **Google Drive**: rclone's shared OAuth client is being retired in 2026: create your own in the
  Google Cloud console › APIs & Services: enable the **Google Drive API**; on the OAuth consent
  screen add the scopes `…/auth/docs`, `…/auth/drive`, `…/auth/drive.metadata.readonly`, add your
  address as a test user and **publish the app** (left in *Testing*, the sign-in expires after 7
  days); then *Credentials › Create OAuth client ID*, type **Desktop app**. At sign-in Google warns
  that the app is unverified: it is your own, go on. Google limits uploads to about **750 GB per
  Google account per day**; past that, uploads fail until the next day and resume. *Folder or shared
  drive* is optional: empty, the account is the whole of My Drive; a folder's address
  (`drive.google.com/drive/folders/…`) or ID keeps it to that folder (`root_folder_id`; a folder
  shared with you works too); a shared drive's address or ID (19 characters, starting `0A`) makes
  it that shared drive (`team_drive`). Or tick *Choose a shared drive after signing in* and pick it
  from the list rclone shows.
- **OneDrive / SharePoint**: files up to 250 GiB; a file's whole path must stay under 400
  characters. A work or school account may need its administrator to allow rclone. rclone's
  questions after sign-in (which drive, which SharePoint site) are asked in plain words. Provider
  checksum: QuickXorHash.
- **Dropbox**: Business team folders start with a slash (`/Team folder/…`). **Box**: with single
  sign-on, set a Box password first; unused for 60 days, the sign-in expires. **pCloud**: the EU or
  US data region is detected at sign-in.
- **Nextcloud**: the server's address is enough (the WebDAV address `…/remote.php/dav/files/USER/`
  is completed, a share link is refused). The user is the Nextcloud user name in that address, which
  can differ from the e-mail used to sign in. With two-factor authentication, use an app password.
- **WebDAV**: a *Server type* (ownCloud 10, ownCloud Infinite Scale, Fastmail Files, SharePoint
  Online, SharePoint on-premises NTLM, other) sets rclone's `vendor`; `https://` is added to an
  address typed without its scheme. Plain WebDAV keeps no checksum: every file is read back.
- **SFTP**: a password or a private key file is required (no ssh-agent fallback); a key's
  passphrase goes in *Key passphrase* (kept encrypted). The first connection pins the server's key
  (see above). With shell access, the server computes MD5/SHA-1 itself (`md5sum`, `sha1sum`), so
  the provider checksum reads the server's own disk.
- **FTP**: *Security* is plain FTP, FTPS explicit (port 21) or FTPS implicit (port 990); with FTPS,
  *Trust a self-signed certificate* sets `no_check_certificate` (FTP is the only backend with such a
  per-account switch). Passive mode only. No checksum: every file is read back.
- **iCloud Drive**: needs *Access iCloud Data on the Web* on (iPhone › Settings › your name ›
  iCloud). The Apple Account password, never an app-specific one. A two-factor code is asked (or
  *sms* for a text message); with *Advanced Data Protection*, also approve the request on a trusted
  device. Apple asks again about every 30 days.
- **Proton Drive** (beta in rclone): sign in once at drive.proton.me first, so your keys exist. The
  6-digit code is used by the test right after *Create*; for a lasting setup give the authenticator's
  *two-factor secret* instead, and the *mailbox password* if the account has two passwords. Proton
  may ask for a CAPTCHA: solve it in the browser, then test again.

## Command line

```bash
replica cloud services                         # what can be added by name
replica cloud add wasabi-cobalt wasabi wasabi_region=s3.eu-central-2.wasabisys.com bucket=cobalt-rushes   # tested once
replica cloud accounts
replica cloud check wasabi-cobalt:cobalt-rushes/PEX
replica copy /Volumes/A012_SXS /Volumes/RAID/PEX/DAY04 --cloud wasabi-cobalt:cobalt-rushes/PEX/DAY04
replica upload /Volumes/RAID/PEX/DAY04/A012_SXS wasabi-cobalt:cobalt-rushes/PEX/DAY04 --transfers 8 --bwlimit 40M
replica upload … --provider-check              # verified by the provider, no download
replica cloud stages                           # uploads in the journal
replica cloud resume <stage-id>
```

## Code

`Sources/ReplicaCloud`: `Rclone` (locate, run, JSON logs), `CloudCopier` (the upload stage),
`CloudAccounts` (encrypted config, remotes, rclone's setup questions, the account check),
`CloudServices` (the services offered by name), `RcloneErrors` (rclone's errors in plain words). The MHL seal is shared with the copy engine (`ReplicaEngine/MHLSeal.swift`): the cloud
folder's `ascmhl/` is fetched into a local stand-in, sealed there, and sent back.
Tests: `Tests/ReplicaCloudTests` run every rule through the real rclone against its local backend;
the account check's verdicts run against `rclone serve webdav|sftp|s3|ftp` started by the test on
127.0.0.1 with throwaway credentials.
