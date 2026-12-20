#!/bin/bash
# Called by bundle_mpv.sh for a Homebrew library built for a newer macOS. Use the installed
# keg's source and checksum. Only the staged copy in the app bundle is replaced.
set -euo pipefail
source Scripts/build-common.sh

original=$1
output=$2
name=$(basename "$output")
keg=$(dirname "$(dirname "$original")")
formula=$(basename "$(dirname "$keg")")
recipe="$keg/.brew/$formula.rb"
case "$formula" in
    svt-av1|dav1d|harfbuzz|little-cms2|libunibreak) ;;
    *) echo "No macOS $MACOSX_DEPLOYMENT_TARGET build recipe for $name ($formula)." >&2; exit 1 ;;
esac
url=$(awk -F'"' '/^  url "/ {print $2; exit}' "$recipe")
sha=$(awk -F'"' '/^  sha256 "/ {print $2; exit}' "$recipe")
archive="sources/$(basename "$url")"
echo "Building $name for macOS $MACOSX_DEPLOYMENT_TARGET"
fetch "$url" "$archive" "$sha"

work=$(mktemp -d /tmp/matinee-dep.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir "$work/src"
tar -xf "$CACHE/$archive" -C "$work/src" --strip-components=1
(
    cd "$work"
    export CFLAGS="-O3 -ffile-prefix-map=$work=."
    export CXXFLAGS="$CFLAGS"
    export LDFLAGS="-Wl,-headerpad_max_install_names"
    case "$formula" in
        svt-av1)
            cmake -S src -B build -GNinja -DCMAKE_BUILD_TYPE=Release -DBUILD_APPS=OFF \
                -DREPRODUCIBLE_BUILDS=ON -DEXCLUDE_HASH=OFF -DSVT_AV1_LTO=OFF
            cmake --build build --target SvtAv1Enc -j 4
            cp "src/Bin/Release/$name" rebuilt ;;
        dav1d)
            meson setup build src --buildtype=release --wrap-mode=nodownload -Denable_tests=false -Denable_tools=false
            meson compile -C build -j 4
            cp "build/src/$name" rebuilt ;;
        harfbuzz)
            meson setup build src --buildtype=release --wrap-mode=nodownload --auto-features=disabled \
                -Dcoretext=enabled -Dglib=enabled -Dfreetype=enabled -Dgraphite=enabled \
                -Dtests=disabled -Dutilities=disabled -Draster=disabled -Dvector=disabled -Dgpu=disabled -Dsubset=disabled
            meson compile -C build -j 4 harfbuzz
            cp "build/src/$name" rebuilt ;;
        little-cms2|libunibreak)
            cd src
            ./configure --prefix="$work/install" --disable-static
            make -C src -j 4
            cp "src/.libs/$name" ../rebuilt ;;
    esac
)

# Catch feature or version mismatches before relinking the bundle.
nm -gUj "$original" | LC_ALL=C sort > "$work/expected"
nm -gUj "$work/rebuilt" | LC_ALL=C sort > "$work/actual"
diff -u "$work/expected" "$work/actual"
cp "$work/rebuilt" "$output"
