#!/bin/sh
# VideoLAN's binary and checksum from the MobileVLCKit 3.7.5 podspec.
set -eu
cd "$(dirname "$0")/.."
mkdir -p Vendor
if test -f Vendor/MobileVLCKit.xcframework/Info.plist; then exit 0; fi
work=$(mktemp -d "${TMPDIR:-/tmp}/pov-vlc.XXXXXX")
trap 'rm -rf "$work"' EXIT
archive="$work/vlc.tar.xz"
curl --fail --location --retry 3 --output "$archive" https://download.videolan.org/pub/cocoapods/prod/MobileVLCKit-3.7.5-a213fd11-6de05adc.tar.xz
echo "a76f7a6cfcde4209b56f943e6e18400659d8a7a93ff482f8b1d059468d11e6be  $archive" | shasum -a 256 -c -
tar -xf "$archive" -C "$work"
framework=$(find "$work" -type d -name MobileVLCKit.xcframework -prune | head -1)
test -f "$framework/Info.plist"
mv "$framework" Vendor/MobileVLCKit.xcframework
