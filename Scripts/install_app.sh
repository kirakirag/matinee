#!/bin/bash
# Builds a Release Matinee, re-signs it inside out with "Matinee Local Signing" and installs it in /Applications.
# With --release it writes dist/Matinee.zip and dist/Matinee.zip.sha256 for a GitHub release instead of installing.
# --check builds and verifies the same bundle ad hoc without installing or publishing it.
# Requires Runtime.bundle and Mpv.bundle with bin/ffmpeg. A release needs Scripts/make_signing_identity.sh first.
set -euo pipefail
cd "$(dirname "$0")/.."

IDENTITY="Matinee Local Signing"
DEST=/Applications/Matinee.app
CHILD=Matinee/Child.entitlements
APP_ENTITLEMENTS=Scripts/Matinee.release.entitlements
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
build_dir=build/install
case "$#:${1:-}" in
    0:) mode=install ;;
    1:--release) mode=release ;;
    1:--check) mode=check; build_dir=build/check; IDENTITY=- ;;
    *) echo "usage: Scripts/install_app.sh [--check | --release]" >&2; exit 2 ;;
esac

# 1. Replacing a running app would leave it with a half-swapped bundle.
if [ "$mode" = install ] && pgrep -f "^$DEST/Contents/MacOS/" >/dev/null; then
    echo "Matinee is running from $DEST: quit it first." >&2
    exit 1
fi

# 2. The worker the build bundles must be the one in git.
if ! cmp -s Matinee/Worker/matinee_worker.py Matinee/Matinee/Runtime.bundle/matinee_worker.py; then
    cp Matinee/Worker/matinee_worker.py Matinee/Matinee/Runtime.bundle/
fi
[ -x Matinee/Matinee/Mpv.bundle/bin/ffmpeg ] || { echo "Mpv.bundle/bin/ffmpeg is missing: run Scripts/bundle_ffmpeg.sh." >&2; exit 1; }

# 3. Build.
mkdir -p build
echo "Building Release (log: $build_dir.log)…"
# Compilers record source paths (#file, __FILE__, debug info): map this checkout to "." and strip the binary's debug
# map, so the app doesn't carry the builder's home folder. The dSYM keeps the symbols.
map="$PWD"
if ! xcodebuild -project Matinee/Matinee.xcodeproj -scheme Matinee -configuration Release \
        -destination 'platform=macOS,arch=arm64' -derivedDataPath "$build_dir" ARCHS=arm64 CODE_SIGN_IDENTITY=- \
        OTHER_SWIFT_FLAGS="\$(inherited) -file-prefix-map $map=." \
        OTHER_CFLAGS="\$(inherited) -ffile-prefix-map=$map=." \
        DEPLOYMENT_POSTPROCESSING=YES STRIP_INSTALLED_PRODUCT=YES \
        build >"$build_dir.log" 2>&1; then
    tail -20 "$build_dir.log" >&2
    exit 1
fi
product=$build_dir/Build/Products/Release/Matinee.app

# 4. Stage and re-sign inside out: helpers first, the app last.
if [ "$mode" != check ] && [[ "$(security find-identity -p codesigning)" != *"\"$IDENTITY\""* ]]; then
    # An ad hoc signature changes with every build, and macOS would then keep each new release out of the sandbox
    # container the previous one made.
    [ "$mode" = release ] && { echo "\"$IDENTITY\" not found: run Scripts/make_signing_identity.sh first." >&2; exit 1; }
    echo "warning: \"$IDENTITY\" not found (run Scripts/make_signing_identity.sh); signing ad hoc." >&2
    IDENTITY=-
fi
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
ditto "$product" "$stage/Matinee.app"
app="$stage/Matinee.app"
# Batch file inspection. The runtime alone has thousands of Python source and bytecode files.
find "$app/Contents/Resources" -path '*.bundle/*' -type f -exec file -N {} + |
    sed -n 's/: Mach-O.*$//p' > "$stage/binaries"
binaries=()
while IFS= read -r f; do
    binaries+=("$f")
    case "$(basename "$f")" in
        python3.13 | deno | ffmpeg) codesign --force --sign "$IDENTITY" --entitlements "$CHILD" "$f" ;;   # sandboxed children
        *) codesign --force --sign "$IDENTITY" "$f" ;;
    esac
done < "$stage/binaries"
# Hardened runtime on the app, so DYLD_* variables can't inject code into it. The helpers stay as they are: Deno's
# V8 needs JIT, which the hardened runtime would forbid, and the app sandbox already contains them.
codesign --force --sign "$IDENTITY" --options runtime --entitlements "$APP_ENTITLEMENTS" "$app"

# 5. Verify.
codesign --verify --deep --strict "$app"
for helper in Runtime.bundle/python/bin/python3.13 Runtime.bundle/deno Mpv.bundle/bin/ffmpeg; do
    binary="$app/Contents/Resources/$helper"
    codesign --verify --strict "$binary"
    child=$(codesign -d --entitlements - "$binary" 2>/dev/null)
    if [[ "$child" != *com.apple.security.inherit* || "$child" != *com.apple.security.app-sandbox* ]]; then
        echo "$helper lacks sandbox inheritance." >&2
        exit 1
    fi
done
entitlements=$(codesign -d --entitlements - "$app" 2>/dev/null)
for forbidden in get-task-allow allow-dyld-environment-variables allow-jit allow-unsigned-executable-memory; do
    if [[ "$entitlements" == *"$forbidden"* ]]; then
        echo "The staged app has $forbidden." >&2
        exit 1
    fi
done
for required in app-sandbox network.client network.server assets.movies.read-write files.user-selected.read-only; do
    if [[ "$entitlements" != *"com.apple.security.$required"* ]]; then
        echo "The staged app lacks com.apple.security.$required." >&2
        exit 1
    fi
done
details=$(codesign -d --verbose=2 "$app" 2>&1)
if [[ "$details" != *"flags="*runtime* ]]; then
    echo "The staged app is not signed with the hardened runtime." >&2
    exit 1
fi
# Nothing may carry the builder's home folder (e.g. __pycache__ written by a Python that imported from the bundle).
if leaks=$(LC_ALL=C grep -rlaF "$HOME/" "$app"); then
    echo "These files contain $HOME/ (delete them from the bundle):" >&2
    echo "$leaks" | sed "s#^$app/##" >&2
    exit 1
fi

# Homebrew can build a library against a newer macOS than the app. Surface those before distribution.
target=$(plutil -extract LSMinimumSystemVersion raw "$app/Contents/Info.plist")
otool -l "${binaries[@]}" | awk -v target="$target" -f Scripts/macos-targets.awk >&2

# 6. Package, check or install.
if [ "$mode" = check ]; then
    echo "Verified Matinee.app (ad hoc). Nothing was installed or published."
    exit 0
fi
if [ "$mode" = release ]; then
    mkdir -p dist
    # Keep executable modes and symlinks. Omit local owner IDs, extra timestamps and Finder metadata.
    (
        cd "$stage"
        unset ZIPOPT
        TZ=UTC /usr/bin/zip -q -X -y -r Matinee.zip Matinee.app
        shasum -a 256 Matinee.zip >Matinee.zip.sha256
    )
    mv -f "$stage/Matinee.zip" "$stage/Matinee.zip.sha256" dist/
    echo "Wrote dist/Matinee.zip and dist/Matinee.zip.sha256 (signed with $IDENTITY)"
    exit 0
fi
sh install.sh --from-build "$app"
echo "Installed $DEST (signed with $IDENTITY)"
