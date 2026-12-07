#!/usr/bin/env bash
# Build LTFS, the file system AlphaReplica mounts LTO tapes with, from the open-source reference
# implementation (github.com/LinearTapeFileSystem/ltfs, IBM, BSD-3-Clause): the same code Canister
# ships, built here so that AlphaReplica no longer depends on Canister's copy.
#
# Every source is pinned and checked against its SHA-256 below; a file that differs is deleted and
# the script stops. Taken on 2026-12-07:
#   LTFS 2.4.9.1   release tarball, cross-checked with a git clone of the tag (commit ac2db528,
#                  identical tree). Its VERSION file still says "2.4.9.0 (Prelim)": upstream's.
#   uthash         the commit LTFS pins as a git submodule (absent from the tarball), cross-checked
#                  with a git checkout of that commit. BSD, header only.
#   ICU 79.1       icu4c-79.1-sources.tgz, good PGP signature by the ICU Release Robot
#                  (E52F 0787 7A58 05F9 AF4A B0AC D46C 5610 D06E 7001, in ICU's KEYS file).
#                  Built here because Homebrew's ICU requires the build Mac's macOS.
#
# Needs, at build time only: Xcode's command-line tools; Homebrew's autoconf, automake, libtool and
# pkgconf; the macFUSE headers and library (macFUSE installed, or MACFUSE_ROOT=<dir> holding
# include/fuse.h, include/fuse/ and lib/libfuse.2.dylib). At run time: macFUSE, which the user
# installs (AlphaReplica checks it). ICU is shipped with LTFS; libxml2 is macOS's.
#
# Output, relocatable (every library found through @rpath), for macOS 14 and later:
#   build/ltfs/bin/{ltfs,mkltfs,ltfsck}
#   build/ltfs/lib/libltfs.0.dylib, libicu{uc,i18n,data}.79.dylib    build/ltfs/lib/ltfs/*.so (plugins)
#   build/ltfs/etc/ltfs.conf.template         (@LIB@ = the plugins' folder, @LOCAL@ = a local conf)
#   build/ltfs/VERSION, LICENSE-ltfs.txt, LICENSE-uthash.txt, LICENSE-icu.txt
# This Mac's architecture only. scripts/make-app.sh copies it into the app.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=2.4.9.1
TAG=v2.4.9.1-10524
SHA=93e40eab90eb66908cee7637fc92eff23396162cedea0c322b3aa23cfa57d343
UTHASH=2031adfd8cd6f8f498e0f4a9055648b19496f12e
UTHASH_SHA=1aa09936f049b0856780bbcec34ee338b733c457f110d49f84ca7d7e9415f422
ICU_VERSION=79.1
ICU_SHA=06fa63ecb521048f8082f12ad988f6b678d90cbd88aafce24cbc94902b191d99
export MACOSX_DEPLOYMENT_TARGET=14.0

CACHE=build/cache
SRC=build/ltfs-src
ICU_SRC=build/icu-src
# A neutral prefix that is never used: AlphaReplica always passes its own configuration, and no
# path of the build Mac may end up in the binaries. Installed under DESTDIR, then made relocatable.
PREFIX=/usr/local/alphareplica-ltfs
DESTDIR=$PWD/build/ltfs-install
STAGE=$DESTDIR$PREFIX
OUT=build/ltfs
LOG=$PWD/build/ltfs-build.log
JOBS=$(sysctl -n hw.ncpu)

for t in autoreconf automake pkg-config; do
    command -v $t >/dev/null || { echo "✗ needs $t (brew install autoconf automake libtool pkgconf)" >&2; exit 1; }
done
LIBTOOL_BIN=$(brew --prefix libtool 2>/dev/null)/libexec/gnubin
[[ -x "$LIBTOOL_BIN/libtoolize" ]] || { echo "✗ needs Homebrew's libtool (brew install libtool)" >&2; exit 1; }
FUSE=${MACFUSE_ROOT:-}
if [[ -z "$FUSE" ]]; then
    if [[ -f /usr/local/include/fuse.h && -f /usr/local/lib/libfuse.2.dylib ]]; then FUSE=/usr/local
    else FUSE=$(ls -d "$CACHE"/macfuse-* 2>/dev/null | tail -1 || true); fi
fi
[[ -n "$FUSE" ]] && FUSE=$(cd "$FUSE" && pwd)
[[ -n "$FUSE" && -f "$FUSE/include/fuse.h" && -f "$FUSE/lib/libfuse.2.dylib" ]] \
    || { echo "✗ needs the macFUSE headers and library: install macFUSE, or MACFUSE_ROOT=<dir with include/ and lib/>" >&2; exit 1; }

