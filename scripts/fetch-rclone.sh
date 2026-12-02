#!/usr/bin/env bash
# Fetch rclone, the program AlphaReplica uses for every cloud and server destination (S3, Google
# Drive, OneDrive, Dropbox, Nextcloud/WebDAV, iCloud Drive, SFTP, FTP…). MIT-licensed, run as a
# separate process, shipped inside AlphaReplica.app (scripts/make-app.sh calls this script).
#
# Downloads the official macOS builds of the pinned version and checks them against the SHA-256s
# below, which were taken from rclone's PGP-signed SHA256SUMS (good signature by Nick Craig-Wood,
# key FBF737ECE9F8AB18604BD2AC93935E02FF3B54FA) and cross-checked with the GitHub release. A file
# that differs is deleted and the script stops. Bumping the version: update all three values from
# the new signed SHA256SUMS, and Rclone.pinnedVersion in Sources/ReplicaCloud/Rclone.swift.
#
#   scripts/fetch-rclone.sh            universal binary (arm64 + x86_64) → build/rclone/rclone
#   scripts/fetch-rclone.sh --native   this Mac's architecture only
#
# `swift run AlphaReplica`, `replica` and the tests find build/rclone/rclone on their own.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=1.76.0
SHA_arm64=e72dc90b70f4947a7b72b61bde4a4fbba5777b2874fb448951ffdde67ebd0ab7
SHA_amd64=4f5835733d52b818340f97b1fc0348a70461534d123363a183ca2b660219595a

OUT=build/rclone
CACHE=build/cache/rclone-$VERSION
ARCHS=(arm64 amd64)
if [[ "${1:-}" == "--native" ]]; then
    [[ "$(uname -m)" == "arm64" ]] && ARCHS=(arm64) || ARCHS=(amd64)
fi
mkdir -p "$CACHE" "$OUT"

bins=()
for a in "${ARCHS[@]}"; do
    name="rclone-v$VERSION-osx-$a"
    zip="$CACHE/$name.zip"
    want_var="SHA_$a"
    want="${!want_var}"
    if [[ ! -f "$zip" || "$(shasum -a 256 "$zip" | cut -d' ' -f1)" != "$want" ]]; then
        echo "==> Downloading $name.zip"
        curl -fL --proto '=https' --tlsv1.2 -o "$zip.part" "https://downloads.rclone.org/v$VERSION/$name.zip"
        mv "$zip.part" "$zip"
    fi
    got=$(shasum -a 256 "$zip" | cut -d' ' -f1)
    if [[ "$got" != "$want" ]]; then
        rm -f "$zip"
        echo "✗ $name.zip has SHA-256 $got, expected $want. Deleted; nothing was installed." >&2
        exit 1
    fi
    rm -rf "$CACHE/x-$a"
    mkdir -p "$CACHE/x-$a"
    unzip -q -o "$zip" "$name/rclone" -d "$CACHE/x-$a"
    bins+=("$CACHE/x-$a/$name/rclone")
done

rm -f "$OUT/rclone"
if (( ${#bins[@]} > 1 )); then
    lipo -create "${bins[@]}" -output "$OUT/rclone"
else
    cp "${bins[0]}" "$OUT/rclone"
fi
chmod 755 "$OUT/rclone"
echo "$VERSION" > "$OUT/VERSION"
echo "==> $OUT/rclone: $("$OUT/rclone" version 2>/dev/null | head -1) ($(lipo -archs "$OUT/rclone"))"
