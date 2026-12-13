#!/usr/bin/env bash
set -euo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
PROOT_COMMIT="4ac94ecbb567608725e1d68d5ea617800a76c9c4"
TALLOC_VERSION="2.5.0"
TALLOC_SHA256="912afa237510ae542a7733998eb18a12bcda35ab6729c8e2ddb43e8d0ebab007"
SQLITE_VERSION="3540100"
SQLITE_SHA256="926ef8d3eab93fbf6e06011901273eec076b25594a4e1cdadd50c987f4f6d64e"

NDK_VERSION="29.0.14206865"
ANDROID_NDK="${ANDROID_NDK:-${ANDROID_NDK_HOME:-}}"
if [[ -z "$ANDROID_NDK" ]]; then
    SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
    if [[ -z "$SDK" ]] && command -v cmd.exe >/dev/null 2>&1 && command -v wslpath >/dev/null 2>&1; then
        LOCALAPPDATA_WIN="$(cmd.exe /c 'echo %LOCALAPPDATA%' | tr -d '\r')"
        SDK="$(wslpath -u "${LOCALAPPDATA_WIN}\\Android\\Sdk")"
    fi
    ANDROID_NDK="${SDK:+$SDK/ndk/$NDK_VERSION}"
fi

if [[ -z "$ANDROID_NDK" || ! -d "$ANDROID_NDK" ]]; then
    echo "ERROR: No se encontró Android NDK $NDK_VERSION."
    echo "Instálalo en Android Studio > SDK Manager > SDK Tools > NDK (Side by side)."
    echo "No reemplaza tu NDK 24 del proyecto: se instala en paralelo y solo compila PRoot."
    exit 1
fi

TC="$ANDROID_NDK/toolchains/llvm/prebuilt/linux-x86_64/bin"
CLANG="$TC/aarch64-linux-android24-clang"
[[ -x "$CLANG" ]] || { echo "ERROR: No existe $CLANG"; exit 1; }

for tool in git curl tar make python3; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "ERROR: Falta '$tool'. En Ubuntu/WSL: sudo apt install build-essential git curl python3"
        exit 1
    }
done

CACHE="$ROOT/.cache/abrapalabra-proot"
mkdir -p "$CACHE"
PROOT_SRC="$CACHE/proot-src"
TALLOC_SRC="$CACHE/talloc-$TALLOC_VERSION"
SQLITE_SRC="$CACHE/sqlite-autoconf-$SQLITE_VERSION"
TALLOC_BUILD="$CACHE/talloc-build"

echo "[1/6] Obteniendo PRoot DroidNative (commit fijado)..."
if [[ ! -d "$PROOT_SRC/.git" ]]; then
    git clone -q https://github.com/DroidNative/proot.git "$PROOT_SRC"
fi
git -C "$PROOT_SRC" fetch -q origin "$PROOT_COMMIT" || git -C "$PROOT_SRC" fetch -q origin
git -C "$PROOT_SRC" checkout -q --detach "$PROOT_COMMIT"

download_checked() {
    local url="$1" sha="$2" file="$3"
    if [[ ! -f "$file" ]]; then
        curl -fL --retry 3 --retry-delay 2 -o "$file" "$url"
    fi
    echo "$sha  $file" | sha256sum -c -
}

echo "[2/6] Obteniendo talloc $TALLOC_VERSION..."
if [[ ! -d "$TALLOC_SRC" ]]; then
    TALLOC_TGZ="$CACHE/talloc-$TALLOC_VERSION.tar.gz"
    download_checked \
        "https://www.samba.org/ftp/talloc/talloc-$TALLOC_VERSION.tar.gz" \
        "$TALLOC_SHA256" "$TALLOC_TGZ"
    tar -xzf "$TALLOC_TGZ" -C "$CACHE"
fi

echo "[3/6] Obteniendo SQLite $SQLITE_VERSION..."
if [[ ! -d "$SQLITE_SRC" ]]; then
    SQLITE_TGZ="$CACHE/sqlite-autoconf-$SQLITE_VERSION.tar.gz"
    download_checked \
        "https://www.sqlite.org/2026/sqlite-autoconf-$SQLITE_VERSION.tar.gz" \
        "$SQLITE_SHA256" "$SQLITE_TGZ"
    tar -xzf "$SQLITE_TGZ" -C "$CACHE"
fi

echo "[4/6] Compilando talloc estático para ARM64 Android..."
rm -rf "$TALLOC_BUILD"
mkdir -p "$TALLOC_BUILD/include"
cp "$TALLOC_SRC/talloc.h" "$TALLOC_BUILD/include/"

cat > "$TALLOC_BUILD/replace_min.c" <<'C'
/* The one libreplace symbol talloc.c needs on bionic */
#include <string.h>
void *rep_memset_explicit(void *block, int c, size_t size)
{
    void *ptr = memset(block, c, size);
    __asm__ volatile("" : : "r"(block) : "memory");
    return ptr;
}
C

