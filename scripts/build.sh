#!/usr/bin/env bash
set -euo pipefail

root=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
source "$root/versions.env"

for tool in cmake git ninja python3 readelf file; do
	command -v "$tool" >/dev/null || {
		printf 'error: this build script requires '\''%s'\''\n' "$tool" >&2
		exit 1
	}
done

baseline=$(sed -n 's/^[[:space:]]*"builtin-baseline":[[:space:]]*"\([0-9a-f]\{40\}\)".*/\1/p' "$root/vcpkg.json")
if [[ "$baseline" != "$VCPKG_COMMIT" ]]; then
	echo 'error: vcpkg.json builtin-baseline and VCPKG_COMMIT differ' >&2
	exit 1
fi

deps="$root/.deps"
build="$root/build"
install="$root/artifacts/install"
stage="$root/artifacts/stage"
mkdir -p "$deps" "$root/artifacts"

checkout_commit() {
	local dir=$1 repo=$2 commit=$3

	if [[ ! -d "$dir/.git" ]]; then
		rm -rf "$dir"
		git init -q "$dir"
		git -C "$dir" remote add origin "$repo"
	fi

	if ! git -C "$dir" cat-file -e "$commit^{commit}" 2>/dev/null; then
		git -C "$dir" fetch --depth=1 origin "$commit"
	fi

	git -C "$dir" checkout -q --detach "$commit"
	git -C "$dir" reset -q --hard "$commit"
	git -C "$dir" clean -q -ffd
}

checkout_commit "$deps/freetype" "$FREETYPE_REPO" "$FREETYPE_COMMIT"
checkout_commit "$deps/vcpkg" "$VCPKG_REPO" "$VCPKG_COMMIT"

"$deps/vcpkg/bootstrap-vcpkg.sh" -disableMetrics

rm -rf "$build" "$install" "$stage"

triplet="arm64-linux-static-deps"
cmake \
	-S "$deps/freetype" \
	-B "$build" \
	-G Ninja \
	-DCMAKE_BUILD_TYPE=Release \
	-DCMAKE_INSTALL_PREFIX="$install" \
	-DCMAKE_INSTALL_LIBDIR=lib \
	-DBUILD_SHARED_LIBS=ON \
	-DFT_REQUIRE_PNG=ON \
	-DCMAKE_DISABLE_FIND_PACKAGE_HarfBuzz=ON \
	-DCMAKE_DISABLE_FIND_PACKAGE_BZip2=ON \
	-DCMAKE_DISABLE_FIND_PACKAGE_BrotliDec=ON \
	-DVCPKG_TARGET_TRIPLET="$triplet" \
	-DVCPKG_OVERLAY_TRIPLETS="$root/triplets" \
	-DVCPKG_MANIFEST_DIR="$root" \
	-DCMAKE_TOOLCHAIN_FILE="$deps/vcpkg/scripts/buildsystems/vcpkg.cmake"

cmake --build "$build" --parallel
cmake --install "$build"

src="$install/lib/libfreetype.so"
dst="$stage/runtimes/linux-arm64/native/libfreetype.so"
mkdir -p "$(dirname "$dst")"
cp -L "$src" "$dst"

file "$dst"
readelf -h "$dst" | grep -q 'Machine:.*AArch64'

mapfile -t needed < <(readelf -d "$dst" | sed -n 's/.*Shared library: \[\([^]]*\)\].*/\1/p')
echo 'DT_NEEDED:'
printf '  %s\n' "${needed[@]}"

have_libc=false
for lib in "${needed[@]}"; do
	case "$lib" in
		libc.so.6)
			have_libc=true
			;;
		libm.so.6)
			;;
		ld-linux-aarch64.so.1)
			;;
		*)
			printf 'error: unexpected libfreetype.so DT_NEEDED dependency: %s\n' "$lib" >&2
			exit 1
			;;
	esac
done
if [[ "$have_libc" != true ]]; then
	echo 'error: expected libfreetype.so to have a DT_NEEDED dependency on libc.so.6' >&2
	exit 1
fi

if readelf -d "$dst" | grep -Eq '\((RPATH|RUNPATH)\)'; then
	echo 'error: unexpected RPATH/RUNPATH in libfreetype.so' >&2
	exit 1
fi

python3 - "$dst" <<'PY'
import ctypes
import pathlib
import sys

path = pathlib.Path(sys.argv[1]).resolve()
freetype = ctypes.CDLL(str(path))
handle = ctypes.c_void_p()
freetype.FT_Init_FreeType.argtypes = [ctypes.POINTER(ctypes.c_void_p)]
freetype.FT_Init_FreeType.restype = ctypes.c_int
freetype.FT_Done_FreeType.argtypes = [ctypes.c_void_p]
freetype.FT_Done_FreeType.restype = ctypes.c_int

error = freetype.FT_Init_FreeType(ctypes.byref(handle))
if error != 0 or not handle.value:
	raise SystemExit(f"FT_Init_FreeType: {error}")
error = freetype.FT_Done_FreeType(handle)
if error != 0:
	raise SystemExit(f"FT_Done_FreeType: {error}")
print("freetype loaded and shut down successfully")
PY

printf 'staged: %s\n' "$dst"

license="$stage/LICENSE.txt"
{
	cat <<'EOF'
Licensing/copyright information
===============================

This package contains a binary assembled from components distributed under
the following licenses:

- FreeType: FreeType License (FTL)
- libpng: PNG Reference Library version 2 license
- zlib: zlib License

This software is based in part on the work of the FreeType Team.


FreeType License (FTL)
======================

EOF

	cat "$root/external/FTL.TXT"

	cat <<'EOF'


PNG Reference Library version 2 license
=======================================

EOF

	cat "$build/vcpkg_installed/$triplet/share/libpng/copyright"

	cat <<'EOF'


zlib License
============

EOF

	cat "$build/vcpkg_installed/$triplet/share/zlib/copyright"
} > "$license"
