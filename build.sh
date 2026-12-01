#!/bin/sh
# Builds build/Limpet.app. Signs with an Apple Development identity when one is
# in the keychain, so the Accessibility grant survives rebuilds; otherwise
# signs ad hoc (the grant then has to be re-given after each rebuild).
set -eu
cd "$(dirname "$0")"

APP=build/Limpet.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
cp assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

xcrun swiftc -O -swift-version 5 Sources/main.swift -o "$APP/Contents/MacOS/Limpet"

IDENTITY=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
if [ -n "$IDENTITY" ] && codesign --force --sign "$IDENTITY" --identifier local.limpet "$APP" 2>/dev/null; then
	echo "Signed with Apple Development identity"
else
	codesign --force --sign - --identifier local.limpet "$APP"
	echo "Signed ad hoc"
fi
echo "Built $APP"
