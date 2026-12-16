#!/usr/bin/env bash
# Build AlphaReplica.app (universal unless --native) into ./build and sign it.
#
# rclone (MIT, the program behind every cloud and server destination) is fetched at the version
# pinned in scripts/fetch-rclone.sh, checked against its SHA-256, and shipped as
# Contents/MacOS/rclone with its licence in Contents/Resources/ThirdParty/. It adds about 90 MB per
# architecture. It is a separate program, never linked.
#
# LTFS (BSD, IBM's reference implementation, the file system tapes are mounted with) is built by
# scripts/build-ltfs.sh from pinned, checked sources, with its own ICU, and shipped in
# Contents/Helpers/LTFS (bin/, lib/), its licences in Contents/Resources/ThirdParty/. Apple silicon
# only for now: on an Intel Mac AlphaReplica falls back to an installed LTFS. Its tools load
# macFUSE's libfuse (signed by macFUSE's team), so they alone get disable-library-validation, as
# Canister's do. It needs macFUSE's headers to build (see build-ltfs.sh).
#
# Signing
#   With a "Developer ID Application" identity in the keychain, every Mach-O is signed
#   inside-out (the `replica` CLI first, then the app) with the hardened runtime and a
#   secure timestamp. No --deep: each binary is named and signed on purpose.
#   Without that identity the app is signed ad hoc (still with the hardened runtime) and a
#   loud warning says it is only fit for this Mac. SIGN_IDENTITY=<name> picks an identity;
#   SIGN_IDENTITY=- forces ad hoc. Any signing or verification failure stops the script.
#
# Notarizing (opt-in, Developer ID only)
#   NOTARIZE=1 scripts/make-app.sh
#   submits the signed app to Apple's notary service, staples the ticket, checks it with
#   Gatekeeper and writes build/AlphaReplica-<version>.zip plus its SHA-256 (publish both).
#   Credentials come from a notarytool keychain profile, created once in Terminal:
#     xcrun notarytool store-credentials "AlphaReplica-notary" --apple-id <apple-id> --team-id <team-id>
#   NOTARY_PROFILE=<name> uses another profile.
#   When the profile cannot be read (it has vanished several times, the keychain unlocked; AlphaSub
#   met it on five releases), the app-specific password kept as a keychain item of its own is used,
#   as AlphaSub's packaging does: APPLE_ID=<apple-id> (never written here: this repository is
#   public) and NOTARY_PW_SERVICE=<service> (default AlphaSub-notary-app-password). The password
#   goes to notarytool only, never printed.
#
# Never run this while build/AlphaReplica.app is open: it is deleted and rebuilt.
set -euo pipefail
cd "$(dirname "$0")/.."

APP=build/AlphaReplica.app
if pgrep -f "$PWD/$APP/Contents/MacOS/AlphaReplica" >/dev/null 2>&1; then
    echo "✗ $APP is running. Quit it first: this script deletes and rebuilds it." >&2
    exit 1
fi

VERSION=$(sed -n 's/.*static let string = "\(.*\)".*/\1/p' Sources/ReplicaMHL/MHLModel.swift)
ARCHS=(--arch arm64 --arch x86_64)
RCLONE_ARGS=()
[[ "${1:-}" == "--native" ]] && ARCHS=() && RCLONE_ARGS=(--native)
scripts/fetch-rclone.sh ${RCLONE_ARGS[@]+"${RCLONE_ARGS[@]}"}
LTFS_VERSION=$(sed -n 's/^VERSION=//p' scripts/build-ltfs.sh)
if [[ "$(cat build/ltfs/VERSION 2>/dev/null)" != "$LTFS_VERSION" || ! -x build/ltfs/bin/ltfs ]]; then
    scripts/build-ltfs.sh
