#!/bin/bash
# build-wasm.sh — build 7-Zip ZS (7zz/7zr) as WebAssembly (multi-threaded)
#
# Usage:
#   build-wasm.sh --src <7-Zip-zstd checkout> --out <output dir> [--bundle 7zz|7zr] [--emsdk <env script>]
#
# Local and CI share this script. Requires emscripten on PATH (emsdk_env.sh).
set -eu

SRC=""
OUT=""
BUNDLE="7zz"
EMSDK_ENV=""

while [ $# -gt 0 ]; do
  case "$1" in
    --src) SRC="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --bundle) BUNDLE="$2"; shift 2 ;;
    --emsdk) EMSDK_ENV="$2"; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 1 ;;
  esac
done

[ -n "$SRC" ] && [ -n "$OUT" ] || { echo "usage: $0 --src <dir> --out <dir> [--bundle 7zz|7zr]" >&2; exit 1; }

if [ -n "$EMSDK_ENV" ]; then
  . "$EMSDK_ENV" 2>/dev/null || true
fi
command -v emcc >/dev/null || { echo "emcc not found; source emsdk_env.sh or pass --emsdk" >&2; exit 1; }

# locate bundle dir
case "$BUNDLE" in
  7zz) BUNDLE_DIR="CPP/7zip/Bundles/Alone2" ;;
  7zr) BUNDLE_DIR="CPP/7zip/Bundles/Alone7z" ;;
  *) echo "unknown bundle: $BUNDLE" >&2; exit 1 ;;
esac
# resolve to absolute paths BEFORE any cd (out is used after cd'ing into $SRC)
SRC="$(cd "$SRC" && pwd)"
OUT="$(mkdir -p "$OUT" && cd "$OUT" && pwd)"
[ -d "$SRC/$BUNDLE_DIR" ] || { echo "not a 7-Zip-zstd checkout: $SRC" >&2; exit 1; }

# common flags (see MT-结论.md):
# - USE_ASM=0            wasm has no x86 asm
# - -fwasm-exceptions    enable C++ exception catching
# - -pthread             multi-threaded (default MT build, -mmt works)
# - -sSTACK_SIZE         flzma2 needs a deep stack
# - -DACCESSPERMS=0777   glibc macro missing in emscripten's musl
# - sysinfo shim         emscripten libc lacks sysinfo()
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CFLAGS_BASE2="-DACCESSPERMS=0777 -fwasm-exceptions -pthread"
CXXFLAGS_BASE2="-DACCESSPERMS=0777 -fwasm-exceptions -pthread"
LINK_FLAGS="-O2 \
  -pthread -fwasm-exceptions -sUSE_PTHREADS=1 -sPTHREAD_POOL_SIZE=4 \
  -sSTACK_SIZE=8388608 -sMODULARIZE -sEXPORT_NAME=create$BUNDLE \
  -sENVIRONMENT=node,web -sALLOW_MEMORY_GROWTH -sINITIAL_MEMORY=134217728 \
  -sINVOKE_RUN=0 -sEXPORTED_FUNCTIONS=_main -sEXPORTED_RUNTIME_METHODS=FS,callMain"

SHIM_SRC="$SCRIPT_DIR/patches/sysinfo_shim.c"
API_SRC="$SCRIPT_DIR/../src/7zz-api.js"

echo "== building $BUNDLE (wasm, multi-threaded) from $SRC"

# Legacy patches are only for the last upstream tag before PR #598
# (commit fcd0522): v26.05-v1.5.7-R1 = "26.05 ZS v1.5.7 R1".
# Compare the full version string so a later revision on the same 7-Zip line
# (e.g. v26.05-v1.5.7-R2) is treated as newer and skips the patches.
LEGACY_PATCH_MAX_VERSION="26.05 ZS v1.5.7 R1"
VERSION_HEADER="$SRC/C/7zVersion.h"
[ -f "$VERSION_HEADER" ] || { echo "== ERROR: missing $VERSION_HEADER" >&2; exit 1; }
SRC_VERSION="$(sed -n 's/^#[[:space:]]*define[[:space:]]*MY_VERSION_NUMBERS[[:space:]]*"\(.*\)".*/\1/p' "$VERSION_HEADER" | head -n 1)"
[ -n "$SRC_VERSION" ] || { echo "== ERROR: could not parse version from $VERSION_HEADER" >&2; exit 1; }

if [ "$(printf '%s\n%s\n' "$LEGACY_PATCH_MAX_VERSION" "$SRC_VERSION" | LC_ALL=C sort -V | tail -n 1)" = "$LEGACY_PATCH_MAX_VERSION" ]; then
  APPLY_LEGACY_PATCHES=1
else
  APPLY_LEGACY_PATCHES=0
fi
echo "== upstream version: $SRC_VERSION (legacy patches: $APPLY_LEGACY_PATCHES)"

apply_legacy_patch() {
  patch="$1"
  if (cd "$SRC" && git apply --check "$patch" >/dev/null 2>&1); then
    (cd "$SRC" && git apply "$patch")
    echo "== applied: $patch"
  elif (cd "$SRC" && git apply --reverse --check "$patch" >/dev/null 2>&1); then
    echo "== already applied: $patch"
  else
    echo "== ERROR: cannot apply $patch (source changed?)" >&2
    exit 1
  fi
}

if [ "$APPLY_LEGACY_PATCHES" -eq 1 ]; then
  # FLZMA2 thread-count clamp (0004). Patches 0001-0003 are single-threaded-build
  # adapters and are intentionally not applied here.
  apply_legacy_patch "$SCRIPT_DIR/patches/0004-flzma2-clamp-threads.patch"
  # FLZMA2 dictionary-size clamp (0007).
  apply_legacy_patch "$SCRIPT_DIR/patches/0007-flzma2-dictsize-max.patch"
else
  echo "== skipping legacy FLZMA2 patches (upstream version > \"$LEGACY_PATCH_MAX_VERSION\")"
fi

cd "$SRC/$BUNDLE_DIR"
rm -rf _o
mkdir -p _o
emcc -O2 -c -o _o/sysinfo_shim.o "$SHIM_SRC"
make CC=emcc CXX=em++ -f makefile.gcc USE_ASM=0 \
  CFLAGS_WARN_WALL= LFLAGS_STRIP= FLAGS_FLTO= \
  CFLAGS_BASE2="$CFLAGS_BASE2" CXXFLAGS_BASE2="$CXXFLAGS_BASE2" \
  MY_LIBS="_o/sysinfo_shim.o" \
  LIB2="$LINK_FLAGS"

# package outputs: rename to canonical names
mkdir -p "$OUT"
cp _o/$BUNDLE "$OUT/$BUNDLE.js"
cp _o/$BUNDLE.wasm "$OUT/$BUNDLE.wasm"
cp "$API_SRC" "$OUT/7zz-api.js"
cp "$SRC/COPYING" "$OUT/LICENSE" 2>/dev/null || true
echo "== done: $OUT/$BUNDLE.js + $OUT/$BUNDLE.wasm"
