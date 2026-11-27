#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
./scripts/fetch-vlckit.sh
xcodebuild -project 'POV Monitor.xcodeproj' -target POVMonitor -configuration Release \
    -sdk iphoneos ARCHS=arm64 SYMROOT="$PWD/.build/signed-products" \
    OBJROOT="$PWD/.build/signed-intermediates" build
app=.build/signed-products/Release-iphoneos/POVMonitor.app
version=$(plutil -extract CFBundleShortVersionString raw "$app/Info.plist")
mkdir -p Dist
work=$(mktemp -d "$PWD/.build/ipa.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir "$work/Payload"
ditto --norsrc --noextattr "$app" "$work/Payload/POVMonitor.app"
codesign --verify --deep --strict "$work/Payload/POVMonitor.app"
ditto -c -k --norsrc --noextattr --keepParent "$work/Payload" "$work/POV-Monitor.ipa"
unzip -tq "$work/POV-Monitor.ipa"
mv "$work/POV-Monitor.ipa" "Dist/POV-Monitor-$version.ipa"
echo "Dist/POV-Monitor-$version.ipa"