# ---- sources -----------------------------------------------------------------
fetch() {   # name url file sha
    local name=$1 url=$2 file=$3 want=$4 got
    if [[ ! -f "$file" || "$(shasum -a 256 "$file" | cut -d' ' -f1)" != "$want" ]]; then
        echo "==> Downloading $name"
        curl -fL --proto '=https' --tlsv1.2 -o "$file.part" "$url"
        mv "$file.part" "$file"
    fi
    got=$(shasum -a 256 "$file" | cut -d' ' -f1)
    if [[ "$got" != "$want" ]]; then
        rm -f "$file"
        echo "✗ $name has SHA-256 $got, expected $want. Deleted; nothing was built." >&2
        exit 1
    fi
}
mkdir -p "$CACHE"
TARBALL=$CACHE/ltfs-$TAG.tar.gz
UTARBALL=$CACHE/uthash-${UTHASH:0:8}.tar.gz
ICU_TARBALL=$CACHE/icu4c-$ICU_VERSION-sources.tgz
fetch "LTFS $TAG" "https://codeload.github.com/LinearTapeFileSystem/ltfs/tar.gz/refs/tags/$TAG" "$TARBALL" "$SHA"
fetch "uthash ${UTHASH:0:8}" "https://codeload.github.com/troydhanson/uthash/tar.gz/$UTHASH" "$UTARBALL" "$UTHASH_SHA"
fetch "ICU $ICU_VERSION" "https://github.com/unicode-org/icu/releases/download/release-$ICU_VERSION/icu4c-$ICU_VERSION-sources.tgz" "$ICU_TARBALL" "$ICU_SHA"

rm -rf "$SRC" "$ICU_SRC" "$DESTDIR" "$OUT" build/ltfs-pc build/icu-tools
mkdir -p "$SRC/src/libltfs/uthash_submodule" "$ICU_SRC"
tar -xzf "$TARBALL" -C "$SRC" --strip-components 1
tar -xzf "$UTARBALL" -C "$SRC/src/libltfs/uthash_submodule" --strip-components 1
tar -xzf "$ICU_TARBALL" -C "$ICU_SRC" --strip-components 1
# Upstream bug: the macOS tape plugin's install hook ignores DESTDIR (every other plugin uses it).
IOKIT_AM=$SRC/src/tape_drivers/osx/iokit/Makefile.am
grep -q '^	mkdir -p $(libdir)/ltfs$' "$IOKIT_AM" || { echo "✗ $IOKIT_AM changed upstream: review the DESTDIR patch" >&2; exit 1; }
sed -i '' -e 's#\$(libdir)#$(DESTDIR)$(libdir)#g' "$IOKIT_AM"
# Upstream bug, fixed by the open PR LinearTapeFileSystem/ltfs#612: on macOS and Linux arch_open
# passes the share flag as open(2)'s mode, so the files LTFS creates (index copies, the file
# backend's records) are write-only (0200). The same one-line change as the PR.
ARCH_H=$SRC/src/libltfs/arch/ltfs_arch_ops.h
OLD='#define arch_open( descriptor_ptr, filename_ptr, open_flg, share_flg, unused) do{ *descriptor_ptr = open(filename_ptr, open_flg, share_flg); }while(0)'
NEW='#define arch_open( descriptor_ptr, filename_ptr, open_flg, share_flg, perm) do{ *descriptor_ptr = open(filename_ptr, open_flg, perm); }while(0)'
[[ $(grep -c -F "$OLD" "$ARCH_H") == 1 ]] || { echo "✗ $ARCH_H changed upstream: review the arch_open patch (ltfs#612)" >&2; exit 1; }
OLD="$OLD" NEW="$NEW" perl -0pi -e 's/\Q$ENV{OLD}\E/$ENV{NEW}/' "$ARCH_H"
grep -q -F "$NEW" "$ARCH_H" || { echo "✗ the arch_open patch did not apply" >&2; exit 1; }

# A clean PATH: no Homebrew ICU (its icu-config would win over ours), GNU libtool first.
export PATH="$LIBTOOL_BIN:$(dirname "$(command -v pkg-config)"):$(dirname "$(command -v autoreconf)"):/usr/bin:/bin:/usr/sbin:/sbin"
if command -v icu-config >/dev/null; then echo "✗ an icu-config is on PATH ($(command -v icu-config)): it would be used instead of ours" >&2; exit 1; fi
: > "$LOG"

