#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
HOST_DIR="$ROOT_DIR/macos_host"
DIST_DIR="$ROOT_DIR/dist"
APP_NAME="FlClashLite"
BUNDLE_DIR="$DIST_DIR/${APP_NAME}.app"

UI_APP_PATH=""
SKIP_FLUTTER_BUILD=0
PREBUILT_CORE_APP=""
BUILD_DMG=1
FLUTTER_BIN="${FLUTTER_BIN:-flutter}"

PUBSPEC_BACKUP=""
DMG_STAGING=""
cleanup() {
  if [[ -n "$PUBSPEC_BACKUP" && -f "$PUBSPEC_BACKUP" ]]; then
    mv -f "$PUBSPEC_BACKUP" "$ROOT_DIR/pubspec.yaml"
  fi
  if [[ -n "$DMG_STAGING" && -d "$DMG_STAGING" ]]; then
    rm -rf "$DMG_STAGING"
  fi
}
trap cleanup EXIT

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Builds FlClashHost (Swift) and packages a single macOS .app bundle:
  dist/${APP_NAME}.app
    ├── Contents/MacOS/FlClashHost
    └── Contents/Helpers/
        ├── FlClashCore
        ├── libconcord_tsnet.dylib (if present)
        └── FlClashUI.app

Options:
  --ui-app <path>            Use an existing built FlClash.app as FlClashUI.app
  --prebuilt-core <app-path> Reuse FlClashCore/dylib/CA bundle from an installed FlClash.app
                             (e.g. /Applications/FlClash.app) and skip compiling Concord Core
  --skip-flutter-build       Skip running 'flutter build macos --release'
  --no-dmg                   Only assemble the .app bundle without creating a .dmg
  -h, --help                 Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ui-app)
      UI_APP_PATH="$2"
      SKIP_FLUTTER_BUILD=1
      shift 2
      ;;
    --prebuilt-core)
      PREBUILT_CORE_APP="$2"
      shift 2
      ;;
    --skip-flutter-build)
      SKIP_FLUTTER_BUILD=1
      shift
      ;;
    --no-dmg)
      BUILD_DMG=0
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

echo "==> [1/5] Building FlClashHost (release)..."
(cd "$HOST_DIR" && swift build -c release)
HOST_BIN="$HOST_DIR/.build/release/FlClashHost"
if [[ ! -x "$HOST_BIN" ]]; then
  echo "Error: FlClashHost binary not found at $HOST_BIN" >&2
  exit 1
fi

echo "==> [2/5] Locating or building patched FlClashUI.app..."
BUILT_UI_APP="$ROOT_DIR/build/macos/Build/Products/Release/FlClash.app"
if [[ -z "$UI_APP_PATH" ]]; then
  if [[ "$SKIP_FLUTTER_BUILD" -eq 0 ]]; then
    if ! command -v "$FLUTTER_BIN" >/dev/null 2>&1; then
      echo "Error: '$FLUTTER_BIN' not found in PATH." >&2
      exit 1
    fi

    if [[ -n "$PREBUILT_CORE_APP" ]]; then
      echo "    Staging prebuilt Core artifacts from $PREBUILT_CORE_APP..."
      mkdir -p "$ROOT_DIR/libclash/macos/prebuilt" "$ROOT_DIR/concord/assets"
      cp "$PREBUILT_CORE_APP/Contents/MacOS/FlClashCore" "$ROOT_DIR/libclash/macos/prebuilt/"
      if [[ -f "$PREBUILT_CORE_APP/Contents/MacOS/libconcord_tsnet.dylib" ]]; then
        cp "$PREBUILT_CORE_APP/Contents/MacOS/libconcord_tsnet.dylib" "$ROOT_DIR/libclash/macos/prebuilt/"
        printf '{"files":["FlClashCore","libconcord_tsnet.dylib"]}\n' > "$ROOT_DIR/libclash/macos/prebuilt/manifest.json"
      else
        printf '{"files":["FlClashCore"]}\n' > "$ROOT_DIR/libclash/macos/prebuilt/manifest.json"
      fi
      printf 'prebuilt\n' > "$ROOT_DIR/libclash/macos/current"

      CA_SRC="$PREBUILT_CORE_APP/Contents/Frameworks/App.framework/Resources/flutter_assets/concord/assets/ca-certificates.crt"
      if [[ -f "$CA_SRC" && ! -f "$ROOT_DIR/concord/assets/ca-certificates.crt" ]]; then
        cp "$CA_SRC" "$ROOT_DIR/concord/assets/ca-certificates.crt"
      fi

      PUBSPEC_BACKUP="$(mktemp)"
      cp "$ROOT_DIR/pubspec.yaml" "$PUBSPEC_BACKUP"
      python3 -c '
