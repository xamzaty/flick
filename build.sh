#!/bin/sh
# Builds Flick.app and installs it to ~/Applications.
set -e
cd "$(dirname "$0")"
APP=build/Flick.app
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
swiftc -O main.swift -o "$APP/Contents/MacOS/Flick"
mkdir -p "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/"
cp AppIcon.icns "$APP/Contents/Resources/"
# IDENTITY="Apple Development: Name (TEAMID)" gives a stable signature, which keeps the Accessibility grant across rebuilds.
# The default ad-hoc signature changes on every build, so macOS asks for the permission again.
codesign --force -s "${IDENTITY:--}" "$APP"
"$APP/Contents/MacOS/Flick" --selftest
mkdir -p ~/Applications
pkill -x Flick || true
rm -rf ~/Applications/Flick.app && cp -R "$APP" ~/Applications/
echo "installed: ~/Applications/Flick.app"
open ~/Applications/Flick.app
