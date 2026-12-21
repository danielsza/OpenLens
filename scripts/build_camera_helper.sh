#!/bin/bash
# Compiles camera-helper universal and lays out camera-helper/build/out/ ready
# to drop into OpenLens.app/Contents/Helpers:
#   camera-helper        the program (arm64 + x86_64, rpath @loader_path/gphoto/lib)
#   gphoto/lib,camlibs,iolibs,LICENSES   libgphoto2 as build_gphoto.sh left it
# Run scripts/build_gphoto.sh first (CI caches its output).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
GPHOTO="$ROOT/camera-helper/build/gphoto"
OUT="$ROOT/camera-helper/build/out"
[ -d "$GPHOTO/lib" ] || { echo "run scripts/build_gphoto.sh first ($GPHOTO missing)"; exit 1; }

rm -rf "$OUT"
mkdir -p "$OUT/gphoto"

for ARCH in arm64 x86_64; do
  clang++ -std=c++17 -O2 -arch "$ARCH" -mmacosx-version-min=14.0 \
    -I"$GPHOTO/include" "$ROOT/camera-helper/main.cpp" \
    -L"$GPHOTO/lib" -lgphoto2 -lgphoto2_port \
    -Wl,-rpath,@loader_path/gphoto/lib \
    -o "$OUT/camera-helper-$ARCH"
done
lipo -create "$OUT/camera-helper-arm64" "$OUT/camera-helper-x86_64" -output "$OUT/camera-helper"
rm "$OUT/camera-helper-arm64" "$OUT/camera-helper-x86_64"

for d in lib camlibs iolibs LICENSES; do cp -R "$GPHOTO/$d" "$OUT/gphoto/$d"; done
codesign -f -s - "$OUT/camera-helper"
lipo -info "$OUT/camera-helper"
echo "camera-helper ready in $OUT"
