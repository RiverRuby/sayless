#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST_DIR="$HOME/Applications"
APP_NAME="sayless dev.app"
DEST="$DEST_DIR/$APP_NAME"
BUNDLE_ID="com.sayless.app.dev"
SIGN_IDENTITY="${SAYLESS_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -n 1)}"
CONFIG="release"
OPEN=0

for arg in "$@"; do
  case "$arg" in
    --debug) CONFIG="debug" ;;
    --open) OPEN=1 ;;
    *) echo "Unknown option: $arg" >&2; exit 2 ;;
  esac
done

echo "Building Swift package ($CONFIG)..."
swift build --package-path "$REPO_ROOT/app" -c "$CONFIG"
BIN="$REPO_ROOT/app/.build/$CONFIG/sayless"
RES_BUNDLE="$REPO_ROOT/app/.build/$CONFIG/sayless_Look.bundle"

if [[ ! -x "$BIN" ]]; then
  echo "Missing built executable: $BIN" >&2
  exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
APP="$TMP/$APP_NAME"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/python"

cp "$BIN" "$APP/Contents/MacOS/sayless"
if [[ -d "$RES_BUNDLE" ]]; then
  cp -R "$RES_BUNDLE" "$APP/Contents/Resources/"
fi
if [[ -f "$REPO_ROOT/design/assets/logo/sayless.icns" ]]; then
  cp "$REPO_ROOT/design/assets/logo/sayless.icns" "$APP/Contents/Resources/sayless.icns"
fi

# Bundle src/sayless so the app never references this repo path at runtime.
rsync -a --exclude '__pycache__' --exclude '*.pyc' "$REPO_ROOT/src/sayless" "$APP/Contents/Resources/python/"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>sayless dev</string>
  <key>CFBundleExecutable</key>
  <string>sayless</string>
  <key>CFBundleIconFile</key>
  <string>sayless.icns</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>sayless dev</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.2.0-dev</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSCameraUsageDescription</key>
  <string>sayless reads your lips through the camera while you hold the key. Video never leaves this Mac.</string>
</dict>
</plist>
PLIST

if [[ -n "$SIGN_IDENTITY" ]] && security find-identity -v -p codesigning | grep -Fq "$SIGN_IDENTITY"; then
  codesign --force --deep --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" "$APP"
  echo "Signed with: $SIGN_IDENTITY"
else
  echo "Note: no matching Apple Development signing identity found; signing ad hoc." >&2
  codesign --force --deep --sign - --identifier "$BUNDLE_ID" "$APP"
fi

mkdir -p "$DEST_DIR"
rm -rf "$DEST"
ditto "$APP" "$DEST"
codesign --verify --deep --strict "$DEST"
echo "Installed $DEST"

if [[ $OPEN -eq 1 ]]; then
  open "$DEST"
fi
