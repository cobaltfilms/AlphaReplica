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
3. Uploads run in their own queue, beside the next cards' offloads: *Settings › Cloud › Uploads at the
   same time* (default 2). Each upload sends several files at once (*Files at the same time*,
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

Read-back doubles the traffic. On AWS S3 that traffic is billed (about $0.09/GB); Wasabi, R2 and B2
charge little or nothing. On set, over a mobile link, the provider checksum is the realistic choice.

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
  exist yet is created by the first copy.
- On the command line: `replica cloud add <name> <service> key=value…`, or `replica cloud config` for
  rclone's own interactive setup on the same accounts file.

## Services: what to know

- **Google Drive**: rclone's shared OAuth client is being retired in 2026: create your own (Google
  Cloud console › APIs & Services › Credentials › OAuth client ID, type *Desktop app*, with the Drive
  API enabled) and give its ID and secret. Google limits uploads to **750 GB per account per day**;
  past that, uploads fail until the next day and resume. *Folder or shared drive* is optional: empty,
  the account is the whole of My Drive; a folder's address (`drive.google.com/drive/folders/…`) or ID
  keeps it to that folder (`root_folder_id`; a folder shared with you works too); a shared drive's
  address or ID (19 characters, starting `0A`) makes it that shared drive (`team_drive`). Or tick
  *Choose a shared drive after signing in* and pick it from the list rclone shows.
- **OneDrive / SharePoint**: files up to 250 GB. Provider checksum: QuickXorHash.
- **iCloud Drive**: needs *Advanced Data Protection* off and *Access iCloud Data on the Web* on. A
  two-factor code is asked when the account is added; Apple asks again about every 30 days.
- **SFTP**: with shell access, the server computes MD5/SHA-1 itself (`md5sum`, `sha1sum`), so the
  provider checksum reads the server's own disk. Prefer an SSH key to a password.
- **FTP, plain WebDAV**: no checksum; every file is read back.
- **S3 and compatibles**: the bucket must exist. Provider checksum: MD5 (single-part uploads; rclone
  records it for multipart ones).

## Command line

```bash
replica cloud services                         # what can be added by name
replica cloud add wasabi-cobalt wasabi endpoint=s3.eu-central-2.wasabisys.com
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
`CloudAccounts` (encrypted config, remotes, rclone's setup questions), `CloudServices` (the services
offered by name). The MHL seal is shared with the copy engine (`ReplicaEngine/MHLSeal.swift`): the cloud
folder's `ascmhl/` is fetched into a local stand-in, sealed there, and sent back.
Tests: `Tests/ReplicaCloudTests` run every rule through the real rclone against its local backend.
