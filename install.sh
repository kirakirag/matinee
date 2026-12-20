#!/bin/sh
# Installs or updates Matinee from the latest GitHub release:
#   curl -fsSL https://raw.githubusercontent.com/kirakirag/matinee/main/install.sh | sh
set -eu

REPO=kirakirag/matinee
DEST=/Applications/Matinee.app
URL=https://github.com/$REPO/releases/latest/download

fail() { echo "$*" >&2; exit 1; }

case "$#:${1:-}" in
    0:) source_app= ;;
    2:--from-build) source_app=$2; [ -d "$source_app" ] || fail "Can't find the built app." ;;
    *) fail "usage: install.sh [--from-build <Matinee.app>]" ;;
esac

check_closed() {
    if pgrep -f "^$DEST/Contents/MacOS/" >/dev/null; then
        fail "Matinee is running. Quit it (⌘Q) and run this again."
    fi
}

[ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ] || fail "Matinee needs a Mac with Apple Silicon."
major=$(sw_vers -productVersion | cut -d. -f1)
[ "$major" -ge 27 ] || fail "Matinee needs macOS 27 or later."
check_closed

# Copy and verify on the destination volume. Keep the old app until the final rename succeeds.
tmp=$(mktemp -d "$(dirname "$DEST")/.matinee.XXXXXXXX")
installed=no
cleanup() {
    if [ -e "$tmp/previous" ] && [ "$installed" = no ]; then
        if [ -e "$DEST" ] || ! mv "$tmp/previous" "$DEST"; then
            echo "Recover the previous app from $tmp/previous" >&2
            return 1
        fi
    fi
    rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
app="$tmp/app/Matinee.app"
if [ -n "$source_app" ]; then
    ditto "$source_app" "$app"
else
    echo "Downloading Matinee…"
    curl -fL --progress-bar -o "$tmp/Matinee.zip" "$URL/Matinee.zip"
    curl -fsSL -o "$tmp/Matinee.zip.sha256" "$URL/Matinee.zip.sha256"
    expected=$(cut -d' ' -f1 "$tmp/Matinee.zip.sha256")
    actual=$(shasum -a 256 "$tmp/Matinee.zip" | cut -d' ' -f1)
    [ "$expected" = "$actual" ] || fail "The download doesn't match its checksum. Nothing was installed."
    ditto -x -k "$tmp/Matinee.zip" "$tmp/app"
fi

[ ! -L "$app" ] && [ -x "$app/Contents/MacOS/Matinee" ] || fail "The Matinee executable is missing. Nothing was installed."
[ "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = local.kirakirag.matinee ] ||
    fail "Unexpected app identifier. Nothing was installed."
codesign --verify --deep --strict "$app" || fail "The app's signature is broken. Nothing was installed."
check_closed
[ ! -L "$DEST" ] || fail "$DEST is a symbolic link. Nothing was installed."
if [ -e "$DEST" ]; then
    [ -x "$DEST/Contents/MacOS/Matinee" ] || fail "Unexpected item at $DEST. Nothing was installed."
    mv "$DEST" "$tmp/previous"
fi
mv "$app" "$DEST"
installed=yes
if [ -z "$source_app" ]; then echo "Installed $DEST. Open it from Launchpad or Spotlight."; fi
