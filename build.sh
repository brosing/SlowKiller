#!/bin/zsh
# Dev build: ./build.sh            -> ~/Applications/SlowKiller.app (ad-hoc signed)
set -e
cd "$(dirname "$0")"
APP="$HOME/Applications/SlowKiller.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
swiftc -O main.swift -o "$APP/Contents/MacOS/SlowKiller" -framework Cocoa
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "Built $APP"
