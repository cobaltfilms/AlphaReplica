#!/usr/bin/env bash
# Build the Blackmagic RAW plugin and install it for AlphaReplica (RAW tools › Build the plugin does the same).
#   1. Download the free Blackmagic RAW SDK from blackmagicdesign.com (Support › Blackmagic RAW)
#      and install it; by default it lands in /Applications/Blackmagic RAW/Blackmagic RAW SDK.
#   2. ./build.sh            (or BRAW_SDK=/path/to/Blackmagic\ RAW\ SDK/Mac ./build.sh)
set -euo pipefail
cd "$(dirname "$0")"
SDK="${BRAW_SDK:-/Applications/Blackmagic RAW/Blackmagic RAW SDK/Mac}"
[ -f "$SDK/Include/BlackmagicRawAPI.h" ] || { echo "Blackmagic RAW SDK not found at $SDK (set BRAW_SDK)"; exit 1; }
DEST="${PLUGIN_DIR:-$HOME/Library/Application Support/AlphaReplica/Plugins/braw}"
mkdir -p build
clang++ -std=c++17 -fobjc-arc -O2 -arch arm64 -arch x86_64 \
  -I "$SDK/Include" main.mm "$SDK/Include/BlackmagicRawAPIDispatch.cpp" \
  -framework Foundation -framework CoreGraphics -framework ImageIO -framework CoreFoundation \
  -o build/braw-replica
mkdir -p "$DEST"   # only once it built: a failed build leaves no empty plugin folder behind
cp build/braw-replica plugin.json "$DEST/"
# The SDK's libraries next to the plugin, so it does not depend on where the SDK is installed.
rm -rf "$DEST/Libraries" && cp -R "$SDK/Libraries" "$DEST/Libraries"
echo "Installed in $DEST"
"$DEST/braw-replica" 2>&1 | head -1 || true