fi
swift build -c release ${ARCHS[@]+"${ARCHS[@]}"} --product AlphaReplica
swift build -c release ${ARCHS[@]+"${ARCHS[@]}"} --product replica
BIN=$(swift build -c release ${ARCHS[@]+"${ARCHS[@]}"} --show-bin-path)
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/AlphaReplica" "$APP/Contents/MacOS/AlphaReplica"
cp "$BIN/replica" "$APP/Contents/MacOS/replica"
cp build/rclone/rclone "$APP/Contents/MacOS/rclone"
mkdir -p "$APP/Contents/Resources/ThirdParty"
cp Resources/ThirdParty/rclone-COPYING.txt "$APP/Contents/Resources/ThirdParty/rclone-COPYING.txt"
mkdir -p "$APP/Contents/Helpers/LTFS"
cp -R build/ltfs/bin build/ltfs/lib "$APP/Contents/Helpers/LTFS/"
for l in ltfs uthash icu; do cp "build/ltfs/LICENSE-$l.txt" "$APP/Contents/Resources/ThirdParty/$l-LICENSE.txt"; done
cp Resources/AlphaReplica.icns "$APP/Contents/Resources/AlphaReplica.icns"
# The Blackmagic RAW plugin's source (MIT): RAW tools builds it on the user's Mac against Blackmagic's SDK.
mkdir -p "$APP/Contents/Resources/Plugins/braw"
cp Plugins/braw/main.mm Plugins/braw/plugin.json Plugins/braw/LICENSE "$APP/Contents/Resources/Plugins/braw/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>be.cobaltfilms.alphareplica</string>
  <key>CFBundleName</key><string>AlphaReplica</string>
  <key>CFBundleDisplayName</key><string>AlphaReplica</string>
  <key>CFBundleExecutable</key><string>AlphaReplica</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AlphaReplica</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.video</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>GPL-3.0 · Cobalt Films</string>
  <key>NSRemovableVolumesUsageDescription</key><string>AlphaReplica reads camera cards and drives to copy and verify them.</string>
  <key>NSNetworkVolumesUsageDescription</key><string>AlphaReplica copies to and verifies network shares.</string>
  <key>CFBundleDocumentTypes</key>
  <array><dict>
    <key>CFBundleTypeName</key><string>AlphaReplica Project</string>
    <key>CFBundleTypeRole</key><string>Editor</string>
    <key>LSHandlerRank</key><string>Owner</string>
    <key>CFBundleTypeIconSystemGenerated</key><integer>1</integer>
    <key>LSItemContentTypes</key><array><string>be.cobaltfilms.alphareplica.project</string></array>
  </dict></array>
  <key>UTExportedTypeDeclarations</key>
  <array><dict>
    <key>UTTypeIdentifier</key><string>be.cobaltfilms.alphareplica.project</string>
    <key>UTTypeDescription</key><string>AlphaReplica Project</string>
    <key>UTTypeConformsTo</key><array><string>public.json</string></array>
    <key>UTTypeTagSpecification</key><dict>
      <key>public.filename-extension</key><array><string>arproj</string></array>
    </dict>
  </dict></array>
</dict></plist>
PLIST

# ---- Signing ---------------------------------------------------------------
# Strip Finder metadata and other extended attributes codesign rejects.
xattr -cr "$APP"
IDENTITY="${SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
    IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | grep -o 'Developer ID Application: [^"]*' | head -1 || true)
fi
if [[ -n "$IDENTITY" && "$IDENTITY" != "-" ]]; then
    echo "==> Signing with: $IDENTITY (hardened runtime, secure timestamp)"
    SIGN=(codesign --force --sign "$IDENTITY" --options runtime --timestamp)
else
    IDENTITY="-"
    cat >&2 <<'WARN'

  ********************************************************************************
  *  WARNING: no "Developer ID Application" identity found — signing AD HOC.      *
  *  This build runs on this Mac only. Gatekeeper will refuse it elsewhere, it     *
  *  cannot be notarized, and it must not be published or handed to anyone.       *
  ********************************************************************************

WARN
    SIGN=(codesign --force --sign - --options runtime)
fi
# Inside-out: the helper executables first, then the bundle (which signs the main executable).
LTFS_ENT=build/ltfs.entitlements
cat > "$LTFS_ENT" <<'ENT'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <!-- ltfs, mkltfs and ltfsck load macFUSE's libfuse, which another team signs. -->
  <key>com.apple.security.cs.disable-library-validation</key><true/>
