#!/bin/sh
# Builds release/Branchline Native.app, signed for this Mac only.
#   bundle.sh                    an ad-hoc signature, which also turns updates off
#   bundle.sh --sign IDENTITY    a Developer ID signature and the zip a release needs
# BRANCHLINE_DB names a Blood database to build with, BRANCHLINE_BINARY a program already built,
# BRANCHLINE_ICON another icon.png.
set -eu
here=$(cd "$(dirname "$0")" && pwd); cd "$here"
export PATH="$HOME/.blood/bin:$PATH"
identity=-
[ "${1:-}" = --sign ] && identity=${2:?a signing identity}
version=$(sed -n 's/^ *version: "\(.*\)"/\1/p' package.blood)
[ -n "$version" ] || { echo "package.blood has no version" >&2; exit 1; }
icon=${BRANCHLINE_ICON:-$here/../assets/icon.png}

work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
app="$work/Branchline Native.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$work/Branchline.iconset"

# The icon is drawn while the program builds.
(for size in 16 32 128 256 512; do
   sips -z $size $size "$icon" --out "$work/Branchline.iconset/icon_${size}x$size.png" > /dev/null
   sips -z $((size * 2)) $((size * 2)) "$icon" --out "$work/Branchline.iconset/icon_${size}x$size@2x.png" > /dev/null
 done
 iconutil -c icns "$work/Branchline.iconset" -o "$app/Contents/Resources/Branchline.icns") & drawing=$!

if [ -n "${BRANCHLINE_BINARY:-}" ]; then cp "$BRANCHLINE_BINARY" "$app/Contents/MacOS/branchline"
else blood ${BRANCHLINE_DB:+--db "$BRANCHLINE_DB"} build branchline.main -o "$app/Contents/MacOS/branchline"; fi
wait $drawing

cp Info.plist "$app/Contents/Info.plist"
cp -R licenses "$app/Contents/Resources/licenses"
for key in CFBundleShortVersionString CFBundleVersion; do plutil -replace $key -string "$version" "$app/Contents/Info.plist"; done
plutil -lint -s "$app/Contents/Info.plist"

if [ "$identity" = - ]; then codesign --force --sign - "$app"
else codesign --force --options runtime --timestamp --sign "$identity" "$app"; fi
codesign --verify --strict "$app"

# Built aside and moved in whole, so a failed build leaves the last good one. Spotlight stays out,
# so a build doesn't become an app the Mac offers for opening folders.
mkdir -p release; touch release/.metadata_never_index
rm -rf "release/Branchline Native.app"
mv "$app" "release/Branchline Native.app"
if [ "$identity" != - ]; then
  chip=$(lipo -archs "release/Branchline Native.app/Contents/MacOS/branchline")
  [ "$chip" = arm64 ] || chip=universal
  ditto -c -k --keepParent "release/Branchline Native.app" "release/Branchline-Native-$version-$chip.zip"
fi
du -sh "release/Branchline Native.app"