"$CLANG" -c -O2 -fPIC -D_GNU_SOURCE -D__STDC_WANT_LIB_EXT1__=1 \
    -I"$TALLOC_BUILD/include" -I"$TALLOC_SRC/lib/replace" -I"$TALLOC_SRC" \
    "$TALLOC_SRC/talloc.c" -o "$TALLOC_BUILD/talloc.o"
"$CLANG" -c -O2 -fPIC "$TALLOC_BUILD/replace_min.c" \
    -o "$TALLOC_BUILD/replace_min.o"
"$TC/llvm-ar" rcs "$TALLOC_BUILD/libtalloc.a" \
    "$TALLOC_BUILD/talloc.o" "$TALLOC_BUILD/replace_min.o"

echo "[5/6] Compilando PRoot con el parche execmod de DroidNative..."
git -C "$PROOT_SRC" clean -q -fdx
VERSION="dn-${PROOT_COMMIT:0:12}"
JOBS="$(nproc)"

CPPFLAGS="-I$TALLOC_BUILD/include -DARG_MAX=131072 -DVERSION=\\\"$VERSION\\\"" \
LDFLAGS="-L$TALLOC_BUILD -Wl,-z,max-page-size=16384" \
make -s -C "$PROOT_SRC/src" -j"$JOBS" proot \
    CC="$CLANG" \
    STRIP="$TC/llvm-strip" \
    OBJCOPY="$TC/llvm-objcopy" \
    OBJDUMP="$TC/llvm-objdump" \
    PROOT_UNBUNDLE_LOADER=/nonexistent \
    SQLITE_DIR="$SQLITE_SRC"

PROOT_BIN="$PROOT_SRC/src/proot"
LOADER_BIN="$PROOT_SRC/src/loader/loader"
[[ -f "$PROOT_BIN" ]] || { echo "ERROR: No se generó src/proot"; exit 1; }
[[ -f "$LOADER_BIN" ]] || { echo "ERROR: No se generó src/loader/loader"; exit 1; }

echo "[6/6] Instalando binarios y verificando ELF 16 KB..."
OUT="$ROOT/app/src/main/jniLibs/arm64-v8a"
mkdir -p "$OUT"
"$TC/llvm-strip" -o "$OUT/libproot.so" "$PROOT_BIN"
cp "$LOADER_BIN" "$OUT/libproot-loader.so"
chmod 755 "$OUT/libproot.so" "$OUT/libproot-loader.so"

"$TC/llvm-readelf" -h "$OUT/libproot.so" > "$CACHE/libproot-elf-header.txt"
"$TC/llvm-readelf" -lW "$OUT/libproot.so" > "$CACHE/libproot-elf-program-headers.txt"
"$TC/llvm-readelf" -h "$OUT/libproot-loader.so" > "$CACHE/libproot-loader-elf-header.txt"
"$TC/llvm-readelf" -lW "$OUT/libproot-loader.so" > "$CACHE/libproot-loader-elf-program-headers.txt"

python3 - "$TC/llvm-readelf" "$OUT/libproot.so" "$OUT/libproot-loader.so" <<'PY'
import re, subprocess, sys
readelf = sys.argv[1]
for path in sys.argv[2:]:
    text = subprocess.check_output([readelf, "-lW", path], text=True)
    aligns = [int(x, 16) for x in re.findall(
        r"^\s*LOAD\s+.*\s+(0x[0-9a-fA-F]+)\s*$", text, re.M)]
    if not aligns:
        raise SystemExit(f"ERROR: No se pudieron leer segmentos LOAD de {path}")
    if min(aligns) < 0x4000:
        raise SystemExit(f"ERROR: {path} tiene un LOAD inferior a 16 KB: {aligns}")
    print(f"OK 16 KB: {path} LOAD alignments = {[hex(x) for x in aligns]}")
PY

DIST="$ROOT/dist"
mkdir -p "$DIST/proot-artifact/jniLibs/arm64-v8a"
cp "$OUT/libproot.so" "$OUT/libproot-loader.so" "$DIST/proot-artifact/jniLibs/arm64-v8a/"
python3 - "$DIST/proot-artifact" "$DIST/proot-arm64-v8a.zip" <<'PY'
import pathlib, sys, zipfile
src = pathlib.Path(sys.argv[1])
dst = pathlib.Path(sys.argv[2])
with zipfile.ZipFile(dst, "w", zipfile.ZIP_DEFLATED) as z:
    for p in src.rglob("*"):
        if p.is_file():
            z.write(p, p.relative_to(src).as_posix())
print(dst)
PY

echo
echo "PRoot listo:"
echo "  $OUT/libproot.so"
echo "  $OUT/libproot-loader.so"
echo "Artefacto:"
echo "  $DIST/proot-arm64-v8a.zip"
echo "Commit: $PROOT_COMMIT"
echo "No se modificó el NDK 24 configurado en app/build.gradle."
