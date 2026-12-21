#!/bin/bash
# Builds libgphoto2 (the open-source tethering library — Canon EOS, Nikon,
# Sony and hundreds more over PTP/USB) universal for macOS, into
# camera-helper/build/gphoto, together with libusb and GNU libtool's libltdl.
# Adapted from open-photo-booth's scripts/build-gphoto.mjs (MIT,
# github.com/robert-schmidt/open-photo-booth). All three libraries are LGPL,
# so they stay separate dylibs and their licence texts ship alongside:
#   include/gphoto2/     headers
#   lib/                 libgphoto2, libgphoto2_port, libusb-1.0, libltdl
#                        (universal; each known as @rpath/<file name>)
#   camlibs/ptp2.so      the one camera driver built (CAMLIBS points here)
#   iolibs/usb1.so       the USB port driver (IOLIBS)
#   test-iolibs/vusb.so  libgphoto2's virtual camera, for tests only — never
#                        ship it (it makes a camera that doesn't exist appear)
#   LICENSES/            licence of each library
# Sources are downloaded once into camera-helper/build/gphoto-src and must
# match the pinned sha256 sums (the ones Homebrew pins). Xcode's command line
# tools are all it takes. Build output goes to gphoto-src/build.log.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/camera-helper/build"
SRC="$BUILD/gphoto-src"
OUT="$BUILD/gphoto"
LOG="$SRC/build.log"
mkdir -p "$SRC"
: > "$LOG"

LIBTOOL=libtool-2.6.2;    LIBTOOL_URL="https://ftpmirror.gnu.org/libtool/libtool-2.6.2.tar.xz"
LIBTOOL_SHA=2ef1067c16c97db930fd740cc9bc3d3ba9a583804ae5ac42cc3e8719e49e191e
LIBUSB=libusb-1.0.30;     LIBUSB_URL="https://github.com/libusb/libusb/releases/download/v1.0.30/libusb-1.0.30.tar.bz2"
LIBUSB_SHA=fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf
GPHOTO=libgphoto2-2.5.34; GPHOTO_URL="https://downloads.sourceforge.net/project/gphoto/libgphoto/2.5.34/libgphoto2-2.5.34.tar.bz2"
GPHOTO_SHA=5df9e774eb4ab6087a193afff84dcafe9f666e3443fe29e73e6779f659ff7f28

fetch() { # url sha256
  local file="$SRC/$(basename "$1")"
  if [ ! -f "$file" ]; then curl -fsSL --retry 3 -o "$file" "$1"; fi
  echo "$2  $file" | shasum -a 256 -c - >/dev/null
  rm -rf "${file%.tar.*}"
  tar -xf "$file" -C "$SRC"
}
fetch "$LIBTOOL_URL" "$LIBTOOL_SHA"
fetch "$LIBUSB_URL" "$LIBUSB_SHA"
fetch "$GPHOTO_URL" "$GPHOTO_SHA"

# libgphoto2's configure stops without pkg-config. This stand-in passes the
# version check and knows no package, so only the libraries named below are found.
PKGCONFIG="$SRC/pkg-config"
printf '#!/bin/sh\n[ "$1" = --atleast-pkgconfig-version ]\n' > "$PKGCONFIG"
chmod +x "$PKGCONFIG"

# Nothing installs into /gphoto: make install goes to gphoto-src/<arch>/gphoto,
# so the paths the libraries remember aren't this machine's.
PREFIX=/gphoto
ARCHS="arm64 x86_64"
for ARCH in $ARCHS; do
  STAGE="$SRC/$ARCH"; AT="$STAGE$PREFIX"
  rm -rf "$STAGE"
  build() { # srcdir extra-configure-args...
    local dir="$1"; shift
    local cwd="$STAGE/$(basename "$dir")"
    echo "== $(basename "$dir") for $ARCH"
    mkdir -p "$cwd"
    (cd "$cwd" && "$SRC/$dir/configure" --host="$ARCH-apple-darwin" --prefix="$PREFIX" \
        --disable-static CC=clang \
        CFLAGS="-O2 -arch $ARCH -mmacosx-version-min=14.0 -ffile-prefix-map=$SRC/=" \
        "$@" >>"$LOG" 2>&1 \
      && make -j"$(sysctl -n hw.ncpu)" >>"$LOG" 2>&1 \
      && make install DESTDIR="$STAGE" >>"$LOG" 2>&1) \
      || { echo "configure/make failed in $cwd — tail of $LOG:"; tail -40 "$LOG"; exit 1; }
  }
  build "$LIBTOOL/libltdl" --enable-ltdl-install
  build "$LIBUSB"
  build "$GPHOTO" --disable-nls --without-libexif --without-libxml-2.0 --without-gdlib \
    --without-libcurl --without-jpeg --disable-serial --disable-disk --disable-ptpip \
    --enable-vusb --with-camlibs=ptp2 PKG_CONFIG="$PKGCONFIG" \
    camlibdir="$PREFIX/camlibs" iolibdir="$PREFIX/iolibs" \
    LTDLINCL="-I$AT/include" LIBLTDL="-L$AT/lib -lltdl" \
    LIBUSB1_CFLAGS="-I$AT/include/libusb-1.0" LIBUSB1_LIBS="-L$AT/lib -lusb-1.0"
done

rm -rf "$OUT"
FIRST="$SRC/arm64$PREFIX"
mkdir -p "$OUT/include" "$OUT/LICENSES"
cp -R "$FIRST/include/gphoto2" "$OUT/include/gphoto2"
cp "$SRC/$GPHOTO/COPYING"                       "$OUT/LICENSES/libgphoto2.txt"
cp "$SRC/$GPHOTO/libgphoto2_port/COPYING.LIB"   "$OUT/LICENSES/libgphoto2_port.txt"
cp "$SRC/$LIBUSB/COPYING"                       "$OUT/LICENSES/libusb-1.0.txt"
cp "$SRC/$LIBTOOL/libltdl/COPYING.LIB"          "$OUT/LICENSES/libltdl.txt"

# Each library knows itself/the others by a versioned /gphoto path: rewrite all
# of those to @rpath/<file name>; the loading program says where they are.
RENAMES=()
for LIB in libgphoto2 libgphoto2_port libusb-1.0 libltdl; do
  ID="$(otool -D "$FIRST/lib/$LIB.dylib" | tail -1)"
  RENAMES+=(-change "$ID" "@rpath/$LIB.dylib")
done
place() { # relative-path dest-relative-path
  local to="$OUT/$2"
  mkdir -p "$(dirname "$to")"
  lipo -create "$SRC/arm64$PREFIX/$1" "$SRC/x86_64$PREFIX/$1" -output "$to"
  install_name_tool -id "@rpath/$(basename "$to")" "${RENAMES[@]}" "$to" 2>>"$LOG"
  codesign -f -s - "$to" 2>>"$LOG"   # arm64 loads nothing unsigned
  if otool -L "$to" | grep -q "	$PREFIX/"; then
    echo "$to still refers to a library in $PREFIX"; exit 1
  fi
}
for LIB in libgphoto2 libgphoto2_port libusb-1.0 libltdl; do place "lib/$LIB.dylib" "lib/$LIB.dylib"; done
place camlibs/ptp2.so camlibs/ptp2.so
place iolibs/usb1.so iolibs/usb1.so
place iolibs/vusb.so test-iolibs/vusb.so

echo "libgphoto2 built universal in $OUT (driver ptp2, port usb1; vusb for tests only)"
