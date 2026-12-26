#!/bin/bash
set -euo pipefail
# Local opt-in only. The release script never supplies an identity.
SIGN_IDENTITY=-
if [ "$#" -ne 0 ]; then
  if [ "$#" -ne 2 ] || [ "$1" != --sign-identity ] || [ -z "$2" ] || [ "$2" = - ]; then
    echo "usage: bash scripts/build.sh [--sign-identity 'certificate name or SHA-1']" >&2
    exit 2
  fi
  SIGN_IDENTITY="$2"
fi
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="잠자기방지.app"
DIST="$ROOT/dist/$APP_NAME"
MACOS="$DIST/Contents/MacOS"
RES="$DIST/Contents/Resources"
SDK="$(xcrun --show-sdk-path)"

rm -rf "$DIST"
mkdir -p "$MACOS" "$RES" "$DIST/Contents"

swiftc -O -parse-as-library \
  -sdk "$SDK" \
  -target arm64-apple-macos12 \
  -framework AppKit -framework Foundation -framework IOKit -framework SystemConfiguration -framework CoreWLAN -framework Network -framework CoreLocation -framework LocalAuthentication \
  -Xlinker -dead_strip \
  "$ROOT"/Sources/lidguard/*.swift \
  -o "$MACOS/lidguard"

cp "$ROOT/Info.plist" "$DIST/Contents/Info.plist"
ICON_SRC="$ROOT/assets/AppIcon.icns"
if [ -f "$ICON_SRC" ]; then
  cp "$ICON_SRC" "$RES/AppIcon.icns"
fi

strip -x "$MACOS/lidguard"
xattr -cr "$DIST"
codesign --force --sign "$SIGN_IDENTITY" --timestamp=none "$DIST" >/dev/null
codesign --verify --deep --strict "$DIST"
echo "built $DIST"
