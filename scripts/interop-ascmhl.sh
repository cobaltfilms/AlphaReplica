#!/usr/bin/env bash
# Cross-check AlphaReplica's ASC MHL output with the ASC reference tool (ascmhl, PyPI).
# Copies a generated fake card to two destinations, then lets `ascmhl create`
# re-verify every file against our history and recompute directory/root hashes.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK=$(mktemp -d -t replica-interop)
trap 'rm -rf "$WORK"' EXIT
uv venv -q "$WORK/venv" && VIRTUAL_ENV="$WORK/venv" uv pip install -q ascmhl
swift build -q --product replica
mkdir -p "$WORK/A001/Clip" "$WORK/A001/Empty" "$WORK/RAID" "$WORK/NAS"
for i in 1 2 3; do head -c $((i * 3000000 + 17)) /dev/urandom > "$WORK/A001/Clip/A001C00$i.mov"; done
echo "<meta/>" > "$WORK/A001/MEDIAPRO.XML"
.build/debug/replica copy "$WORK/A001" "$WORK/RAID" "$WORK/NAS" --hash xxh128,md5 --journal "$WORK/j.sqlite" >/dev/null
for d in RAID NAS; do
  out=$("$WORK/venv/bin/ascmhl" create -v -h xxh128 "$WORK/$d/A001")
  echo "$out" | grep -E "verified|root hash"
  if echo "$out" | grep -qiE "fail|mismatch|error"; then echo "✗ $d: ascmhl disagrees"; exit 1; fi
  ours=$(grep -A3 "<roothash>" "$WORK/$d/A001/ascmhl/0001_"*.mhl | grep -m1 -o '>[0-9a-f]\{32\}<' | tr -d '<>')
  echo "$out" | grep -q "root hash  xxh128: $ours" || { echo "✗ $d: root hash differs ($ours)"; exit 1; }
done
# Cloud: the sealed RAID copy sent through rclone (local backend standing in for a cloud), read back,
# and sealed there with a second generation continuing the RAID's history.
if .build/debug/replica upload "$WORK/RAID/A001" "$WORK/CLOUD" --hash xxh128,md5 --journal "$WORK/j.sqlite" \
       --rclone-config "$WORK/rclone.conf" >"$WORK/upload.txt" 2>&1; then
  out=$("$WORK/venv/bin/ascmhl" create -v -h xxh128 "$WORK/CLOUD/A001")
  echo "$out" | grep -E "verified|root hash" | tail -2
  if echo "$out" | grep -qE "^ +(failed|new|missing|mismatch)" || echo "$out" | grep -qiE "error"; then
    echo "✗ cloud: ascmhl disagrees"; echo "$out"; exit 1
  fi
  ours=$(grep -A3 "<roothash>" "$WORK/CLOUD/A001/ascmhl/0002_"*.mhl | grep -m1 -o '>[0-9a-f]\{32\}<' | tr -d '<>')
  echo "$out" | grep -q "root hash  xxh128: $ours" || { echo "✗ cloud: root hash differs ($ours)"; echo "$out"; exit 1; }
  echo "✓ ascmhl verifies the history AlphaReplica sealed in the cloud folder"
elif grep -q "rclone was not found" "$WORK/upload.txt"; then
  echo "– cloud step skipped: rclone not found (scripts/fetch-rclone.sh)"
else
  cat "$WORK/upload.txt"; echo "✗ cloud upload failed"; exit 1
fi
# Incremental pass: a new clip on the "shuttle" adds a partial generation.
head -c 1234567 /dev/urandom > "$WORK/A001/Clip/A001C004.mov"
.build/debug/replica copy "$WORK/A001" "$WORK/RAID" --incremental --journal "$WORK/j.sqlite" >/dev/null
out=$("$WORK/venv/bin/ascmhl" create -v -h xxh128 "$WORK/RAID/A001")
echo "$out" | grep -E "A001C004|verified" | tail -2
if echo "$out" | grep -qE "^ +(failed|new|missing|mismatch)"; then echo "✗ incremental: ascmhl disagrees"; echo "$out"; exit 1; fi
echo "✓ ascmhl verifies AlphaReplica's histories (full and incremental) and agrees on the root hash"