</dict></plist>
ENT
for f in "$APP"/Contents/Helpers/LTFS/lib/*.dylib "$APP"/Contents/Helpers/LTFS/lib/ltfs/*.so; do "${SIGN[@]}" "$f"; done
for f in "$APP"/Contents/Helpers/LTFS/bin/*; do "${SIGN[@]}" --entitlements "$LTFS_ENT" "$f"; done
"${SIGN[@]}" "$APP/Contents/MacOS/rclone"
"${SIGN[@]}" "$APP/Contents/MacOS/replica"
"${SIGN[@]}" "$APP"
codesign --verify --strict --verbose=2 "$APP"
"$APP/Contents/MacOS/rclone" version >/dev/null || { echo "✗ the signed rclone does not run" >&2; exit 1; }
# LTFS itself runs only where macFUSE is installed: here, check that it starts and finds its libraries.
if [[ -f /usr/local/lib/libfuse.2.dylib ]]; then
    "$APP/Contents/Helpers/LTFS/bin/ltfs" -V 2>&1 | grep -q "LTFS version" || { echo "✗ the signed ltfs does not run" >&2; exit 1; }
fi
codesign -dv "$APP" 2>&1 | grep -E "^(Authority|TeamIdentifier|Timestamp|CodeDirectory)" || true

# ---- Notarizing (opt-in) ----------------------------------------------------
if [[ "${NOTARIZE:-0}" == "1" ]]; then
    if [[ "$IDENTITY" != "Developer ID Application"* ]]; then
        echo "✗ NOTARIZE=1 needs a Developer ID Application signature; this build is signed with '$IDENTITY'." >&2
        exit 1
    fi
    PROFILE="${NOTARY_PROFILE:-AlphaReplica-notary}"
    NOTARY_AUTH=(--keychain-profile "$PROFILE")
    NOTARY_DESC="profile $PROFILE"
    if ! xcrun notarytool history "${NOTARY_AUTH[@]}" >/dev/null 2>&1; then
        PW_SERVICE="${NOTARY_PW_SERVICE:-AlphaSub-notary-app-password}"
        TEAM="$(codesign -dv "$APP" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
        PW=""
        if [[ -n "${APPLE_ID:-}" && -n "$TEAM" ]]; then PW="$(security find-generic-password -s "$PW_SERVICE" -a "$APPLE_ID" -w 2>/dev/null || true)"; fi
        if [[ -n "$PW" ]] && xcrun notarytool history --apple-id "$APPLE_ID" --team-id "$TEAM" --password "$PW" >/dev/null 2>&1; then
            NOTARY_AUTH=(--apple-id "$APPLE_ID" --team-id "$TEAM" --password "$PW")
            NOTARY_DESC="the app-specific password of keychain item '$PW_SERVICE'"
            echo "==> The notarytool profile '$PROFILE' cannot be read: using $NOTARY_DESC."
        else
            echo "✗ The notarytool profile '$PROFILE' cannot be used (missing, or the keychain is locked)," >&2
            echo "  and no usable app-specific password (APPLE_ID=<apple-id>, keychain item '$PW_SERVICE')." >&2
            echo "  Create the profile once in Terminal:" >&2
            echo "    xcrun notarytool store-credentials \"$PROFILE\" --apple-id <apple-id> --team-id <team-id>" >&2
            exit 1
        fi
        unset PW
    fi
    ZIP="build/AlphaReplica-${VERSION}.zip"
    rm -f "$ZIP"
    ditto -c -k --keepParent "$APP" "$ZIP"
    echo "==> Notarizing ($NOTARY_DESC)…"
    xcrun notarytool submit "$ZIP" "${NOTARY_AUTH[@]}" --wait
    echo "==> Stapling…"
    xcrun stapler staple "$APP"
    xcrun stapler validate "$APP"
    spctl --assess --type execute -vv "$APP"
    # The stapled app is what gets published: zip it again, then record its checksum.
    rm -f "$ZIP"
    ditto -c -k --keepParent "$APP" "$ZIP"
    (cd build && shasum -a 256 "$(basename "$ZIP")" | tee "$(basename "$ZIP").sha256")
    echo "==> Publish $ZIP and $ZIP.sha256"
fi
echo "$APP (AlphaReplica $VERSION, signed: $IDENTITY)"
