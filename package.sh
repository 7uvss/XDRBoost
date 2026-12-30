#!/bin/zsh
# GPL-3.0. See ATTRIBUTION.md for the section 7(b) notice on XDRBoost contributions.
set -euo pipefail

ROOT="${0:A:h}"
APP="$ROOT/XDRBoost.app"
OUTPUT="${1:-$ROOT/dist}"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
ARCHIVE="XDRBoost-$VERSION-macOS-arm64.zip"
STAGING="$(mktemp -d "${TMPDIR:-/tmp}/xdrboost-package.XXXXXX")"
trap 'rm -rf -- "$STAGING"' EXIT

/usr/bin/ditto -c -k --norsrc --noextattr --keepParent "$APP" "$STAGING/$ARCHIVE"
/usr/bin/ditto -x -k "$STAGING/$ARCHIVE" "$STAGING/extracted"
EXTRACTED="$STAGING/extracted/XDRBoost.app"
plutil -lint "$EXTRACTED/Contents/Info.plist"
test -s "$EXTRACTED/Contents/Resources/AppIcon.icns"
cmp "$ROOT/Info.plist" "$EXTRACTED/Contents/Info.plist"
for notice in LICENSE ATTRIBUTION.md THIRD_PARTY_NOTICES.md; do
    cmp "$ROOT/$notice" "$EXTRACTED/Contents/Resources/$notice"
done
test "$(lipo -archs "$EXTRACTED/Contents/MacOS/XDRBoost")" = arm64
codesign --verify --strict --verbose=2 "$EXTRACTED"
(cd "$STAGING" && shasum -a 256 "$ARCHIVE" > SHA256SUMS.txt)

mkdir -p "$OUTPUT"
mv -f "$STAGING/$ARCHIVE" "$STAGING/SHA256SUMS.txt" "$OUTPUT/"
echo "Packaged: $OUTPUT/$ARCHIVE"
