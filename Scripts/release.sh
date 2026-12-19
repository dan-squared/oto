#!/usr/bin/env bash
# Build an ad-hoc-signed Oto release (.app, clean .dmg, Sparkle .zip, and signed appcast).
# Unsigned/ad-hoc distribution: users drag Oto.app to Applications and run
# `xattr -cr /Applications/Oto.app` (or Open Anyway in Privacy & Security).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

BUILD="$ROOT/build/release"
UPDATES="$ROOT/updates"
SITE_APPCAST="$ROOT/site/public/appcast.xml"
mkdir -p "$BUILD" "$UPDATES"

RELEASE_SETTINGS="$(xcodebuild -project Oto.xcodeproj -scheme Oto -configuration Release -showBuildSettings 2>/dev/null || true)"
FEED_URL="${OTO_FEED_URL:-$(printf '%s\n' "$RELEASE_SETTINGS" | awk -F ' = ' '/^[[:space:]]*OTO_FEED_URL = / {print $2; exit}')}"
if [[ -z "$FEED_URL" ]]; then
  FEED_URL="$(awk '/OTO_FEED_URL = / {gsub(/[;"]/, "", $3); print $3; exit}' Oto.xcodeproj/project.pbxproj)"
fi
if [[ -z "$FEED_URL" || "$FEED_URL" == *example.com* ]]; then
  echo "ERROR: set OTO_FEED_URL to your real HTTPS appcast URL before releasing." >&2
  echo "  export OTO_FEED_URL='https://oto.dani.et/appcast.xml'" >&2
  exit 1
fi
if grep -q 'REPLACE_WITH_SPARKLE_PUBLIC_KEY' Oto/Info.plist Oto.xcodeproj/project.pbxproj; then
  echo "ERROR: SUPublicEDKey is a placeholder." >&2
  exit 1
fi

VERSION="$(printf '%s\n' "$RELEASE_SETTINGS" | awk -F ' = ' '/^[[:space:]]*MARKETING_VERSION = / {print $2; exit}')"
BUILD_NUMBER="$(printf '%s\n' "$RELEASE_SETTINGS" | awk -F ' = ' '/^[[:space:]]*CURRENT_PROJECT_VERSION = / {print $2; exit}')"
if [[ -z "$VERSION" || -z "$BUILD_NUMBER" ]]; then
  echo "ERROR: could not read Release MARKETING_VERSION / CURRENT_PROJECT_VERSION from xcodebuild." >&2
  exit 1
fi
ARCHIVE="$BUILD/Oto-$VERSION-$BUILD_NUMBER.xcarchive"
APP="$BUILD/Oto.app"
ZIP="$UPDATES/Oto-$VERSION-$BUILD_NUMBER.zip"
DMG="$BUILD/Oto-$VERSION.dmg"

echo "==> archive (ad-hoc signed, hardened runtime, feed: $FEED_URL)"
rm -rf "$ARCHIVE"
xcodebuild archive \
  -project Oto.xcodeproj -scheme Oto -configuration Release \
  -archivePath "$ARCHIVE" \
  OTO_FEED_URL="$FEED_URL" \
  DEVELOPMENT_TEAM="" \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY=- \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=YES

rm -rf "$APP"
cp -R "$ARCHIVE/Products/Applications/Oto.app" "$APP"

# Verify Info.plist baked in the real feed URL
BAKED_FEED="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$APP/Contents/Info.plist" 2>/dev/null || true)"
if [[ "$BAKED_FEED" != "$FEED_URL" ]]; then
  echo "ERROR: Info.plist SUFeedURL is '$BAKED_FEED', expected '$FEED_URL'." >&2
  exit 1
fi

echo "==> verify ad-hoc signature"
codesign --verify --deep --strict "$APP"

echo "==> build Sparkle zip (no __MACOSX)"
rm -f "$ZIP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

echo "==> build clean DMG (600x360, well-spaced left & right)"
DMG_STAGE="$BUILD/dmg-stage"
RW_DMG="$BUILD/Oto-$VERSION-rw.dmg"
rm -rf "$DMG_STAGE" "$RW_DMG" "$DMG"
mkdir -p "$DMG_STAGE"
cp -R "$APP" "$DMG_STAGE/Oto.app"
ln -s /Applications "$DMG_STAGE/Applications"

