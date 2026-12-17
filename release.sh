#!/bin/zsh
# Release build: universal, Developer ID signed, notarized, stapled, packaged as DMG.
#
# One-time setup:
#   1. Join the Apple Developer Program, create a "Developer ID Application" cert in Xcode
#      (Settings > Accounts > Manage Certificates).
#   2. xcrun notarytool store-credentials slowkiller-notary \
#        --apple-id <apple id> --team-id <TEAMID> --password <app-specific password>
#
# Usage:
#   SIGN_ID="Developer ID Application: Your Name (TEAMID)" ./release.sh
set -e
cd "$(dirname "$0")"
: "${SIGN_ID:?Set SIGN_ID to your 'Developer ID Application: ...' identity}"
PROFILE="${NOTARY_PROFILE:-slowkiller-notary}"
OUT="dist"; APP="$OUT/SlowKiller.app"; DMG="$OUT/SlowKiller.dmg"

rm -rf "$OUT"; mkdir -p "$APP/Contents/MacOS"
swiftc -O -target arm64-apple-macos13.0  main.swift -o "$OUT/arm64"  -framework Cocoa
swiftc -O -target x86_64-apple-macos13.0 main.swift -o "$OUT/x86_64" -framework Cocoa
lipo -create "$OUT/arm64" "$OUT/x86_64" -output "$APP/Contents/MacOS/SlowKiller"
rm "$OUT/arm64" "$OUT/x86_64"
cp Info.plist "$APP/Contents/Info.plist"

codesign --force --timestamp --options runtime --sign "$SIGN_ID" "$APP"
codesign --verify --strict --verbose=2 "$APP"

ditto -c -k --keepParent "$APP" "$OUT/SlowKiller.zip"
xcrun notarytool submit "$OUT/SlowKiller.zip" --keychain-profile "$PROFILE" --wait
xcrun stapler staple "$APP"
rm "$OUT/SlowKiller.zip"

hdiutil create -volname SlowKiller -srcfolder "$APP" -ov -format UDZO "$DMG"
codesign --force --sign "$SIGN_ID" "$DMG"
xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait
xcrun stapler staple "$DMG"
echo "Release ready: $DMG"