# ---- ICU ---------------------------------------------------------------------
echo "==> Building ICU $ICU_VERSION ($(uname -m), macOS $MACOSX_DEPLOYMENT_TARGET+)"
(
    cd "$ICU_SRC/source"
    CC=clang CXX=clang++ CFLAGS="-O2" CXXFLAGS="-O2 -std=c++17" LDFLAGS="-Wl,-headerpad_max_install_names" \
        ./configure --prefix="$PREFIX" --enable-shared --disable-static --disable-tests --disable-samples \
        --disable-extras --disable-icuio --disable-layoutex --with-data-packaging=library >> "$LOG" 2>&1
    make -j"$JOBS" >> "$LOG" 2>&1
    make install DESTDIR="$DESTDIR" >> "$LOG" 2>&1
) || { echo "✗ the ICU build failed: see build/ltfs-build.log" >&2; tail -20 "$LOG" >&2; exit 1; }

# ---- pkg-config: our ICU, macFUSE where it is, macOS's libxml2 and uuid -------
SDK=$(xcrun --show-sdk-path)
PC=$PWD/build/ltfs-pc
mkdir -p "$PC"
for m in icu-uc icu-i18n; do
    sed -e "s#^prefix *= *.*#prefix = $STAGE#" "$STAGE/lib/pkgconfig/$m.pc" > "$PC/$m.pc"
done
cat > "$PC/fuse.pc" <<EOF
Name: fuse
Description: macFUSE
Version: 2.9.9
Libs: $FUSE/lib/libfuse.2.dylib -pthread
Cflags: -I$FUSE/include/fuse -D_FILE_OFFSET_BITS=64 -DFUSE_USE_VERSION=26
EOF
cat > "$PC/libxml-2.0.pc" <<EOF
Name: libxml-2.0
Description: macOS libxml2
Version: 2.9.13
Libs: -lxml2
Cflags: -I$SDK/usr/include/libxml2
EOF
cat > "$PC/uuid.pc" <<EOF
Name: uuid
Description: macOS uuid (libSystem)
Version: 1.6.2
Libs:
Cflags:
EOF

# LTFS compiles its message catalogues with ICU's genrb and pkgdata: ours, through launchers that
# show them their libraries (installed under DESTDIR, not where their install names say).
TOOLS=$PWD/build/icu-tools
rm -rf "$TOOLS"; mkdir -p "$TOOLS"
printf '#!/bin/bash\nDYLD_LIBRARY_PATH="%s" exec "%s" "$@"\n' "$STAGE/lib" "$STAGE/bin/genrb" > "$TOOLS/genrb"
printf '#!/bin/bash\nDYLD_LIBRARY_PATH="%s" exec "%s" -O "%s" "$@"\n' "$STAGE/lib" "$STAGE/bin/pkgdata" "$STAGE/lib/icu/$ICU_VERSION/pkgdata.inc" > "$TOOLS/pkgdata"
chmod +x "$TOOLS/genrb" "$TOOLS/pkgdata"
genrb_says=$("$TOOLS/genrb" --version 2>&1 || true)   # --version exits 1
[[ "$genrb_says" == *"ICU version $ICU_VERSION"* ]] || { echo "✗ our ICU's genrb does not run" >&2; exit 1; }

# ---- LTFS --------------------------------------------------------------------
echo "==> Building LTFS $VERSION"
(
    cd "$SRC"
    export PATH="$TOOLS:$PATH"
    export PKG_CONFIG_PATH="$PC" PKG_CONFIG_LIBDIR="$PC"
    ./autogen.sh >> "$LOG" 2>&1
    LDFLAGS="-framework CoreFoundation -framework IOKit -Wl,-headerpad_max_install_names" \
        ./configure --prefix="$PREFIX" --disable-snmp --enable-icu-6x --enable-fast >> "$LOG" 2>&1
    make -j"$JOBS" >> "$LOG" 2>&1
    make install DESTDIR="$DESTDIR" >> "$LOG" 2>&1
) || { echo "✗ the LTFS build failed: see build/ltfs-build.log" >&2; tail -20 "$LOG" >&2; exit 1; }

