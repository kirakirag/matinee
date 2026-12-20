#!/bin/bash
# Builds Matinee/Matinee/Runtime.bundle: relocatable CPython with pinned yt-dlp, Deno, and the worker
# script, every Mach-O file signed. Pins and hashes live in runtime.lock and runtime-requirements.txt.
# Usage: Scripts/fetch_runtime.sh [codesign identity]   (default "-": ad hoc)
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/runtime.lock
source Scripts/build-common.sh

IDENTITY="${1:--}"
CHILD_ENTITLEMENTS=Matinee/Child.entitlements

fetch "$PYTHON_URL" python.tar.gz "$PYTHON_SHA256"
fetch "$DENO_URL" deno.zip "$DENO_SHA256"

# A failed wheel install or signing step should leave the last working runtime in place.
stage_directory Matinee/Matinee/Runtime.bundle
mkdir -p "$OUT"
tar -xzf "$CACHE/python.tar.gz" -C "$OUT"      # -> python/
unzip -q "$CACHE/deno.zip" -d "$OUT"            # -> deno
PY="$OUT/python/bin/python3"

"$PY" -I -m pip install --quiet --disable-pip-version-check --no-deps --require-hashes --no-compile \
    --only-binary=:all: -r Scripts/runtime-requirements.txt
# Bytecode records its source path: strip this checkout's location so the app doesn't carry the builder's home folder.
"$PY" -I -m compileall -q -f -s "$OUT" "$OUT/python/lib"
# pip's console scripts start with an absolute shebang into this checkout; the app only runs python3.
for script in "$OUT"/python/bin/*; do
    if [ -f "$script" ] && head -c 1024 "$script" | grep -aFq "#!$PWD/"; then rm -f "$script"; fi
done

LIB="$OUT/python/lib/python3.13"
rm -rf "$LIB"/site-packages/pip "$LIB"/site-packages/pip-* "$LIB/ensurepip" "$LIB/idlelib" "$OUT"/python/bin/pip*
cp Matinee/Worker/matinee_worker.py "$OUT/"

# Libraries first, then the two executables with the child entitlements (sandbox + inherit).
find "$OUT" -type f -exec file -N {} + | sed -n 's/: Mach-O.*$//p' | while IFS= read -r f; do
    if [ "$f" != "$OUT/deno" ] && [ "$f" != "$OUT/python/bin/python3.13" ]; then
        codesign --force --sign "$IDENTITY" "$f"
    fi
done
codesign --force --sign "$IDENTITY" --entitlements "$CHILD_ENTITLEMENTS" "$OUT/python/bin/python3.13"
codesign --force --sign "$IDENTITY" --entitlements "$CHILD_ENTITLEMENTS" "$OUT/deno"

codesign --verify --strict "$OUT/python/bin/python3.13"
codesign --verify --strict "$OUT/deno"
publish_directory
echo "Runtime ready: Matinee/Matinee/Runtime.bundle"
