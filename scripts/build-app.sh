#!/bin/sh
# Assemble briarWM.app from a release build. Run through `make app`.
#   VERSION   marketing version for Info.plist (default 0.1.0)
#   IDENTITY  code-signing certificate name (default briarWM-dev, see make-cert.sh)
set -eu
cd "$(dirname "$0")/.."

VERSION=${VERSION:-0.1.0}
IDENTITY=${IDENTITY:-briarWM-dev}
APP=.build/briarWM.app
WORK=.build/app-work

swift build -c release
BIN=$(swift build -c release --show-bin-path)/briarWM

rm -rf "$APP" "$WORK"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$WORK"
cp "$BIN" "$APP/Contents/MacOS/briarWM"

cp scripts/Info.plist "$APP/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$(git rev-list --count HEAD 2>/dev/null || echo 1)" "$APP/Contents/Info.plist"

swiftc -parse-as-library -o "$WORK/render-icon" scripts/render-icon.swift Sources/briarWM/App/BrandMark.swift
"$WORK/render-icon" "$WORK/briarWM.iconset"
iconutil -c icns -o "$APP/Contents/Resources/briarWM.icns" "$WORK/briarWM.iconset"
rm -rf "$WORK"

# macOS ties the Accessibility grant to the signature. With a certificate that is the same on
# every build. Without one it is the hash of the binary, so each rebuild needs a new grant.
if security find-identity -p codesigning | grep -qF "\"$IDENTITY\""; then
    codesign --force --sign "$IDENTITY" "$APP"
    echo "built $APP, signed with $IDENTITY"
else
    codesign --force --sign - "$APP"
    echo "built $APP without a certificate: every rebuild will need a new Accessibility grant."
    echo "Run 'make cert' once to stop that."
fi
