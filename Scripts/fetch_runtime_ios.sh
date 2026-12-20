#!/bin/bash
# Builds Matinee/iOSRuntime for the iOS app: CPython's Python.xcframework and the pure-Python wheels of yt-dlp and
# its dependencies, unpacked into app_packages. Pins and hashes live in runtime.lock and runtime-requirements.txt.
# The app's "Embed Python" build phase copies both into the app, with the worker scripts from Matinee/Worker.
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/runtime.lock
source Scripts/build-common.sh

fetch "$PYTHON_IOS_URL" python-ios.tar.gz "$PYTHON_IOS_SHA256"
fetch "$PYTHON_URL" python.tar.gz "$PYTHON_SHA256"
wheels=()
for project in "${IOS_PROJECTS[@]}"; do
    read -r pin hash < <(awk -F'==| --hash=sha256:' -v project="$project" '$1 == project { print $2, $3 }' Scripts/runtime-requirements.txt)
    if [ "$project" = charset_normalizer ]; then hash=$IOS_CHARSET_NORMALIZER_SHA256; fi
    wheel="$project-$pin-py3-none-any.whl"
    fetch "https://files.pythonhosted.org/packages/py3/${project:0:1}/$project/$wheel" "wheels/$wheel" "$hash"
    wheels+=("$wheel")
done

# Stage the whole runtime before replacing a previous working copy.
stage_directory Matinee/iOSRuntime
mkdir -p "$OUT/app_packages"
tar -xzf "$CACHE/python-ios.tar.gz" -C "$OUT" Python.xcframework
# Parts of the standard library the worker never imports (the tests alone are 72 MB).
for dir in test idlelib turtledemo tkinter ensurepip; do
    rm -rf "$OUT/Python.xcframework/lib/python3.13/$dir"
done
for wheel in "${wheels[@]}"; do
    unzip -q "$CACHE/wheels/$wheel" -d "$OUT/app_packages"
done
# Only the packages: console scripts and their launchers aren't used.
rm -rf "$OUT"/app_packages/bin "$OUT"/app_packages/share "$OUT"/app_packages/*.data
if [ -n "$(find "$OUT/app_packages" -name '*.so' -print -quit)" ]; then
    echo "error: a wheel brought compiled code; iOS needs it as a framework" >&2
    exit 1
fi

# The app bundle is read-only, so Python can't cache bytecode there: compile it now, with the Mac runtime's
# CPython (the same 3.13 release). unchecked-hash: the .pyc files are used without comparing source timestamps.
HOST=$WORK/host
mkdir -p "$HOST"
tar -xzf "$CACHE/python.tar.gz" -C "$HOST"
for dir in "$OUT/Python.xcframework/lib/python3.13" "$OUT/app_packages"; do
    # -s: bytecode records its source path; strip this checkout's location.
    "$HOST/python/bin/python3" -I -m compileall -q -j 0 -s "$dir" --invalidation-mode unchecked-hash "$dir" > /dev/null
done
publish_directory
echo "iOS runtime ready: Matinee/iOSRuntime"