# ---- relocatable copy --------------------------------------------------------
mkdir -p "$OUT/bin" "$OUT/lib/ltfs" "$OUT/etc"
cp "$STAGE/bin/ltfs" "$STAGE/bin/mkltfs" "$STAGE/bin/ltfsck" "$OUT/bin/"
cp "$STAGE/lib/libltfs.0.dylib" "$OUT/lib/"
cp "$STAGE"/lib/ltfs/*.so "$OUT/lib/ltfs/"
icumajor=${ICU_VERSION%%.*}
for l in icuuc icui18n icudata; do cp "$STAGE/lib/lib$l.$icumajor.dylib" "$OUT/lib/"; done
chmod -R u+w "$OUT"

# No debug map: it lists the build Mac's object files.
for f in "$OUT"/bin/* "$OUT"/lib/*.dylib "$OUT"/lib/ltfs/*.so; do strip -S "$f"; done

# Every library by @rpath; each binary searches where it sits.
relink() {   # file
    local f=$1 dep
    while read -r dep; do
        case "$dep" in
            /usr/lib/*|/System/*|@rpath/*|/usr/local/lib/libfuse.2.dylib) ;;
            *) install_name_tool -change "$dep" "@rpath/$(basename "$dep")" "$f" ;;
        esac
    done < <(otool -L "$f" | tail -n +2 | awk '{print $1}')
}
for f in "$OUT"/lib/*.dylib; do install_name_tool -id "@rpath/$(basename "$f")" "$f"; relink "$f"; install_name_tool -add_rpath @loader_path "$f"; done
for f in "$OUT"/bin/*; do relink "$f"; install_name_tool -add_rpath @executable_path/../lib "$f"; done
for f in "$OUT"/lib/ltfs/*.so; do relink "$f"; install_name_tool -add_rpath @loader_path/.. "$f"; done

# Nothing may point into the build, Homebrew or the neutral prefix; no path of this Mac inside.
# Only macOS, macFUSE, and our own libraries through @rpath.
for f in "$OUT"/bin/* "$OUT"/lib/*.dylib "$OUT"/lib/ltfs/*.so; do
    if otool -L "$f" | tail -n +2 | awk '{print $1}' | grep -v -E '^(/usr/lib/|/System/|@rpath/|/usr/local/lib/libfuse\.2\.dylib$)' >&2; then
        echo "✗ $f depends on the libraries above, which the app cannot carry" >&2; exit 1
    fi
done
if strings -a "$OUT"/bin/* "$OUT"/lib/*.dylib "$OUT"/lib/ltfs/*.so | grep -E "$HOME|/Users/|$DESTDIR" >&2; then
    echo "✗ a path of this Mac is inside the binaries (above)" >&2; exit 1
fi
for f in "$OUT"/bin/* "$OUT"/lib/*.dylib "$OUT"/lib/ltfs/*.so; do
    minos=$(otool -l "$f" | awk '/LC_BUILD_VERSION/{b=1} b&&/minos/{print $2; exit}')
    [[ "$minos" == "$MACOSX_DEPLOYMENT_TARGET" ]] || { echo "✗ $f targets macOS $minos, not $MACOSX_DEPLOYMENT_TARGET" >&2; exit 1; }
done

# The configuration, with the plugins' folder left to fill in at run time (the app's own path).
sed -e "s#$PREFIX/lib/ltfs#@LIB@#g" -e "s#^include .*#include @LOCAL@#" "$STAGE/etc/ltfs.conf" > "$OUT/etc/ltfs.conf.template"
grep -q "@LIB@" "$OUT/etc/ltfs.conf.template" || { echo "✗ unexpected ltfs.conf: no plugin paths to relocate" >&2; exit 1; }

cp "$SRC/LICENSE" "$OUT/LICENSE-ltfs.txt"
cp "$SRC/src/libltfs/uthash_submodule/LICENSE" "$OUT/LICENSE-uthash.txt"
cp "$ICU_SRC/LICENSE" "$OUT/LICENSE-icu.txt"
echo "$VERSION" > "$OUT/VERSION"
# Ad hoc signature for local runs; scripts/make-app.sh signs the bundled copy with Developer ID.
for f in "$OUT"/lib/*.dylib "$OUT"/lib/ltfs/*.so "$OUT"/bin/*; do codesign -f -s - "$f" 2>/dev/null; done
# (ltfs itself is not run here: it needs macFUSE, which a build Mac may not have.)
echo "==> $OUT: LTFS $VERSION with ICU $ICU_VERSION ($(lipo -archs "$OUT/bin/ltfs"), macOS $MACOSX_DEPLOYMENT_TARGET+), needs macFUSE at run time"
