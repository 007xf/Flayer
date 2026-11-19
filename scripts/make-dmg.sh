#!/bin/bash
# Make Flayer-<version>.dmg from a packaged Flayer.app.
#
#   scripts/make-dmg.sh --app PATH/Flayer.app --output DIR [--work DIR]
#
# The image holds Flayer.app and a link to /Applications. The script builds the image with hdiutil (no Finder window is
# opened), verifies it with `hdiutil verify`, mounts it read-only inside the work folder (hidden from Finder), checks that
# the application inside is identical to the one given (a manifest of file hashes, modes and link targets), checks the
# code signature of the copy, detaches the image again and prints the SHA-256 of the image. It also writes
# Flayer-<version>.dmg.sha256 and Flayer-<version>.app-manifest.txt (the file manifest) next to the image.
# Nothing is left mounted, also when a step fails.
set -euo pipefail

app=""; output=""; work=""
while [ $# -gt 0 ]; do
  case "$1" in
    --app) app="$2"; shift 2 ;;
    --output) output="$2"; shift 2 ;;
    --work) work="$2"; shift 2 ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "make-dmg: unknown argument $1" >&2; exit 2 ;;
  esac
done
[ -n "$app" ] && [ -n "$output" ] || { echo "make-dmg: --app and --output are required" >&2; exit 2; }
[ -f "$app/Contents/Info.plist" ] || { echo "make-dmg: $app is not an application bundle" >&2; exit 2; }
app="$(cd "$app" && pwd)"
mkdir -p "$output"; output="$(cd "$output" && pwd)"
[ -n "$work" ] || work="$output/.dmg-work"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
dmg="$output/Flayer-$version.dmg"
stage="$work/stage"; mnt="$work/mount"
mounted=0

cleanup() {
  status=$?
  if [ "$mounted" = 1 ]; then hdiutil detach "$mnt" -force -quiet >/dev/null 2>&1 || true; fi
  rm -rf "$work"
  if [ $status -ne 0 ]; then echo "make-dmg: failed" >&2; fi
  exit $status
}
trap cleanup EXIT

manifest() {  # file hashes, modes and link targets of a folder, one sorted line per entry
  python3 -I - "$1" <<'PY'
import hashlib, os, sys
root = sys.argv[1]
lines = []
for current, dirs, files in os.walk(root):
    for name in dirs + files:
        path = os.path.join(current, name)
        rel = os.path.relpath(path, root)
        if os.path.islink(path):
            lines.append(f"L {rel} -> {os.readlink(path)}")
        elif os.path.isfile(path):
            h = hashlib.sha256()
            with open(path, "rb") as f:
                for chunk in iter(lambda: f.read(1 << 20), b""):
                    h.update(chunk)
            lines.append(f"F {h.hexdigest()} {oct(os.stat(path).st_mode & 0o111)} {rel}")
print("\n".join(sorted(lines)))
PY
}

rm -rf "$work"; mkdir -p "$stage" "$mnt"
codesign --verify --deep --strict "$app"
ditto "$app" "$stage/Flayer.app"
ln -s /Applications "$stage/Applications"
manifest "$app" > "$work/input.manifest"
rm -f "$dmg"
hdiutil create -quiet -volname "Flayer $version" -srcfolder "$stage" -fs HFS+ -format UDZO -imagekey zlib-level=9 -ov "$dmg"
hdiutil verify -quiet "$dmg"
hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$mnt" "$dmg"
mounted=1
[ -L "$mnt/Applications" ] && [ "$(readlink "$mnt/Applications")" = "/Applications" ] || { echo "make-dmg: the Applications link is wrong" >&2; exit 1; }
entries="$(ls -1 "$mnt" | sort | tr '\n' ' ')"
[ "$entries" = "Applications Flayer.app " ] || { echo "make-dmg: unexpected content in the image: $entries" >&2; exit 1; }
manifest "$mnt/Flayer.app" > "$work/image.manifest"
cmp -s "$work/input.manifest" "$work/image.manifest" || { echo "make-dmg: the application in the image differs from the input" >&2; diff "$work/input.manifest" "$work/image.manifest" | head -20 >&2; exit 1; }
codesign --verify --deep --strict "$mnt/Flayer.app"
hdiutil detach "$mnt" -quiet
mounted=0
if mount | grep -F -q "$mnt"; then echo "make-dmg: the image is still mounted" >&2; exit 1; fi
cp "$work/input.manifest" "$output/Flayer-$version.app-manifest.txt"
sha="$(shasum -a 256 "$dmg" | awk '{print $1}')"
echo "$sha  Flayer-$version.dmg" > "$dmg.sha256"
printf '{"dmg": "%s", "sha256": "%s", "bytes": %s, "manifestEntries": %s, "verified": true}\n' "$dmg" "$sha" "$(stat -f %z "$dmg")" "$(wc -l < "$output/Flayer-$version.app-manifest.txt" | tr -d ' ')"
