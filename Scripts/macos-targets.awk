# otool -l <binaries> | awk -v target=27.0 -f Scripts/macos-targets.awk
function newer(version, a, b, i) {
    split(version, a, "."); split(target, b, ".")
    for (i = 1; i <= 3; i++) if (a[i]+0 != b[i]+0) return a[i]+0 > b[i]+0
    return 0
}
/:$/ { name = $0; sub(/^.*\//, "", name); sub(/:$/, "", name) }
$1 == "minos" && newer($2) { print "warning: " name " targets macOS " $2 ", above the app target " target }
