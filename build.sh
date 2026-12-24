#!/bin/bash
# Builds ProjectOS.app for Apple silicon and Intel Macs. Needs Xcode or the Xcode command line tools.
#   ./build.sh            build into mac/build/ProjectOS.app
#   ./build.sh install    build, then copy the app to /Applications
set -euo pipefail
cd "$(dirname "$0")"

APP="build/ProjectOS.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/obj

for arch in arm64 x86_64; do
    swiftc -O -swift-version 5 -parse-as-library -target "$arch-apple-macos13.0" -o "build/obj/ProjectOS-$arch" Sources/*.swift
done
lipo -create build/obj/ProjectOS-arm64 build/obj/ProjectOS-x86_64 -output "$APP/Contents/MacOS/ProjectOS"
rm -rf build/obj

cp Info.plist "$APP/Contents/Info.plist"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP" >/dev/null 2>&1
echo "Built $(pwd)/$APP"

if [ "${1:-}" = "install" ]; then
    rm -rf "/Applications/ProjectOS.app"
    cp -R "$APP" "/Applications/ProjectOS.app"
    echo "Installed /Applications/ProjectOS.app"
    # The app was called FastCopy before it was renamed
    if [ -d "/Applications/FastCopy.app" ]; then
        rm -rf "/Applications/FastCopy.app"
        echo "Removed the old /Applications/FastCopy.app"
    fi
fi
