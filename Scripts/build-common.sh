# Shared by the runtime and media builds, run from the project root.
CACHE=Runtime-cache

# Build on the destination volume. Keep the previous directory until the new one is in place.
stage_directory() {
    destination=$1
    mkdir -p "$(dirname "$destination")"
    WORK=$(mktemp -d "$(dirname "$destination")/.stage.XXXXXXXX")
    OUT="$WORK/$(basename "$destination")"
    trap cleanup_stage EXIT
    trap 'exit 1' HUP INT TERM
}

cleanup_stage() {
    if [ -e "$WORK/previous" ] && [ ! -e "$destination" ]; then
        mv "$WORK/previous" "$destination" || { echo "Recover $destination from $WORK/previous" >&2; return 1; }
    fi
    rm -rf "$WORK"
}

publish_directory() {
    if [ -e "$destination" ]; then mv "$destination" "$WORK/previous"; fi
    mv "$OUT" "$destination"
}

# Verify cached files too. A failed transfer or a bad checksum must never replace a good runtime.
fetch() {
    local url=$1 file="$CACHE/$2" sha=$3 temp
    if [[ ! $sha =~ ^[0-9a-f]{64}$ ]]; then
        echo "error: missing or invalid SHA-256 for $2" >&2
        return 1
    fi
    if [ ! -f "$file" ]; then
        mkdir -p "$(dirname "$file")"
        temp=$(mktemp "$file.XXXXXXXX")
        if curl -fL --retry 3 -o "$temp" "$url" && echo "$sha  $temp" | shasum -a 256 -c -; then
            mv "$temp" "$file"
        else
            rm -f "$temp"
            return 1
        fi
    else
        echo "$sha  $file" | shasum -a 256 -c -
    fi
}
