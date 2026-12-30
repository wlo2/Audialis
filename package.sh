#!/bin/zsh
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

APP_NAME="Audialis"
APP_BUNDLE="${APP_NAME}.app"
DRIVER_BUNDLE="${APP_BUNDLE}/Contents/Resources/${APP_NAME}.driver"
DMG_NAME="${APP_NAME}.dmg"
ICON_SRC="icon.png"
ICON_NAME="AppIcon"
MIN_MACOS="14.4"
# Audialis needs no privacy permissions, so the signature is ad-hoc by default.
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
LAUNCH=1

for arg in "$@"; do
    case "$arg" in
        --no-launch) LAUNCH=0 ;;
        *) echo "Unknown option: $arg (supported: --no-launch)"; exit 1 ;;
    esac
done

# 1. Build the app
echo "Building..."
swift build -c release --product "$APP_NAME"
BUILD_DIR="$(swift build -c release --show-bin-path)"

# 2. Stop the running copy
pkill -x "$APP_NAME" || true

# 3. Create the .app structure
echo "Creating ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"
cp "${BUILD_DIR}/${APP_NAME}" "${APP_BUNDLE}/Contents/MacOS/"
cp Info.plist "${APP_BUNDLE}/Contents/"

# 4. Build the driver into the app, which installs it from there
echo "Building the driver..."
mkdir -p "${DRIVER_BUNDLE}/Contents/MacOS"
cp Driver/Info.plist "${DRIVER_BUNDLE}/Contents/"
clang -std=gnu17 -O2 -Wall -fvisibility=hidden -arch arm64 "-mmacosx-version-min=${MIN_MACOS}" -bundle \
    -ISources/AudialisCore/include -ISources/AudialisDriver/include \
    Sources/AudialisDriver/AudialisDriver.c Sources/AudialisCore/Shared.c \
    -framework CoreAudio -framework CoreFoundation \
    -o "${DRIVER_BUNDLE}/Contents/MacOS/${APP_NAME}"

# 5. Generate the app icon
echo "Generating app icon from ${ICON_SRC}..."
ICONSET_DIR="$(mktemp -d)/${ICON_NAME}.iconset"
mkdir -p "$ICONSET_DIR"
for points in 16 32 128 256 512; do
    sips -s format png -z $points $points "$ICON_SRC" --out "${ICONSET_DIR}/icon_${points}x${points}.png" >/dev/null
    sips -s format png -z $((points * 2)) $((points * 2)) "$ICON_SRC" \
        --out "${ICONSET_DIR}/icon_${points}x${points}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET_DIR" -o "${APP_BUNDLE}/Contents/Resources/${ICON_NAME}.icns"

# 6. Sign, inner bundle first
echo "Signing with '${SIGN_IDENTITY}'..."
codesign --force --timestamp=none --sign "$SIGN_IDENTITY" "${DRIVER_BUNDLE}"
APP_REQUIREMENT=()
if [ "$SIGN_IDENTITY" = "-" ]; then
    # An ad-hoc signature identifies one exact build. macOS remembers that for "Start With macOS" and refuses every
    # later build, so identify the app by its bundle identifier instead.
    APP_REQUIREMENT=(-r="designated => identifier \"$(plutil -extract CFBundleIdentifier raw Info.plist)\"")
fi
codesign --force --timestamp=none --sign "$SIGN_IDENTITY" "${APP_REQUIREMENT[@]}" "${APP_BUNDLE}"

# 7. Create the DMG
echo "Creating ${DMG_NAME}..."
rm -f "$DMG_NAME"
DMG_STAGING_DIR="$(mktemp -d)"
cp -R "${APP_BUNDLE}" "${DMG_STAGING_DIR}/"
ln -s /Applications "${DMG_STAGING_DIR}/Applications"
hdiutil create -volname "${APP_NAME}" -srcfolder "${DMG_STAGING_DIR}" -ov -format UDZO "${DMG_NAME}" >/dev/null
rm -rf "${DMG_STAGING_DIR}"
echo "Done! Created ${DMG_NAME}"

# 8. Launch the built app
if [ "$LAUNCH" = "1" ]; then
    echo "Launching ${APP_BUNDLE}..."
    open "${SCRIPT_DIR}/${APP_BUNDLE}"
fi