p = "'"$ROOT_DIR"'/pubspec.yaml"
text = open(p).read()
old = "    setup:\n      build_assets: true"
new = "    setup:\n      build_assets: false"
assert old in text, "setup.build_assets not found in pubspec.yaml"
open(p, "w").write(text.replace(old, new, 1))
'
    fi

    (cd "$ROOT_DIR" && "$FLUTTER_BIN" pub get && "$FLUTTER_BIN" build macos --release)
  fi
  UI_APP_PATH="$BUILT_UI_APP"
fi

if [[ ! -d "$UI_APP_PATH" ]]; then
  echo "Error: UI bundle not found at $UI_APP_PATH" >&2
  exit 1
fi

echo "==> [3/5] Assembling $BUNDLE_DIR..."
rm -rf "$BUNDLE_DIR"
mkdir -p \
  "$BUNDLE_DIR/Contents/MacOS" \
  "$BUNDLE_DIR/Contents/Helpers" \
  "$BUNDLE_DIR/Contents/Resources"

cp "$HOST_BIN" "$BUNDLE_DIR/Contents/MacOS/FlClashHost"
chmod +x "$BUNDLE_DIR/Contents/MacOS/FlClashHost"

ditto "$UI_APP_PATH" "$BUNDLE_DIR/Contents/Helpers/FlClashUI.app"

CORE_SOURCE=""
for candidate in \
  "$UI_APP_PATH/Contents/MacOS/FlClashCore" \
  "${PREBUILT_CORE_APP:+$PREBUILT_CORE_APP/Contents/MacOS/FlClashCore}" \
  "/Applications/FlClash.app/Contents/MacOS/FlClashCore"; do
  if [[ -n "$candidate" && -x "$candidate" ]]; then
    CORE_SOURCE="$candidate"
    break
  fi
done

if [[ -z "$CORE_SOURCE" ]]; then
  echo "Error: FlClashCore binary not found" >&2
  exit 1
fi

CORE_SRC_DIR="$(dirname "$CORE_SOURCE")"
cp "$CORE_SOURCE" "$BUNDLE_DIR/Contents/Helpers/FlClashCore"
chmod 755 "$BUNDLE_DIR/Contents/Helpers/FlClashCore"

if [[ -f "$CORE_SRC_DIR/libconcord_tsnet.dylib" ]]; then
  cp "$CORE_SRC_DIR/libconcord_tsnet.dylib" "$BUNDLE_DIR/Contents/Helpers/libconcord_tsnet.dylib"
fi

# Remove duplicate core binaries inside nested FlClashUI.app (saves ~44MB);
# FlClashHost injects FLCLASH_LITE_CORE_PATH pointing to Contents/Helpers/FlClashCore.
rm -f \
  "$BUNDLE_DIR/Contents/Helpers/FlClashUI.app/Contents/MacOS/FlClashCore" \
  "$BUNDLE_DIR/Contents/Helpers/FlClashUI.app/Contents/MacOS/libconcord_tsnet.dylib"

if [[ -f "$UI_APP_PATH/Contents/Resources/AppIcon.icns" ]]; then
  cp "$UI_APP_PATH/Contents/Resources/AppIcon.icns" "$BUNDLE_DIR/Contents/Resources/AppIcon.icns"
fi

cat > "$BUNDLE_DIR/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>FlClashLite</string>
  <key>CFBundleExecutable</key>
  <string>FlClashHost</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.flclashlite.host</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>FlClashLite</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
PLIST

echo "==> [4/5] Applying ad-hoc codesign..."
codesign --force --deep --sign - "$BUNDLE_DIR" >/dev/null 2>&1 || true

if [[ "$BUILD_DMG" -eq 1 ]]; then
  ARCH="$(uname -m)"
  DMG_PATH="$DIST_DIR/${APP_NAME}-macos-${ARCH}.dmg"
  echo "==> [5/5] Creating DMG installer at $DMG_PATH..."
  DMG_STAGING="$(mktemp -d)"
  ditto "$BUNDLE_DIR" "$DMG_STAGING/${APP_NAME}.app"
  ln -s /Applications "$DMG_STAGING/Applications"
  rm -f "$DMG_PATH"
  hdiutil create \
    -volname "$APP_NAME" \
    -srcfolder "$DMG_STAGING" \
    -ov \
    -format UDZO \
    "$DMG_PATH" >/dev/null
  echo "Done! Packaged bundle: $BUNDLE_DIR"
  echo "Done! Packaged DMG:    $DMG_PATH"
else
  echo "Done! Packaged bundle: $BUNDLE_DIR"
fi