hdiutil create \
  -volname "Oto" \
  -srcfolder "$DMG_STAGE" \
  -ov -format UDRW \
  "$RW_DMG" >/dev/null

MOUNT_DIR="/Volumes/Oto"
if [[ -d "$MOUNT_DIR" ]]; then
  hdiutil detach "$MOUNT_DIR" -force >/dev/null 2>&1 || true
fi

DEVICE="$(hdiutil attach -readwrite -noverify -noautoopen "$RW_DMG" | awk '/\/Volumes\/Oto/ {print $1; exit}')"
sleep 1

# Apply clean Finder window geometry (600x360, symmetric left/right spacing)
# Falls back gracefully on headless CI where Finder UI is unavailable.
if osascript <<'EOF' 2>/dev/null; then
tell application "Finder"
  tell disk "Oto"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {240, 180, 840, 540}
    set viewOptions to the icon view options of container window
    set arrangement of viewOptions to not arranged
    set icon size of viewOptions to 112
    set text size of viewOptions to 13
    set background color of viewOptions to {65535, 65535, 65535}
    set position of item "Oto.app" of container window to {175, 165}
    set position of item "Applications" of container window to {425, 165}
    close
    open
    update without registering applications
    delay 1
    close
  end tell
end tell
EOF
  echo "    Finder layout applied (600x360, icons at 175 / 425)"
else
  echo "    (headless environment: skipped Finder window layout)"
fi

sync
sleep 2
DETACHED=0
for _ in 1 2 3 4 5; do
  if hdiutil detach "$DEVICE" >/dev/null 2>&1; then
    DETACHED=1
    break
  fi
  sleep 2
done
if [[ "$DETACHED" -ne 1 ]]; then
  hdiutil detach "$DEVICE" -force >/dev/null
fi
hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -o "$DMG" >/dev/null
rm -rf "$DMG_STAGE" "$RW_DMG"

# Sparkle appcast generation (if generate_appcast is available and not skipped)
GEN="${SPARKLE_BIN:-}/generate_appcast"
if [[ ! -x "$GEN" ]]; then
  GEN="$(find "$HOME/Library/Developer/Xcode/DerivedData" -path '*/artifacts/sparkle/Sparkle/bin/generate_appcast' -type f -print -quit 2>/dev/null || true)"
fi

if [[ "${SKIP_APPCAST:-0}" == "1" ]]; then
  echo "==> skipped appcast generation (SKIP_APPCAST=1)"
elif [[ -x "$GEN" ]]; then
  KEY_ARGS=()
  if [[ -n "${SPARKLE_KEY_FILE:-}" ]]; then
    KEY_ARGS=(--ed-key-file "$SPARKLE_KEY_FILE")
  fi
  cp "$SITE_APPCAST" "$UPDATES/appcast.xml" 2>/dev/null || true
  echo "==> generate signed appcast"
  if "$GEN" "$UPDATES" \
    --download-url-prefix "${OTO_DOWNLOAD_PREFIX:-https://oto.dani.et/updates/}" \
    --link "https://oto.dani.et" \
    -o "$SITE_APPCAST" \
    ${KEY_ARGS[@]+"${KEY_ARGS[@]}"}; then
    echo "    signed appcast written to $SITE_APPCAST"
    cp "$SITE_APPCAST" "$UPDATES/appcast.xml"
  else
    echo "ERROR: generate_appcast failed (EdDSA private key missing from Keychain/SPARKLE_KEY_FILE)." >&2
    if [[ "${ALLOW_UNSIGNED_APPCAST:-0}" != "1" ]]; then
      exit 1
    fi
  fi
else
  echo "ERROR: generate_appcast not found. Set SPARKLE_BIN or build in Xcode first." >&2
  if [[ "${ALLOW_UNSIGNED_APPCAST:-0}" != "1" ]]; then
    exit 1
  fi
fi

SITE_UPDATES="$ROOT/site/public/updates"
mkdir -p "$SITE_UPDATES"
cp "$ZIP" "$SITE_UPDATES/"
for delta in "$UPDATES"/Oto"${BUILD_NUMBER}"-*.delta; do
  if [[ -f "$delta" ]]; then
    cp "$delta" "$SITE_UPDATES/"
  fi
done

echo
echo "Release artifacts:"
echo "  app:     $APP"
echo "  dmg:     $DMG"
echo "  zip:     $ZIP"
echo "  appcast: $SITE_APPCAST"
echo "  feed:    $FEED_URL"
